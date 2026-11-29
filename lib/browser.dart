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

const String kHome = 'https://www.google.com/';
const String _bgPopupsKey = 'browser_background_popups';
const String _sessionKey = 'browser_session';
const String _historyKey = 'browser_history';
const int _maxTabs = 30;
const int _maxHistory = 500;

/// Настройка для совместимости с экраном настроек.
/// Сейчас на неё ничего не влияет: всплывающие окна всегда открываются вкладкой, как в JetBird.
Future<bool> loadBackgroundPopups() async {
  final p = await SharedPreferences.getInstance();
  return p.getBool(_bgPopupsKey) ?? false;
}

Future<void> saveBackgroundPopups(bool value) async {
  final p = await SharedPreferences.getInstance();
  await p.setBool(_bgPopupsKey, value);
}

/// Разбор строки адреса:
/// 1) полная ссылка http(s) открывается как есть;
/// 2) строка без пробелов с точкой (example.com) получает https://;
/// 3) всё остальное уходит в поиск Google.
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

/// Домен без поддоменов, как siteKey в JetBird: www.example.com -> example.com.
String _siteKey(String? host) {
  if (host == null || host.isEmpty) return '';
  var v = host.toLowerCase();
  if (v.startsWith('www.')) v = v.substring(4);
  final parts = v.split('.');
  if (parts.length <= 2) return v;
  final tld = parts[parts.length - 1];
  final sld = parts[parts.length - 2];
  if (parts.length >= 3 && tld.length == 2 && sld.length <= 3) {
    return parts.sublist(parts.length - 3).join('.');
  }
  return parts.sublist(parts.length - 2).join('.');
}

/// Скрипт страницы (логика как у JetBird):
/// - window.open создаёт новую вкладку приложения, страница-источник остаётся.
///   Возвращается объект окна, чтобы скрипты сайта считали открытие успешным.
/// - window.close закрывает вкладку, если её открыл сайт.
/// - target=_blank на том же сайте открывается в текущей вкладке,
///   на другом сайте — в новой вкладке.
/// - долгое нажатие (0.5 с) по ссылке открывает меню.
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
  function sameSite(href) {
    try {
      var h = new URL(href).hostname.replace(/^www\./, '');
      var c = location.hostname.replace(/^www\./, '');
      return h === c;
    } catch (e) { return false; }
  }

  window.open = function (u) {
    post({ type: 'popup', url: String(u || '') });
    return {
      closed: false,
      close: function () { this.closed = true; },
      focus: function () {},
      blur: function () {},
      postMessage: function () {}
    };
  };

  window.close = function () {
    post({ type: 'close' });
  };

  document.addEventListener('click', function (e) {
    if (Date.now() < suppressUntil) {
      e.preventDefault();
      e.stopPropagation();
      return;
    }
    var a = linkOf(e.target);
    if (!a) return;
    if (a.target === '_blank') {
      if (sameSite(a.href)) {
        a.target = '_self';
      } else {
        e.preventDefault();
        post({ type: 'popup', url: a.href });
      }
    }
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

Future<String> _jsString(WebViewController c, String expr) async {
  final raw = await c.runJavaScriptReturningResult(expr);
  var s = raw.toString();
  if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
    s = jsonDecode(s) as String;
  }
  return s;
}

// ---------- история ----------

class HistoryEntry {
  HistoryEntry(this.url, this.title, this.time);

  final String url;
  final String title;
  final int time;

  Map<String, dynamic> toJson() => {'url': url, 'title': title, 'time': time};

  factory HistoryEntry.fromJson(Map<String, dynamic> j) => HistoryEntry(
        j['url'] as String,
        (j['title'] ?? '') as String,
        j['time'] as int,
      );
}

Future<List<HistoryEntry>> loadHistory() async {
  final p = await SharedPreferences.getInstance();
  final raw = p.getString(_historyKey);
  if (raw == null) return [];
  try {
    return (jsonDecode(raw) as List)
        .map((e) => HistoryEntry.fromJson(e as Map<String, dynamic>))
        .toList();
  } catch (_) {
    return [];
  }
}

Future<void> saveHistory(List<HistoryEntry> list) async {
  final p = await SharedPreferences.getInstance();
  await p.setString(
    _historyKey,
    jsonEncode(list.map((e) => e.toJson()).toList()),
  );
}

Future<void> _addHistory(String url, String? title) async {
  if (!url.startsWith('http')) return;
  final list = await loadHistory();
  if (list.isNotEmpty && list.first.url == url) return;
  list.insert(
    0,
    HistoryEntry(url, title ?? '', DateTime.now().millisecondsSinceEpoch),
  );
  if (list.length > _maxHistory) list.removeRange(_maxHistory, list.length);
  await saveHistory(list);
}

class BrowserHistoryPage extends StatefulWidget {
  const BrowserHistoryPage({super.key});

  @override
  State<BrowserHistoryPage> createState() => _BrowserHistoryPageState();
}

class _BrowserHistoryPageState extends State<BrowserHistoryPage> {
  List<HistoryEntry> _items = [];
  String _q = '';
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    loadHistory().then((v) {
      if (mounted) {
        setState(() {
          _items = v;
          _loaded = true;
        });
      }
    });
  }

  static String _two(int n) => n.toString().padLeft(2, '0');

  Future<void> _clearAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Очистить историю?'),
        content: const Text('Все записи будут удалены.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Нет'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Очистить'),
          ),
        ],
      ),
    );
    if (ok == true) {
      setState(() => _items.clear());
      await saveHistory(_items);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final q = _q.toLowerCase();
    final shown = _items
        .where((e) =>
            q.isEmpty ||
            e.url.toLowerCase().contains(q) ||
            e.title.toLowerCase().contains(q))
        .toList();

    final rows = <Widget>[];
    String? lastDay;
    for (final e in shown) {
      final d = DateTime.fromMillisecondsSinceEpoch(e.time);
      final day = '${_two(d.day)}.${_two(d.month)}.${d.year}';
      if (day != lastDay) {
        rows.add(Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(day, style: tt.labelLarge),
        ));
        lastDay = day;
      }
      rows.add(Dismissible(
        key: ValueKey('${e.time}|${e.url}'),
        direction: DismissDirection.endToStart,
        background: Container(
          color: Theme.of(context).colorScheme.errorContainer,
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 20),
          child: const Icon(Icons.delete_outline),
        ),
        onDismissed: (_) {
          setState(() => _items.remove(e));
          saveHistory(_items);
        },
        child: ListTile(
          title: Text(
            e.title.isEmpty ? e.url : e.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${e.url}\n${_two(d.hour)}:${_two(d.minute)}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          onTap: () => Navigator.pop(context, e.url),
        ),
      ));
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('История'),
        actions: [
          if (_items.isNotEmpty)
            IconButton(
              tooltip: 'Очистить историю',
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: _clearAll,
            ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: TextField(
              decoration: const InputDecoration(
                hintText: 'Поиск в истории',
                prefixIcon: Icon(Icons.search),
                isDense: true,
                border: OutlineInputBorder(),
              ),
              onChanged: (v) => setState(() => _q = v),
            ),
          ),
          Expanded(
            child: !_loaded
                ? const Center(child: CircularProgressIndicator())
                : shown.isEmpty
                    ? const Center(child: Text('История пуста'))
                    : ListView(
                        padding: const EdgeInsets.only(bottom: 24),
                        children: rows,
                      ),
          ),
        ],
      ),
    );
  }
}

