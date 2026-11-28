import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import 'browser.dart';
import 'engine.dart';
import 'settings.dart';
import 'theme.dart';

const String appVersion = '0.4.0';

void main() => runApp(const PrismApp());

class PrismApp extends StatefulWidget {
  const PrismApp({super.key});

  @override
  State<PrismApp> createState() => _PrismAppState();
}

class _PrismAppState extends State<PrismApp> {
  final settings = AppSettings();
  final manager = DownloadManager();
  bool ready = false;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    await settings.load();
    await manager.init(settings.downloadDir);
    if (mounted) setState(() => ready = true);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: settings,
      builder: (context, _) {
        final accent = accentColors[settings.accent];
        return MaterialApp(
          title: 'Prism',
          debugShowCheckedModeBanner: false,
          themeMode: settings.themeMode,
          theme: buildTheme(Brightness.light, accent),
          darkTheme: buildTheme(Brightness.dark, accent),
          home: ready
              ? HomePage(settings: settings, manager: manager)
              : const Scaffold(
                  body: Center(child: CircularProgressIndicator()),
                ),
        );
      },
    );
  }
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

// ---------- главный экран ----------

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.settings, required this.manager});

  final AppSettings settings;
  final DownloadManager manager;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final urlCtrl = TextEditingController();

  AppSettings get s => widget.settings;
  DownloadManager get m => widget.manager;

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

  void _snack(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  void _add() {
    final u = Uri.tryParse(urlCtrl.text.trim());
    if (u == null ||
        !(u.scheme == 'http' || u.scheme == 'https') ||
        u.host.isEmpty) {
      _snack('Нужна ссылка вида https://…');
      return;
    }
    m.add(u.toString(), s.connections);
    urlCtrl.clear();
    FocusScope.of(context).unfocus();
  }

  void _openBrowser() {
    final typed = urlCtrl.text.trim();
    final start = typed.startsWith('http') ? typed : null;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BrowserPage(
          startUrl: start,
          onDownload: (url, headers) =>
              m.add(url, s.connections, headers: headers),
        ),
      ),
    );
  }

  void _openSettings() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SettingsPage(settings: s, manager: m),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: AppBackground(
        child: SafeArea(
          child: ListenableBuilder(
            listenable: Listenable.merge([s, m]),
            builder: (context, _) => Column(
              children: [
                _header(context),
                _inputCard(context),
                Expanded(child: _list(context)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.asset(
              'assets/icon.png',
              width: 36,
              height: 36,
              fit: BoxFit.cover,
              errorBuilder: (c, e, st) => const Icon(Icons.blur_on, size: 36),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Prism',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          IconButton(
            tooltip: 'Браузер',
            icon: const Icon(Icons.public),
            onPressed: _openBrowser,
          ),
          IconButton(
            tooltip: 'Настройки',
            icon: const Icon(Icons.tune),
            onPressed: _openSettings,
          ),
        ],
      ),
    );
  }

  Widget _inputCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Glass(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: urlCtrl,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                hintText: 'Вставьте ссылку на файл',
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                suffixIcon: IconButton(
                  tooltip: 'Вставить',
                  icon: const Icon(Icons.content_paste),
                  onPressed: _paste,
                ),
              ),
              onSubmitted: (_) => _add(),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Потоков:', style: tt.bodyMedium),
                for (final n in const [1, 2, 4, 8, 16])
                  ChoiceChip(
                    label: Text('$n'),
                    selected: s.connections == n,
                    onSelected: (_) => s.setConnections(n),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Icon(Icons.folder_outlined,
                    size: 18, color: cs.onSurfaceVariant),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    m.base.path,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.bodySmall,
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _add,
                  icon: const Icon(Icons.download),
                  label: const Text('Скачать'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _list(BuildContext context) {
    if (m.items.isEmpty) {
      return const SizedBox.shrink();
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 24),
      itemCount: m.items.length,
      itemBuilder: (c, i) => _Tile(d: m.items[i], manager: m),
    );
  }
}

// ---------- карточка загрузки ----------

class _Tile extends StatelessWidget {
  const _Tile({required this.d, required this.manager});

  final Download d;
  final DownloadManager manager;

  int _activeCount() {
    var act = 0;
    for (var i = 0; i < d.hashes.length; i++) {
      if (d.isInFlight(i)) act++;
    }
    return act;
  }

  String _status() {
    final totalBlocks = d.blockCount;
    final left = totalBlocks - d.doneBlocks;
    final pct = '${(d.progress * 100).toStringAsFixed(1)}%';
    switch (d.status) {
      case DlStatus.queued:
        return 'В очереди';
      case DlStatus.running:
        final act = _activeCount();
        final size = d.total > 0
            ? '${fmtBytes(d.downloaded)} / ${fmtBytes(d.total)}'
            : fmtBytes(d.downloaded);
        return '$pct · $size · ${fmtBytes(d.speed.round())}/с · потоков: $act';
      case DlStatus.paused:
        if (totalBlocks > 0) {
          return 'Пауза · $pct · осталось блоков: $left из $totalBlocks';
        }
        return 'Пауза · $pct';
      case DlStatus.error:
        final baseErr = 'Ошибка: ${d.error ?? ''}';
        if (totalBlocks > 0) {
          return '$baseErr\nОсталось блоков: $left из $totalBlocks';
        }
        return baseErr;
      case DlStatus.checking:
        return 'Проверка и сборка файла…';
      case DlStatus.done:
        return 'Готово · ${fmtBytes(d.total)}';
    }
  }

  Future<void> _cancel(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Отменить загрузку?'),
        content:
            const Text('Скачанные части будут удалены. Файл не сохранится.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Нет'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Да, отменить'),
          ),
        ],
      ),
    );
    if (ok == true) await manager.remove(d, deleteFile: false);
  }

  Future<void> _delete(BuildContext context) async {
    final choice = await showDialog<int>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Удалить из списка'),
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
    final tt = Theme.of(context).textTheme;
    final canCancel = d.status != DlStatus.checking && d.status != DlStatus.done;

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Glass(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              d.fileName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 10),
            if (d.status != DlStatus.done && d.total > 0 && d.ranges)
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: CustomPaint(
                  size: const Size(double.infinity, 10),
                  painter: _SegmentMap(
                    d,
                    cs.surfaceContainerHighest,
                    cs.primary,
                    cs.error,
                  ),
                ),
              )
            else if (d.status == DlStatus.running ||
                d.status == DlStatus.checking)
              const LinearProgressIndicator(),
            const SizedBox(height: 8),
            Text(_status(), style: tt.bodySmall),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (d.status == DlStatus.running)
                  IconButton(
                    tooltip: 'Пауза',
                    icon: const Icon(Icons.pause),
                    onPressed: d.pause,
                  ),
                if (d.status == DlStatus.paused ||
                    d.status == DlStatus.error ||
                    d.status == DlStatus.queued)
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
                if (canCancel)
                  IconButton(
                    tooltip: 'Отмена',
                    icon: const Icon(Icons.close),
                    onPressed: () => _cancel(context),
                  ),
                if (d.status == DlStatus.done || d.status == DlStatus.checking)
                  IconButton(
                    tooltip: 'Удалить',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: d.status == DlStatus.checking
                        ? null
                        : () => _delete(context),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Полоса файла: закрашено скачанное, активные блоки выделены.
class _SegmentMap extends CustomPainter {
  _SegmentMap(this.d, this.bg, this.fg, this.bad);

  final Download d;
  final Color bg;
  final Color fg;
  final Color bad;

  @override
  void paint(Canvas canvas, Size size) {
    final total = d.total;
    final count = d.hashes.length;
    if (total <= 0 || count <= 0) return;
    final w = size.width;
    final h = size.height;
    canvas.drawRect(Rect.fromLTWH(0, 0, w, h), Paint()..color = bg);

    var offset = 0;
    for (var i = 0; i < count; i++) {
      final len = d.blockLen(i);
      final x0 = offset / total * w;
      final x1 = (offset + len) / total * w;
      final done = d.hashes[i].isNotEmpty;
      final active = d.isInFlight(i);

      if (done) {
        canvas.drawRect(Rect.fromLTRB(x0, 0, x1, h), Paint()..color = fg);
      } else if (active) {
        canvas.drawRect(
          Rect.fromLTRB(x0, 0, x1, h),
          Paint()..color = fg.withValues(alpha: 0.35),
        );
      } else if (d.status == DlStatus.error) {
        canvas.drawRect(
          Rect.fromLTRB(x0, 0, x1, h),
          Paint()..color = bad.withValues(alpha: 0.25),
        );
      }

      canvas.drawRect(
        Rect.fromLTWH(x0, 0, 1, h),
        Paint()..color = bg.withValues(alpha: 0.9),
      );
      offset += len;
    }
  }

  @override
  bool shouldRepaint(covariant _SegmentMap old) => true;
}

// ---------- настройки ----------

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.settings,
    required this.manager,
  });

  final AppSettings settings;
  final DownloadManager manager;

  Future<void> _pickFolder(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final path = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Папка для загрузок',
    );
    if (path == null) return;
    final ok = await manager.setBaseDir(path);
    if (ok) {
      await settings.setDownloadDir(path);
      messenger.showSnackBar(const SnackBar(content: Text('Папка выбрана')));
    } else {
      messenger.showSnackBar(const SnackBar(
        content: Text('Нет доступа к этой папке. Выберите другую.'),
      ));
    }
  }

  Future<void> _resetFolder() async {
    await manager.setBaseDir(null);
    await settings.setDownloadDir(null);
  }

  Widget _section(TextTheme tt, ColorScheme cs, String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
      child: Text(
        text,
        style: tt.titleSmall
            ?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    return Scaffold(
      appBar: AppBar(title: const Text('Настройки')),
      body: AppBackground(
        child: ListenableBuilder(
          listenable: Listenable.merge([settings, manager]),
          builder: (context, _) => ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              _section(tt, cs, 'Оформление'),
              Glass(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SegmentedButton<ThemeMode>(
                      segments: const [
                        ButtonSegment(
                          value: ThemeMode.system,
                          label: Text('Система'),
                          icon: Icon(Icons.brightness_auto),
                        ),
                        ButtonSegment(
                          value: ThemeMode.light,
                          label: Text('Светлая'),
                          icon: Icon(Icons.light_mode),
                        ),
                        ButtonSegment(
                          value: ThemeMode.dark,
                          label: Text('Тёмная'),
                          icon: Icon(Icons.dark_mode),
                        ),
                      ],
                      selected: {settings.themeMode},
                      onSelectionChanged: (sel) =>
                          settings.setThemeMode(sel.first),
                    ),
                    const SizedBox(height: 16),
                    Text('Цвет акцента', style: tt.labelLarge),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: [
                        for (var i = 0; i < accentColors.length; i++)
                          Tooltip(
                            message: accentNames[i],
                            child: GestureDetector(
                              onTap: () => settings.setAccent(i),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                width: 40,
                                height: 40,
                                decoration: BoxDecoration(
                                  color: accentColors[i],
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: i == settings.accent
                                        ? cs.onSurface
                                        : Colors.transparent,
                                    width: 3,
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              _section(tt, cs, 'Загрузки'),
              Glass(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Потоков по умолчанию', style: tt.labelLarge),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final n in const [1, 2, 4, 8, 16])
                          ChoiceChip(
                            label: Text('$n'),
                            selected: settings.connections == n,
                            onSelected: (_) => settings.setConnections(n),
                          ),
                      ],
                    ),
                    const Divider(height: 28),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.folder_outlined),
                      title: const Text('Папка для готовых файлов'),
                      subtitle: Text(
                        manager.base.path,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: FilledButton.tonal(
                        onPressed: () => _pickFolder(context),
                        child: const Text('Выбрать'),
                      ),
                    ),
                    if (settings.downloadDir != null)
                      TextButton.icon(
                        onPressed: _resetFolder,
                        icon: const Icon(Icons.restore),
                        label: const Text('Вернуть папку по умолчанию'),
                      ),
                  ],
                ),
              ),
              _section(tt, cs, 'Браузер'),
              Glass(
                child: SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Открывать всплывающие вкладки в фоне'),
                  subtitle: const Text(
                    'Реклама откроется тихо. Ссылки, которые сайт откроет сам, '
                    'тоже уйдут в фон: их можно найти в списке вкладок.',
                  ),
                  value: settings.bgPopups,
                  onChanged: (v) => settings.setBgPopups(v),
                ),
              ),
              _section(tt, cs, 'О приложении'),
              Glass(
                child: Text(
                  'Prism Mobile $appVersion · бета\n'
                  'MIT · github.com/FortoGraphy/prism-download-manager',
                  style: tt.bodySmall,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
