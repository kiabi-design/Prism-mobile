import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// Ссылки, которые считаем файлами для загрузки.
final RegExp fileLinkRe = RegExp(
  r'\.(zip|rar|7z|iso|exe|msi|dmg|pkg|apk|ipa|deb|rpm|appimage|pdf|docx?|xlsx?|pptx?|'
  r'mp4|mkv|webm|mov|mp3|flac|wav|m4a|ogg|gguf|safetensors|bin|tar|gz|bz2|xz|epub|torrent)'
  r'(\?|#|$)',
  caseSensitive: false,
);

const String _bgPopupsKey = 'browser_background_popups';
const int _maxTabs = 30;

/// Разбор строки адреса, как в JetBird:
/// 1) полная ссылка http(s) открывается как есть;
/// 2) строка без пробелов с точкой (example.com) получает https://;
/// 3) всё остальное (например, superpsx) уходит в поиск Google.
Uri resolveBrowserInput(String input) {
  final t = input.trim();
  if (t.startsWith('http://') || t.startsWith('https://')) {
    final u = Uri.tryParse(t);
    if (u != null && u.host.isNotEmpty) return u;
  }
  if (!t.contains(' ') && t.contains('.') && !t.contains('://')) {
    final u = Uri.tryParse('https://$t');
    if (u != null && u.host.isNotEmpty) return u;
  }
  return Uri.parse(
    'https://www.google.com/search?q=${Uri.encodeQueryComponent(t)}',
  );
}

/// Домен без поддоменов: www.example.com -> example.com.
String _baseHost(String host) {
  final p = host.toLowerCase().split('.');
  if (p.length <= 2) return host.toLowerCase();
  return p.sublist(p.length - 2).join('.');
}

/// Скрипт страницы.
/// - window.open не открывает окно, а сообщает адрес в Dart (popup).
/// - клик по ссылке сообщает адрес (link), чтобы отличать выбор пользователя от сайта.
/// - ссылка target=_blank на другой сайт блокируется и считается popup.
/// - долгое нажатие (0.5 с) или долгий тап по ссылке — longpress, открывается меню.
const String _guardJs = r'''
(function () {
  if (window.__prismGuard) return;
  window.__prismGuard = true;
  var suppressUntil = 0;

  function post(obj) {
    try { PrismPopup.postMessage(JSON.stringify(obj)); } catch (e) {}
  }
  function linkOf(t) {
    return t && t.closest ? t.closest('a[href]') : null;
  }

  window.open = function (u) {
    post({ type: 'popup', url: String(u || '') });
    return null;
  };

  document.addEventListener('click', function (e) {
    if (Date.now() < suppressUntil) {
      e.preventDefault();
      e.stopPropagation();
      return;
    }
    var a = linkOf(e.target);
    if (!a) return;
    var href = a.href;
    var cross = false;
    try { cross = new URL(href).hostname !== location.hostname; } catch (err) {}
    if (a.target === '_blank') {
      if (cross) {
        e.preventDefault();
        post({ type: 'popup', url: href });
        return;
      }
      a.target = '_self';
    }
    post({ type: 'link', url: href });
  }, true);

  var timer = null, startX = 0, startY = 0, pressHref = null;
  document.addEventListener('touchstart', function (e) {
    var a = linkOf(e.target);
    pressHref = a ? a.href : null;
    if (!pressHref || !e.touches || !e.touches.length) return;
    startX = e.touches[0].clientX;
    startY = e.touches[0].clientY;
    clearTimeout(timer);
    timer = setTimeout(function () {
      if (!pressHref) return;
      suppressUntil = Date.now() + 1000;
      post({ type: 'longpress', url: pressHref });
      pressHref = null;
    }, 500);
  }, { passive: true, capture: true });

  document.addEventListener('touchmove', function (e) {
    if (!e.touches || !e.touches.length) return;
    var t = e.touches[0];
    if (Math.abs(t.clientX - startX) > 10 || Math.abs(t.clientY - startY) > 10) {
      clearTimeout(timer);
      pressHref = null;
    }
  }, { passive: true, capture: true });

  ['touchend', 'touchcancel'].forEach(function (ev) {
    document.addEventListener(ev, function () {
      clearTimeout(timer);
    }, { passive: true, capture: true });
  });

  document.addEventListener('contextmenu', function (e) {
    var a = linkOf(e.target);
    if (!a) return;
    e.preventDefault();
    suppressUntil = Date.now() + 1000;
    post({ type: 'longpress', url: a.href });
  }, true);
})();
''';