// ---------- браузер ----------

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

  /// Адрес, который открыть в новой вкладке. null — восстановить прошлые вкладки.
  final String? startUrl;
  final void Function(String url, Map<String, String> headers) onDownload;

  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  final List<BrowserTab> _tabs = [];
  int _active = 0;
  int _nextId = 1;
  bool _ready = false;
  final _addr = TextEditingController();

  BrowserTab get _cur => _tabs[_active];

  @override
  void initState() {
    super.initState();
    _restore(widget.startUrl);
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
    bool lazy = false,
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
          if (_isCur(tab)) _addr.text = u;
          await _injectGuard(tab);
          try {
            tab.ua = await _jsString(tab.controller, 'navigator.userAgent');
          } catch (_) {}
          if (!tab.openedBySite) {
            String? title;
            try {
              title = await tab.controller.getTitle();
            } catch (_) {}
            await _addHistory(u, title);
          }
          if (mounted) {
            _saveSession();
            _refresh();
          }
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
          // Как в JetBird: переходы не блокируются.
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
    if (url != null && url.isNotEmpty && !lazy) {
      tab.loaded = true;
      try {
        c.loadRequest(Uri.parse(url));
      } catch (_) {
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

  void _onMessage(BrowserTab tab, String raw) {
    final Map<String, dynamic> data;
    try {
      data = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final type = data['type'];

    if (type == 'close') {
      // window.close(): закрываем только вкладки, которые открыл сайт.
      if (tab.openedBySite) _closeTab(tab);
      return;
    }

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

    if (type == 'popup') {
      // Как в JetBird: новое окно — новая вкладка, открывшая страница остаётся.
      _openTab(full, opener: tab, openedBySite: true, focus: true);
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

  /// Загружает адрес в текущую вкладку.
  void _load(BrowserTab tab, Uri u) {
    tab.loaded = true;
    tab.error = null;
    tab.url = u.toString();
    if (_isCur(tab)) _addr.text = u.toString();
    tab.controller.loadRequest(u);
    _refresh();
    _saveSession();
  }

  /// Восстановленные вкладки загружаются при первом показе.
  void _ensureLoaded(BrowserTab t) {
    if (!t.loaded && t.url.isNotEmpty) {
      _load(t, Uri.parse(t.url));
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
    _saveSession();
  }

  void _newTab() {
    if (_tabs.length >= _maxTabs) {
      _snack('Слишком много вкладок');
      return;
    }
    final t = _makeTab(kHome, openedBySite: false);
    setState(() {
      _tabs.add(t);
      _active = _tabs.length - 1;
    });
    _addr.text = kHome;
    _saveSession();
  }

  void _closeAllTabs() {
    setState(() {
      _tabs.clear();
      _active = 0;
    });
    _newTab();
  }

  void _switchTo(BrowserTab t) {
    final i = _tabs.indexOf(t);
    if (i < 0) return;
    setState(() => _active = i);
    _ensureLoaded(t);
    _addr.text = t.url;
    _saveSession();
  }

  /// Закрывает вкладку. Если закрыта текущая, открывается та, что её открыла.
  void _closeTab(BrowserTab t) {
    final i = _tabs.indexOf(t);
    if (i < 0) return;
    final wasCur = i == _active;
    setState(() {
      _tabs.removeAt(i);
      if (_tabs.isNotEmpty) {
        if (wasCur) {
          final oi = t.openerId == null
              ? -1
              : _tabs.indexWhere((x) => x.id == t.openerId);
          _active = oi >= 0 ? oi : (i > 0 ? i - 1 : 0);
        } else if (i < _active) {
          _active--;
        }
      }
    });
    if (_tabs.isEmpty) {
      _newTab();
      return;
    }
    _ensureLoaded(_cur);
    _addr.text = _cur.url;
    _saveSession();
  }

  /// Сохраняет открытые вкладки пользователя (вкладки от сайта не сохраняются).
  Future<void> _saveSession() async {
    final list = _tabs.where((t) => !t.openedBySite && t.url.isNotEmpty).toList();
    final idx = list.indexWhere((t) => identical(t, _cur));
    final p = await SharedPreferences.getInstance();
    await p.setString(
      _sessionKey,
      jsonEncode({
        'urls': list.map((t) => t.url).toList(),
        'active': idx < 0 ? 0 : idx,
      }),
    );
  }

  Future<void> _restore(String? startUrl) async {
    final p = await SharedPreferences.getInstance();
    final start = (startUrl ?? '').trim();

    final saved = <String>[];
    var savedActive = 0;
    final raw = p.getString(_sessionKey);
    if (raw != null) {
      try {
        final m = jsonDecode(raw) as Map<String, dynamic>;
        saved.addAll((m['urls'] as List).cast<String>());
        savedActive = (m['active'] as int?) ?? 0;
      } catch (_) {
        saved.clear();
      }
    }
    if (!mounted) return;

    final tabs = <BrowserTab>[
      for (final u in saved.take(_maxTabs))
        _makeTab(u, openedBySite: false, lazy: true),
    ];
    var active =
        tabs.isEmpty ? 0 : savedActive.clamp(0, tabs.length - 1).toInt();
    if (start.isNotEmpty) {
      tabs.add(_makeTab(
        resolveBrowserInput(start).toString(),
        openedBySite: false,
      ));
      active = tabs.length - 1;
    } else if (tabs.isEmpty) {
      tabs.add(_makeTab(kHome, openedBySite: false));
    }

    setState(() {
      _tabs
        ..clear()
        ..addAll(tabs);
      _active = active;
      _ready = true;
    });
    _ensureLoaded(_cur);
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

  /// Назад: сначала по истории вкладки, потом закрыть вкладку от сайта.
  Future<void> _handleBack({bool leave = true}) async {
    if (await _cur.controller.canGoBack()) {
      _cur.controller.goBack();
      return;
    }
    if (_cur.openedBySite && _tabs.length > 1) {
      _closeTab(_cur);
      return;
    }
    if (leave && mounted) Navigator.pop(context);
  }

  Future<void> _forward() async {
    if (await _cur.controller.canGoForward()) {
      _cur.controller.goForward();
    }
  }

  Future<void> _openHistory() async {
    final url = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const BrowserHistoryPage()),
    );
    if (url != null && url.isNotEmpty) {
      _load(_cur, Uri.parse(url));
    }
  }

  void _reload() {
    if (_cur.loaded) _cur.controller.reload();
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
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: () {
                        Navigator.pop(sheetCtx);
                        _newTab();
                      },
                      icon: const Icon(Icons.add),
                      label: const Text('Новая вкладка'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: () {
                      Navigator.pop(sheetCtx);
                      _closeAllTabs();
                    },
                    child: const Text('Закрыть все'),
                  ),
                ],
              ),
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
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      content: Text(text),
      duration: const Duration(seconds: 3),
    ));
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
    if (!_ready) {
      return Scaffold(
        appBar: AppBar(title: const Text('Браузер')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        await _handleBack(leave: true);
      },
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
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
        bottomNavigationBar: BottomAppBar(
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              IconButton(
                tooltip: 'Назад',
                icon: const Icon(Icons.arrow_back),
                onPressed: () => _handleBack(leave: false),
              ),
              IconButton(
                tooltip: 'Вперёд',
                icon: const Icon(Icons.arrow_forward),
                onPressed: _forward,
              ),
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
              IconButton(
                tooltip: 'История',
                icon: const Icon(Icons.history),
                onPressed: _openHistory,
              ),
              IconButton(
                tooltip: 'Новая вкладка',
                icon: const Icon(Icons.add),
                onPressed: _newTab,
              ),
            ],
          ),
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