import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import 'browser.dart';
import 'engine.dart';

void main() => runApp(const PrismApp());

class PrismApp extends StatelessWidget {
  const PrismApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Prism Mobile',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        darkTheme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          useMaterial3: true,
          brightness: Brightness.dark,
        ),
        home: const HomePage(),
      );
}

String fmtBytes(num b) {
  if (b < 0) return '?';
  const u = ['Б', 'КБ', 'МБ', 'ГБ', 'ТБ'];
  var v = b.toDouble();
  var i = 0;
  while (v >= 1024 && i < u.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(i == 0 ? 0 : 1)} ${u[i]}';
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final manager = DownloadManager();
  final urlCtrl = TextEditingController();
  int connections = 8;
  bool ready = false;

  @override
  void initState() {
    super.initState();
    manager.init().then((_) {
      if (mounted) setState(() => ready = true);
    });
  }

  @override
  void dispose() {
    urlCtrl.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final t = d?.text;
    if (t != null) urlCtrl.text = t.trim();
  }

  void _add() {
    final u = Uri.tryParse(urlCtrl.text.trim());
    if (u == null ||
        !(u.scheme == 'http' || u.scheme == 'https') ||
        u.host.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Нужна ссылка вида https://…')),
      );
      return;
    }
    manager.add(u.toString(), connections);
    urlCtrl.clear();
    FocusScope.of(context).unfocus();
  }

  void _openBrowser() {
    final typed = urlCtrl.text.trim();
    final start = typed.startsWith('http') ? typed : 'https://duckduckgo.com';
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BrowserPage(
          startUrl: start,
          onDownload: (url, headers) =>
              manager.add(url, connections, headers: headers),
        ),
      ),
    );
  }

  void _openSettings() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const BrowserSettingsPage()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Prism Mobile'),
        actions: [
          IconButton(
            tooltip: 'Браузер',
            icon: const Icon(Icons.public),
            onPressed: _openBrowser,
          ),
          IconButton(
            tooltip: 'Настройки браузера',
            icon: const Icon(Icons.settings),
            onPressed: _openSettings,
          ),
        ],
      ),
      body: !ready
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                  child: TextField(
                    controller: urlCtrl,
                    keyboardType: TextInputType.url,
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      hintText: 'Ссылка на файл',
                      suffixIcon: IconButton(
                        icon: const Icon(Icons.content_paste),
                        onPressed: _paste,
                      ),
                    ),
                    onSubmitted: (_) => _add(),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      const Text('Потоков: '),
                      DropdownButton<int>(
                        value: connections,
                        items: [
                          for (final n in [1, 2, 4, 8, 16])
                            DropdownMenuItem(value: n, child: Text('$n')),
                        ],
                        onChanged: (v) => setState(() => connections = v ?? 8),
                      ),
                      const Spacer(),
                      FilledButton.icon(
                        onPressed: _add,
                        icon: const Icon(Icons.download),
                        label: const Text('Скачать'),
                      ),
                    ],
                  ),
                ),
                const Divider(),
                Expanded(
                  child: ListenableBuilder(
                    listenable: manager,
                    builder: (context, _) {
                      if (manager.items.isEmpty) {
                        return const Center(child: Text('Пока пусто'));
                      }
                      return ListView.builder(
                        itemCount: manager.items.length,
                        itemBuilder: (context, i) =>
                            _Tile(d: manager.items[i], manager: manager),
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile({required this.d, required this.manager});

  final Download d;
  final DownloadManager manager;

  String _status() {
    final left = d.segments.where((s) => !s.complete).length;
    final pct = '${(d.progress * 100).toStringAsFixed(1)}%';
    switch (d.status) {
      case DlStatus.queued:
        return 'В очереди';
      case DlStatus.running:
        final act = d.segments.where((s) => s.active).length;
        final size = d.total > 0
            ? '${fmtBytes(d.downloaded)} / ${fmtBytes(d.total)}'
            : fmtBytes(d.downloaded);
        return '$pct · $size · ${fmtBytes(d.speed.round())}/с · потоков: $act';
      case DlStatus.paused:
        return 'Пауза · $pct · сегментов осталось: $left из ${d.segments.length}';
      case DlStatus.error:
        return 'Ошибка: ${d.error ?? ''}\nОсталось сегментов: $left из ${d.segments.length}';
      case DlStatus.merging:
        return 'Сборка файла…';
      case DlStatus.done:
        return 'Готово · ${fmtBytes(d.total)}';
    }
  }

  Future<void> _confirmDelete(BuildContext context) async {
    final choice = await showDialog<int>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Удалить загрузку'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c, 1),
            child: const Text('Только из списка'),
          ),
          if (d.savedPath != null)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, 2),
              child: const Text('Вместе с файлом'),
            ),
        ],
      ),
    );
    if (choice != null) {
      await manager.remove(d, deleteFile: choice == 2);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(d.fileName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            if (d.status != DlStatus.done && d.total > 0)
              ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: CustomPaint(
                  size: const Size(double.infinity, 12),
                  painter: _SegmentMap(
                      d, cs.surfaceContainerHighest, cs.primary, cs.error),
                ),
              )
            else if (d.status == DlStatus.running)
              const LinearProgressIndicator(),
            const SizedBox(height: 6),
            Text(_status(), style: Theme.of(context).textTheme.bodySmall),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (d.status == DlStatus.running)
                  IconButton(
                    tooltip: 'Пауза',
                    icon: const Icon(Icons.pause),
                    onPressed: d.pause,
                  ),
                if (d.status == DlStatus.paused || d.status == DlStatus.error)
                  IconButton(
                    tooltip: 'Продолжить',
                    icon: const Icon(Icons.play_arrow),
                    onPressed: d.start,
                  ),
                if (d.status == DlStatus.done && d.savedPath != null)
                  IconButton(
                    tooltip: 'Поделиться / сохранить',
                    icon: const Icon(Icons.ios_share),
                    onPressed: () => Share.shareXFiles([XFile(d.savedPath!)]),
                  ),
                IconButton(
                  tooltip: 'Удалить',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: d.status == DlStatus.merging
                      ? null
                      : () => _confirmDelete(context),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Полоса всего файла: закрашено скачанное. Упавшие сегменты — красным.
class _SegmentMap extends CustomPainter {
  _SegmentMap(this.d, this.bg, this.fg, this.bad);

  final Download d;
  final Color bg;
  final Color fg;
  final Color bad;

  @override
  void paint(Canvas canvas, Size size) {
    final total = d.total;
    if (total <= 0) return;
    final w = size.width;
    final h = size.height;
    canvas.drawRect(Rect.fromLTWH(0, 0, w, h), Paint()..color = bg);
    for (final s in d.segments) {
      final x0 = s.start / total * w;
      final xp = (s.pos.clamp(s.start, s.end + 1)) / total * w;
      final x1 = (s.end + 1) / total * w;
      canvas.drawRect(Rect.fromLTRB(x0, 0, xp, h), Paint()..color = fg);
      if (s.failed) {
        canvas.drawRect(Rect.fromLTRB(xp, 0, x1, h), Paint()..color = bad);
      }
      canvas.drawRect(
        Rect.fromLTWH(x0, 0, 1, h),
        Paint()..color = bg.withOpacity(0.9),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SegmentMap old) => true;
}