Future<bool> loadBackgroundPopups() async {
  final p = await SharedPreferences.getInstance();
  return p.getBool(_bgPopupsKey) ?? false;
}

Future<void> saveBackgroundPopups(bool value) async {
  final p = await SharedPreferences.getInstance();
  await p.setBool(_bgPopupsKey, value);
}

Future<String> _jsString(WebViewController c, String expr) async {
  final raw = await c.runJavaScriptReturningResult(expr);
  var s = raw.toString();
  if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
    s = jsonDecode(s) as String;
  }
  return s;
}

class BrowserTab {
  BrowserTab({
    required this.id,
    required this.controller,
    required this.url,
    required this.openedBySite,
    this.openerId,
  });

  final int id;
  final WebViewController controller;
  String url;
  final bool openedBySite;
  final int? openerId;
  bool loaded = false;
  double loading = 0;
  String ua = '';
  String? error;

  /// true, когда загрузку начал пользователь (адрес, поиск, открыто по его выбору).
  bool trusted = false;

  /// Ссылки, по которым пользователь нажал, и время клика (мс).
  final Map<String, int> clickedLinks = {};
}

class FoundLink {
  FoundLink(this.href, this.text);
  final String href;
  final String text;
}

class BrowserPage extends StatefulWidget {
  const BrowserPage({
    super.key,
    this.startUrl,
    required this.onDownload,
  });

  /// null или пусто — браузер открывается пустым, адрес вводится вручную.
  final String? startUrl;
  final void Function(String url, Map<String, String> headers) onDownload;

  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  final List<BrowserTab> _tabs = [];
  int _active = 0;
  int _nextId = 1;
  final _addr = TextEditingController();

  BrowserTab get _cur => _tabs[_active];

  @override
  void initState() {
    super.initState();
    final start = (widget.startUrl ?? '').trim();
    final first = _makeTab(
      start.isEmpty ? null : resolveBrowserInput(start).toString(),
      openedBySite: false,
    );
    _tabs.add(first);
    _addr.text = first.url;
  }

  @override
  void dispose() {
    _addr.dispose();
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  bool _isCur(BrowserTab t) => _tabs.isNotEmpty && identical(_cur, t);

  BrowserTab _makeTab(
    String? url, {
    int? openerId,
    required bool openedBySite,
  }) {
    late final BrowserTab tab;
    final c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        'PrismPopup',
        onMessageReceived: (m) => _onMessage(tab, m.message),
      )
      ..setNavigationDelegate(NavigationDelegate(
        onProgress: (p) {
          tab.loading = p / 100;
          _refresh();
        },
        onPageStarted: (u) {
          tab.url = u;
          tab.error = null;
          if (_isCur(tab)) _addr.text = u;
          _refresh();
        },
        onPageFinished: (u) async {
          tab.url = u;
          tab.loading = 0;
          tab.trusted = false;
          if (_isCur(tab)) _addr.text = u;
          await _injectGuard(tab);
          try {
            tab.ua = await _jsString(tab.controller, 'navigator.userAgent');
          } catch (_) {}
          _refresh();
        },
        onWebResourceError: (err) {
          if (err.isForMainFrame ?? false) {
            tab.loading = 0;
            tab.trusted = false;
            tab.error = err.description;
            _refresh();
          }
        },
        onNavigationRequest: (req) {
          final u = Uri.tryParse(req.url);
          if (u == null) return NavigationDecision.prevent;
          final scheme = u.scheme;
          if (scheme != 'http' &&
              scheme != 'https' &&
              scheme != 'about' &&
              scheme != 'data' &&
              scheme != 'blob') {
            // intent:// и другие внешние схемы в браузере не открываем.
            return NavigationDecision.prevent;
          }
          if (req.isMainFrame && fileLinkRe.hasMatch(req.url)) {
            _askDownload(req.url, referer: tab.url, ua: tab.ua);
            return NavigationDecision.prevent;
          }
          // Переходы внутри iframe не трогаем: реклама часто живёт там.
          if (!req.isMainFrame) return NavigationDecision.navigate;
          if (tab.trusted || _allowedNav(tab, u)) {
            return NavigationDecision.navigate;
          }
          _blockedNav(tab, u);
          return NavigationDecision.prevent;
        },
      ));

    tab = BrowserTab(
      id: _nextId++,
      controller: c,
      url: url ?? '',
      openedBySite: openedBySite,
      openerId: openerId,
    );
    if (url != null && url.isNotEmpty) {
      tab.loaded = true;
      tab.trusted = true;
      try {
        c.loadRequest(Uri.parse(url));
      } catch (e) {
        tab.error = 'Неверный адрес: $url';
      }
    }
    return tab;
  }

