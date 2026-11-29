import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import 'browser.dart';
import 'engine.dart';
import 'settings.dart';
import 'theme.dart';

const String appVersion = '0.7.0';

final RegExp _shaRe = RegExp(r'^[0-9a-f]{64}$');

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

/// Время в виде ч:мм:сс или мм:сс.
String fmtDuration(Duration d) {
  final total = d.inSeconds < 0 ? 0 : d.inSeconds;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

/// Понятная подпись папки вместо длинного системного пути.
String folderLabel(DownloadManager m) {
  if (m.usingDefault) {
    return Platform.isAndroid
        ? 'Prism (папка по умолчанию)'
        : 'Файлы → Prism Mobile → Prism';
  }
  final parts = m.base.path.split('/').where((e) => e.isNotEmpty).toList();
  if (parts.length <= 2) return m.base.path;
  return '…/${parts.sublist(parts.length - 2).join('/')}';
}

Future<bool> _confirm(
  BuildContext context,
  String title,
  String text,
  String okLabel,
) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(title),
      content: Text(text),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c, false),
          child: const Text('Нет'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(c, true),
          child: Text(okLabel),
        ),
      ],
    ),
  );
  return r == true;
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
  final shaCtrl = TextEditingController();

  AppSettings get s => widget.settings;
  DownloadManager get m => widget.manager;

  @override
  void dispose() {
    urlCtrl.dispose();
    shaCtrl.dispose();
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
    final sha = shaCtrl.text.trim().toLowerCase();
    if (sha.isNotEmpty && !_shaRe.hasMatch(sha)) {
      _snack('SHA-256 — это 64 символа (0-9 и a-f)');
      return;
    }
    m.add(
      u.toString(),
      s.connections,
      expectedSha256: sha.isEmpty ? null : sha,
    );
    urlCtrl.clear();
    shaCtrl.clear();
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
      body: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => FocusManager.instance.primaryFocus?.unfocus(),
        child: AppBackground(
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
              textInputAction: TextInputAction.next,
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
            ),
            const SizedBox(height: 8),
            TextField(
              controller: shaCtrl,
              textInputAction: TextInputAction.done,
              style: tt.bodySmall,
              decoration: InputDecoration(
                hintText: 'SHA-256 с сайта (необязательно)',
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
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
                    folderLabel(m),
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

  String _size() {
    return d.total > 0
        ? '${fmtBytes(d.downloaded)} / ${fmtBytes(d.total)}'
        : fmtBytes(d.downloaded);
  }

  /// Строка времени: сколько прошло и сколько осталось.
  String _time() {
    final elapsed = fmtDuration(Duration(milliseconds: d.elapsedMs));
    switch (d.status) {
      case DlStatus.running:
        final eta = d.etaSeconds;
        if (d.elapsedMs < 5000 || eta == null) {
          return 'прошло $elapsed · осталось: считаю…';
        }
        return 'прошло $elapsed · осталось ~${fmtDuration(Duration(seconds: eta.round()))}';
      case DlStatus.done:
        return 'заняло $elapsed';
      default:
        return 'прошло $elapsed';
    }
  }

  String _status() {
    final pct = '${(d.progress * 100).toStringAsFixed(1)}%';
    final blocks = d.blockCount > 0
        ? ' · блоков ${d.doneBlocks} из ${d.blockCount}'
        : '';
    switch (d.status) {
      case DlStatus.queued:
        return 'В очереди';
      case DlStatus.running:
        return '$pct · ${_size()}$blocks · ${fmtBytes(d.speed.round())}/с';
      case DlStatus.paused:
        return 'Пауза · $pct$blocks';
      case DlStatus.error:
        return 'Ошибка: ${d.error ?? ''}$blocks';
      case DlStatus.checking:
        return 'Проверка…';
      case DlStatus.done:
        return 'Готово · ${fmtBytes(d.total)} · ${categoryFor(d.fileName)}';
    }
  }

  Future<void> _restart(BuildContext context) async {
    final ok = await _confirm(
      context,
      'Начать заново?',
      'Скачанное по этой загрузке будет удалено, загрузка пойдёт с нуля.',
      'Да, заново',
    );
    if (ok) await d.restart();
  }

  Future<void> _cancel(BuildContext context) async {
    final ok = await _confirm(
      context,
      'Отменить загрузку?',
      'Скачанные блоки будут удалены. Файл не сохранится.',
      'Да, отменить',
    );
    if (ok) await manager.remove(d, deleteFile: false);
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
    final extra = d.note;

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
            if (d.total > 0)
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: CustomPaint(
                  size: const Size(double.infinity, 10),
                  painter: _BlockMap(
                    d,
                    cs.surfaceContainerHighest,
                    cs.primary,
                    cs.tertiary,
                  ),
                ),
              )
            else if (d.status == DlStatus.running)
              const LinearProgressIndicator(),
            const SizedBox(height: 8),
            Text(_status(), style: tt.bodySmall),
            const SizedBox(height: 2),
            Text(
              _time(),
              style: tt.bodySmall?.copyWith(color: cs.primary),
            ),
            if (extra != null) ...[
              const SizedBox(height: 2),
              Text(extra, style: tt.bodySmall),
            ],
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (d.status == DlStatus.running)
                  IconButton(
                    tooltip: 'Пауза',
                    icon: const Icon(Icons.pause),
                    onPressed: d.pause,
                  ),
                if (!d.busy && d.status != DlStatus.done)
                  IconButton(
                    tooltip: 'Продолжить',
                    icon: const Icon(Icons.play_arrow),
                    onPressed: d.start,
                  ),
                if (!d.busy && d.blockCount > 0)
                  IconButton(
                    tooltip: 'Проверить блоки',
                    icon: const Icon(Icons.verified_outlined),
                    onPressed: d.verify,
                  ),
                if (d.status == DlStatus.done && !d.busy)
                  IconButton(
                    tooltip: 'Ремонт: докачать повреждённые блоки',
                    icon: const Icon(Icons.build_outlined),
                    onPressed: d.blockCount > 0 ? d.verify : null,
                  ),
                if (!d.busy)
                  IconButton(
                    tooltip: 'Заново',
                    icon: const Icon(Icons.restart_alt),
                    onPressed: () => _restart(context),
                  ),
                if (d.status == DlStatus.done && d.savedPath != null)
                  IconButton(
                    tooltip: 'Поделиться / сохранить',
                    icon: const Icon(Icons.ios_share),
                    onPressed: () => Share.shareXFiles([XFile(d.savedPath!)]),
                  ),
                if (!d.busy && d.status != DlStatus.done)
                  IconButton(
                    tooltip: 'Отмена',
                    icon: const Icon(Icons.close),
                    onPressed: () => _cancel(context),
                  ),
                if (!d.busy && d.status == DlStatus.done)
                  IconButton(
                    tooltip: 'Удалить',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => _delete(context),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Полоса файла: каждый блок — ячейка. Готовые блоки закрашены,
/// блоки в загрузке — вторым цветом. Для серверов без Range — просто прогресс.
class _BlockMap extends CustomPainter {
  _BlockMap(this.d, this.bg, this.fg, this.busyColor);

  final Download d;
  final Color bg;
  final Color fg;
  final Color busyColor;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    canvas.drawRect(Rect.fromLTWH(0, 0, w, h), Paint()..color = bg);

    if (d.hashes.isEmpty) {
      if (d.total > 0) {
        final f = (d.downloaded / d.total).clamp(0.0, 1.0).toDouble();
        canvas.drawRect(Rect.fromLTWH(0, 0, w * f, h), Paint()..color = fg);
      }
      return;
    }

    final n = d.hashes.length;
    final cw = w / n;
    final drawW = cw < 1 ? 1.0 : cw;
    final pDone = Paint()..color = fg;
    final pBusy = Paint()..color = busyColor;
    for (var i = 0; i < n; i++) {
      final x = i * cw;
      if (d.hashes[i].isNotEmpty) {
        canvas.drawRect(Rect.fromLTWH(x, 0, drawW, h), pDone);
      } else if (d.isInFlight(i)) {
        canvas.drawRect(Rect.fromLTWH(x, 0, drawW, h), pBusy);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _BlockMap old) => true;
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
        content: Text(
          'Нет доступа к этой папке. Рекомендуется папка по умолчанию.',
        ),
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
                      subtitle: Text(folderLabel(manager)),
                      trailing: FilledButton.tonal(
                        onPressed: () => _pickFolder(context),
                        child: const Text('Выбрать'),
                      ),
                    ),
                    if (!manager.usingDefault)
                      TextButton.icon(
                        onPressed: _resetFolder,
                        icon: const Icon(Icons.restore),
                        label: const Text('Вернуть папку по умолчанию'),
                      ),
                    const SizedBox(height: 4),
                    Text(
                      'Внутри папки файлы раскладываются по категориям: '
                      'Архивы, Игры и программы, Видео, Музыка, Документы, '
                      'Модели ИИ, Прочее.',
                      style: tt.bodySmall,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Внешние папки на iPhone и в LiveContainer могут не '
                      'работать. Если загрузки не сохраняются, верните папку '
                      'по умолчанию.',
                      style: tt.bodySmall,
                    ),
                  ],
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