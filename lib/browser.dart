import 'dart:convert';

import 'package:flutter/material.dart';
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

/// Скрипт страницы: window.open не открывает нативное окно, а сообщает адрес в Dart.
/// Ссылки с target=_blank переписываются на _self.
const String _guardJs = r'''
(function () {
  if (window.__prismGuard) return;
  window.__prismGuard = true;
  window.open = function (u) {
    var user = !!(navigator.userActivation && navigator.userActivation.isActive);
    try {
      PrismPopup.postMessage(JSON.stringify({ url: String(u || ''), user: user }));
    } catch (e) {}
    return null;
  };
  function sameTab() {
    document.querySelectorAll('a[target]').forEach(function (a) {
      if (a.target && a.target !== '_self') a.target = '_self';
    });
  }
  sameTab();
  try {
    new MutationObserver(sameTab).observe(document.documentElement, {
      childList: true,
      subtree: true,
    });
  } catch (e) {}
  document.addEventListener('click', function (e) {
    var a = e.target && e.target.closest ? e.target.closest('a[target]') : null;
    if (a && a.target !== '_self') a.target = '_self';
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
  bool _bgPopups = false;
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
    loadBackgroundPopups().then((v) {
      if (mounted) _bgPopups = v;
    });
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
        onMessageReceived: (m) => _onPopup(tab, m.message),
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
          return NavigationDecision.navigate;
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

  void _onPopup(BrowserTab opener, String raw) {
    final Map<String, dynamic> data;
    try {
      data = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final target = (data['url'] as String?) ?? '';
    if (target.isEmpty) return;

    Uri abs;
    try {
      abs = Uri.parse(opener.url).resolveUri(Uri.parse(target));
    } catch (_) {
      return;
    }
    if (abs.scheme != 'http' && abs.scheme != 'https') return;

    final byUser = data['user'] == true;
    if (byUser) {
      _openTab(abs.toString(), opener: opener, openedBySite: false, focus: true);
    } else if (_bgPopups) {
      _openTab(abs.toString(), opener: opener, openedBySite: true, focus: false);
      _snack('Фоновая вкладка открыта сайтом');
    } else {
      _openTab(abs.toString(), opener: opener, openedBySite: true, focus: true);
    }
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
    final url = resolveBrowserInput(t);
    final tab = _cur;
    tab.loaded = true;
    tab.error = null;
    tab.url = url.toString();
    _addr.text = url.toString();
    tab.controller.loadRequest(url);
    _refresh();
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

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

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
                    t.controller.reload();
                  } else {
                    t.controller.loadRequest(Uri.parse(t.url));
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
          title: TextField(
            controller: _addr,
            keyboardType: TextInputType.webSearch,
            textInputAction: TextInputAction.go,
            decoration: const InputDecoration(
              hintText: 'Поиск или адрес',
              border: InputBorder.none,
              isDense: true,
            ),
            onSubmitted: _go,
          ),
          actions: [
            IconButton(
              tooltip: 'Найти файлы на странице',
              icon: const Icon(Icons.travel_explore),
              onPressed: _scan,
            ),
            IconButton(
              tooltip: 'Вкладки',
              icon: Badge(
                label: Text('${_tabs.length}'),
                child: const Icon(Icons.tab),
              ),
              onPressed: _showTabs,
            ),
            IconButton(
              tooltip: 'Обновить',
              icon: const Icon(Icons.refresh),
              onPressed: () {
                if (_cur.loaded) _cur.controller.reload();
              },
            ),
          ],
          bottom: (_cur.loading > 0 && _cur.loading < 1)
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: LinearProgressIndicator(value: _cur.loading),
                )
              : null,
        ),
        body: Column(
          children: [
            if (_cur.openedBySite) _siteBanner(),
            Expanded(child: _content()),
          ],
        ),
      ),
    );
  }
}