  Future<void> _injectGuard(BrowserTab t) async {
    try {
      await t.controller.runJavaScript(_guardJs);
    } catch (_) {}
  }

  /// Разрешён ли главный переход без участия пользователя.
  bool _allowedNav(BrowserTab tab, Uri u) {
    if (u.host.isEmpty) return true;
    final cur = Uri.tryParse(tab.url);
    if (cur == null || cur.host.isEmpty) return true;
    if (_baseHost(u.host) == _baseHost(cur.host)) return true;
    final t = tab.clickedLinks[u.toString()];
    return t != null && DateTime.now().millisecondsSinceEpoch - t < 3000;
  }

  void _onMessage(BrowserTab tab, String raw) {
    final Map<String, dynamic> data;
    try {
      data = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final type = data['type'];
    final url = (data['url'] as String?) ?? '';
    if (url.isEmpty) return;

    Uri abs;
    try {
      abs = Uri.parse(tab.url).resolveUri(Uri.parse(url));
    } catch (_) {
      return;
    }
    if (abs.scheme != 'http' && abs.scheme != 'https') return;
    final full = abs.toString();

    if (type == 'link') {
      tab.clickedLinks[full] = DateTime.now().millisecondsSinceEpoch;
    } else if (type == 'popup') {
      _blockedPopup(tab, full);
    } else if (type == 'longpress') {
      _showLinkMenu(tab, full);
    }
  }

  /// Меню по долгому нажатию на ссылку.
  void _showLinkMenu(BrowserTab tab, String url) {
    if (!mounted) return;
    showModalBottomSheet(
      context: context,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Text(
                url,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            ListTile(
              leading: const Icon(Icons.open_in_new),
              title: const Text('Открыть в новой вкладке'),
              onTap: () {
                Navigator.pop(sheetCtx);
                _openTab(url, opener: tab, openedBySite: false, focus: true);
              },
            ),
            ListTile(
              leading: const Icon(Icons.share),
              title: const Text('Поделиться'),
              onTap: () {
                Navigator.pop(sheetCtx);
                Share.share(url);
              },
            ),
            ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('Копировать ссылку'),
              onTap: () {
                Navigator.pop(sheetCtx);
                Clipboard.setData(ClipboardData(text: url));
                _snack('Ссылка скопирована');
              },
            ),
            if (fileLinkRe.hasMatch(url))
              ListTile(
                leading: const Icon(Icons.download),
                title: const Text('Скачать через Prism'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _askDownload(url, referer: tab.url, ua: tab.ua);
                },
              ),
          ],
        ),
      ),
    );
  }

  /// Всплывающее окно заблокировано. Пользователь может открыть его вручную.
  void _blockedPopup(BrowserTab opener, String url) {
    _notice(
      'Заблокировано всплывающее окно',
      actionLabel: 'Открыть',
      onAction: () => _openTab(
        url,
        opener: opener,
        openedBySite: true,
        focus: true,
      ),
    );
  }

  /// Переход на другой сайт без участия пользователя заблокирован.
  void _blockedNav(BrowserTab tab, Uri u) {
    _notice(
      'Переход на ${u.host} заблокирован',
      actionLabel: 'Открыть',
      onAction: () => _load(tab, u),
    );
  }

  void _openTab(
    String url, {
    required BrowserTab opener,
    required bool openedBySite,
    required bool focus,
  }) {
    if (_tabs.length >= _maxTabs) {
      _snack('Слишком много вкладок, новая не открыта');
      return;
    }
    final tab = _makeTab(url, openerId: opener.id, openedBySite: openedBySite);
    setState(() {
      _tabs.add(tab);
      if (focus) _active = _tabs.length - 1;
    });
    if (focus) _addr.text = url;
  }

  /// Загружает адрес по выбору пользователя.
  void _load(BrowserTab tab, Uri u) {
    tab.loaded = true;
    tab.error = null;
    tab.trusted = true;
    tab.url = u.toString();
    if (_isCur(tab)) _addr.text = u.toString();
    tab.controller.loadRequest(u);
    _refresh();
  }

  void _switchTo(BrowserTab t) {
    final i = _tabs.indexOf(t);
    if (i < 0) return;
    setState(() => _active = i);
    _addr.text = t.url;
  }

  /// Закрывает вкладку. Если закрыта текущая, открывается её источник.
  void _closeTab(BrowserTab t) {
    final i = _tabs.indexOf(t);
    if (i < 0) return;
    final wasCur = i == _active;
    setState(() {
      _tabs.removeAt(i);
      if (_tabs.isEmpty) return;
      if (wasCur) {
        final oi = t.openerId == null
            ? -1
            : _tabs.indexWhere((x) => x.id == t.openerId);
        _active = oi >= 0 ? oi : (i > 0 ? i - 1 : 0);
      } else if (i < _active) {
        _active--;
      }
    });
    if (_tabs.isEmpty) {
      Navigator.pop(context);
      return;
    }
    _addr.text = _cur.url;
  }

  /// Ввод из адресной строки: адрес или поиск.
  void _go(String input) {
    final t = input.trim();
    if (t.isEmpty) return;
    _load(_cur, resolveBrowserInput(t));
  }

  /// Кнопка «домой»: возвращает на экран загрузок из любой страницы.
  void _goHome() {
    Navigator.of(context).popUntil((r) => r.isFirst);
  }

  void _reload() {
    if (_cur.loaded) {
      _cur.trusted = true;
      _cur.controller.reload();
    }
  }

  Future<void> _scan() async {
    if (!_cur.loaded) {
      _snack('Сначала откройте страницу');
      return;
    }
    const js = r'''
(function () {
  var out = [];
  document.querySelectorAll('a[href]').forEach(function (a) {
    out.push({ href: a.href, text: (a.textContent || a.title || '').trim().slice(0, 100) });
  });
  return JSON.stringify(out);
})()
''';
    final List decoded;
    try {
      decoded = jsonDecode(await _jsString(_cur.controller, js)) as List;
    } catch (_) {
      _snack('Не удалось прочитать страницу');
      return;
    }

    final seen = <String>{};
    final links = <FoundLink>[];
    for (final e in decoded) {
      final href = e['href'] as String;
      final isFile =
          fileLinkRe.hasMatch(href) || href.toLowerCase().contains('download');
      if (isFile && seen.add(href)) {
        links.add(FoundLink(href, e['text'] as String));
      }
    }

    if (!mounted) return;
    if (links.isEmpty) {
      _snack('Файлов на странице не нашёл. Нажмите нужную ссылку: '
          'приложение перехватит загрузку.');
      return;
    }

    final tab = _cur;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final l in links)
              ListTile(
                leading: const Icon(Icons.insert_drive_file_outlined),
                title: Text(
                  l.text.isEmpty ? l.href : l.text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  l.href,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.download),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _askDownload(l.href, referer: tab.url, ua: tab.ua);
                },
              ),
          ],
        ),
      ),
    );
  }

  void _showTabs() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(
                'Вкладки (${_tabs.length})',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            for (final t in _tabs)
              ListTile(
                selected: identical(t, _cur),
                leading: Icon(
                    t.openedBySite ? Icons.campaign_outlined : Icons.tab),
                title: Text(
                  t.url.isEmpty ? 'Пустая вкладка' : t.url,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle:
                    Text(t.openedBySite ? 'Открыта сайтом' : 'Открыта вами'),
                trailing: IconButton(
                  tooltip: 'Закрыть',
                  icon: const Icon(Icons.close),
                  onPressed: () {
                    Navigator.pop(sheetCtx);
                    _closeTab(t);
                  },
                ),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _switchTo(t);
                },
              ),
          ],
        ),
      ),
    );
  }

  void _askDownload(String url,
      {required String referer, required String ua}) {
    showDialog(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: const Text('Скачать через Prism?'),
        content: Text(url, maxLines: 3, overflow: TextOverflow.ellipsis),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dCtx),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(dCtx);
              final headers = <String, String>{
                if (referer.isNotEmpty) 'Referer': referer,
                if (ua.isNotEmpty) 'User-Agent': ua,
              };
              widget.onDownload(url, headers);
              _snack('Добавлено в загрузки');
            },
            child: const Text('Скачать'),
          ),
        ],
      ),
    );
  }

  void _notice(
    String text, {
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      content: Text(text),
      duration: const Duration(seconds: 4),
      action: actionLabel == null
          ? null
          : SnackBarAction(label: actionLabel, onPressed: onAction ?? () {}),
    ));
  }

  void _snack(String text) => _notice(text);

  Widget _siteBanner() {
    return Material(
      color: const Color(0xFFFFE08A),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Row(
            children: [
              const Icon(Icons.open_in_new, size: 18, color: Color(0xFF5C4300)),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Открыто сайтом',
                  style: TextStyle(
                    color: Color(0xFF5C4300),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                onPressed: () => _closeTab(_cur),
                child: const Text('Закрыть вкладку'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _overlay(Widget child) {
    return Positioned.fill(
      child: ColoredBox(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: child,
          ),
        ),
      ),
    );
  }

  Widget _content() {
    final t = _cur;
    return Stack(
      children: [
        IndexedStack(
          index: _active,
          children: [
            for (final x in _tabs)
              WebViewWidget(
                key: ValueKey(x.id),
                controller: x.controller,
              ),
          ],
        ),
        if (!t.loaded)
          _overlay(const Text(
            'Введите адрес или запрос выше',
            textAlign: TextAlign.center,
          )),
        if (t.error != null)
          _overlay(Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.wifi_off, size: 48),
              const SizedBox(height: 12),
              const Text(
                'Не удалось открыть страницу',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Text(
                t.error!,
                textAlign: TextAlign.center,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () {
                  t.error = null;
                  if (t.loaded) {
                    t.trusted = true;
                    t.controller.reload();
                  } else {
                    _load(t, Uri.parse(t.url));
                  }
                  _refresh();
                },
                child: const Text('Повторить'),
              ),
            ],
          )),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _cur.controller.canGoBack()) {
          _cur.controller.goBack();
          return;
        }
        if (_cur.openedBySite && _tabs.length > 1) {
          _closeTab(_cur);
          return;
        }
        if (context.mounted) Navigator.pop(context);
      },
      child: Scaffold(
        appBar: AppBar(
          title: ValueListenableBuilder<TextEditingValue>(
            valueListenable: _addr,
            builder: (context, value, _) => TextField(
              controller: _addr,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.go,
              autocorrect: false,
              enableSuggestions: false,
              textCapitalization: TextCapitalization.none,
              decoration: InputDecoration(
                hintText: 'Поиск или адрес',
                border: InputBorder.none,
                isDense: true,
                suffixIcon: value.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Очистить',
                        icon: const Icon(Icons.clear),
                        onPressed: () => _addr.clear(),
                      ),
              ),
              onSubmitted: _go,
            ),
          ),
          actions: [
            IconButton(
              tooltip: 'На главный экран (загрузки)',
              icon: const Icon(Icons.home_outlined),
              onPressed: _goHome,
            ),
            IconButton(
              tooltip: 'Вкладки',
              icon: Badge(
                label: Text('${_tabs.length}'),
                child: const Icon(Icons.tab),
              ),
              onPressed: _showTabs,
            ),
            PopupMenuButton<String>(
              tooltip: 'Ещё',
              onSelected: (v) {
                if (v == 'scan') _scan();
                if (v == 'reload') _reload();
              },
              itemBuilder: (_) => const [
                PopupMenuItem(
                  value: 'scan',
                  child: Text('Найти файлы на странице'),
                ),
                PopupMenuItem(
                  value: 'reload',
                  child: Text('Обновить страницу'),
                ),
              ],
            ),
          ],
          bottom: (_cur.loading > 0 && _cur.loading < 1)
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: LinearProgressIndicator(value: _cur.loading),
                )
              : null,
        ),
        body: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) => FocusManager.instance.primaryFocus?.unfocus(),
          child: Column(
            children: [
              if (_cur.openedBySite) _siteBanner(),
              Expanded(child: _content()),
            ],
          ),
        ),
      ),
    );
  }
}