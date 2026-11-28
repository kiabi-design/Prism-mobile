import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// Ссылки, которые считаем файлами для загрузки.
final RegExp fileLinkRe = RegExp(
  r'\.(zip|rar|7z|iso|exe|msi|dmg|pkg|apk|ipa|deb|rpm|appimage|pdf|docx?|xlsx?|pptx?|'
  r'mp4|mkv|webm|mov|mp3|flac|wav|m4a|ogg|gguf|safetensors|bin|tar|gz|bz2|xz|epub|torrent)'
  r'(\?|#|$)',
  caseSensitive: false,
);

class FoundLink {
  FoundLink(this.href, this.text);
  final String href;
  final String text;
}

class BrowserPage extends StatefulWidget {
  const BrowserPage({
    super.key,
    required this.startUrl,
    required this.onDownload,
  });

  final String startUrl;
  final void Function(String url, Map<String, String> headers) onDownload;

  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  late final WebViewController _c;
  final _addr = TextEditingController();
  double _loading = 0;
  String _ua = '';
  String _referer = '';

  @override
  void initState() {
    super.initState();
    _addr.text = widget.startUrl;
    _c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onProgress: (p) {
          if (mounted) setState(() => _loading = p / 100);
        },
        onPageStarted: (u) => _addr.text = u,
        onPageFinished: (u) async {
          _addr.text = u;
          _referer = u;
          try {
            _ua = await _jsString('navigator.userAgent');
          } catch (_) {}
          if (mounted) setState(() => _loading = 0);
        },
        onNavigationRequest: (req) {
          // Главный фрейм ведёт на файл: не открываем, а предлагаем скачать.
          if (req.isMainFrame && fileLinkRe.hasMatch(req.url)) {
            _askDownload(req.url);
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
      ));
    _c.loadRequest(Uri.parse(widget.startUrl));
  }

  @override
  void dispose() {
    _addr.dispose();
    super.dispose();
  }

  /// Выполняет JS и возвращает строку. Android и iOS по-разному
  /// оборачивают результат в кавычки, поэтому разворачиваем их.
  Future<String> _jsString(String expr) async {
    final raw = await _c.runJavaScriptReturningResult(expr);
    var s = raw.toString();
    if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
      s = jsonDecode(s) as String;
    }
    return s;
  }

  void _go(String input) {
    var t = input.trim();
    if (t.isEmpty) return;
    if (!t.startsWith('http://') && !t.startsWith('https://')) {
      t = 'https://$t';
    }
    _c.loadRequest(Uri.parse(t));
  }

  Future<void> _scan() async {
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
      decoded = jsonDecode(await _jsString(js)) as List;
    } catch (_) {
      _snack('Не удалось прочитать страницу');
      return;
    }

    final seen = <String>{};
    final links = <FoundLink>[];
    for (final e in decoded) {
      final href = e['href'] as String;
      final isFile = fileLinkRe.hasMatch(href) ||
          href.toLowerCase().contains('download');
      if (isFile && seen.add(href)) {
        links.add(FoundLink(href, e['text'] as String));
      }
    }

    if (!mounted) return;
    if (links.isEmpty) {
      _snack('Файлов на странице не нашёл. Нажмите нужную ссылку в браузере: '
          'приложение перехватит загрузку.');
      return;
    }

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
                  _askDownload(l.href);
                },
              ),
          ],
        ),
      ),
    );
  }

  void _askDownload(String url) {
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
                if (_referer.isNotEmpty) 'referer': _referer,
                if (_ua.isNotEmpty) 'user-agent': _ua,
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
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _c.canGoBack()) {
          _c.goBack();
        } else if (context.mounted) {
          Navigator.pop(context);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: TextField(
            controller: _addr,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.go,
            decoration: const InputDecoration(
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
              tooltip: 'Обновить',
              icon: const Icon(Icons.refresh),
              onPressed: () => _c.reload(),
            ),
          ],
          bottom: (_loading > 0 && _loading < 1)
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: LinearProgressIndicator(value: _loading),
                )
              : null,
        ),
        body: WebViewWidget(controller: _c),
      ),
    );
  }
}