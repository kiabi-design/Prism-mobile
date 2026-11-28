import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

const int _unknownEnd = 1 << 62;
const int _minSplit = 512 * 1024;
const int _minSeg = 1 << 20;
const int _maxRetries = 6;

enum DlStatus { queued, running, paused, error, merging, done }

/// Сегмент файла: байты [start..end] включительно.
/// Прогресс хранится в part-файле, его длина = скачанное.
class Segment {
  Segment(this.id, this.start, this.end) : pos = start;

  final int id;
  final int start;
  int end;
  int pos;
  bool active = false;
  bool failed = false;

  int get remaining => end - pos + 1;
  bool get complete => pos > end;
}

class _Fatal implements Exception {
  _Fatal(this.msg);
  final String msg;
  @override
  String toString() => msg;
}

class Download extends ChangeNotifier {
  Download({
    required this.id,
    required this.url,
    required this.fileName,
    required this.base,
    required this.work,
    required this.connections,
    this.headers = const <String, String>{},
  }) : created = DateTime.now().millisecondsSinceEpoch;

  final String id;
  final String url;
  final Map<String, String> headers;
  String fileName;
  Directory base; // папка для готового файла
  final Directory work; // части и состояние (внутри приложения)
  int connections;
  int created;
  int total = -1;
  String? etag;
  bool ranges = true;
  List<Segment> segments = [];
  DlStatus status = DlStatus.queued;
  String? error;
  String? savedPath;
  double speed = 0;

  int _nextSegId = 0;
  bool _cancel = false;
  HttpClient? _client;
  Timer? _ticker;
  int _lastBytes = 0;
  Future<void>? _runFuture;
  Future<void> _saveChain = Future.value();

  bool get busy => status == DlStatus.running || status == DlStatus.merging;

  int get downloaded => segments.fold(0, (a, s) => a + (s.pos - s.start));

  double get progress {
    if (status == DlStatus.done) return 1;
    if (total <= 0) return 0;
    return (downloaded / total).clamp(0.0, 1.0).toDouble();
  }

  // ---------- состояние на диске ----------

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'fileName': fileName,
        'base': base.path,
        'connections': connections,
        'created': created,
        'total': total,
        'etag': etag,
        'ranges': ranges,
        'status': status.name,
        'error': error,
        'savedPath': savedPath,
        'headers': headers,
        'nextSegId': _nextSegId,
        'segments': [
          for (final s in segments) {'id': s.id, 'start': s.start, 'end': s.end}
        ],
      };

  factory Download.fromJson(
      Map<String, dynamic> j, Directory fallbackBase, Directory work) {
    final savedBase = j['base'];
    final d = Download(
      id: j['id'],
      url: j['url'],
      fileName: j['fileName'],
      base: savedBase is String ? Directory(savedBase) : fallbackBase,
      work: work,
      connections: j['connections'],
      headers: Map<String, String>.from((j['headers'] ?? {}) as Map),
    )
      ..created = j['created']
      ..total = j['total']
      ..etag = j['etag']
      ..ranges = j['ranges']
      ..error = j['error']
      ..savedPath = j['savedPath']
      .._nextSegId = j['nextSegId']
      ..segments = [
        for (final s in j['segments']) Segment(s['id'], s['start'], s['end'])
      ];
    final st = DlStatus.values.byName(j['status']);
    d.status = (st == DlStatus.done || st == DlStatus.error)
        ? st
        : DlStatus.paused;
    return d;
  }

  Future<void> _save() {
    _saveChain = _saveChain.then((_) async {
      final f = File('${work.path}/$id.json');
      final t = File('${f.path}.tmp');
      await t.writeAsString(jsonEncode(toJson()));
      await t.rename(f.path);
    }).catchError((_) {});
    return _saveChain;
  }

  File _part(Segment s) => File('${work.path}/$id.${s.id}.part');

  Future<void> _syncPos(Segment s) async {
    final f = _part(s);
    final len = await f.exists() ? await f.length() : 0;
    s.pos = math.min(s.start + len, s.end + 1);
  }

  Future<void> loadProgress() async {
    if (status == DlStatus.done) return;
    for (final s in segments) {
      s.failed = false;
      s.active = false;
      if (ranges) {
        await _syncPos(s);
      } else {
        s.pos = s.start;
      }
    }
  }

  // ---------- управление ----------

  void start() {
    if (busy) return;
    _cancel = false;
    error = null;
    status = DlStatus.running;
    speed = 0;
    notifyListeners();
    _runFuture = _run();
  }

  Future<void> pause() async {
    if (_runFuture == null) return;
    _cancel = true;
    _client?.close(force: true);
    await _runFuture;
  }

  Future<void> wipe({required bool deleteFile}) async {
    for (final s in segments) {
      final f = _part(s);
      if (await f.exists()) await f.delete();
    }
    final tmp = File('${work.path}/$id.tmp');
    if (await tmp.exists()) await tmp.delete();
    final j = File('${work.path}/$id.json');
    if (await j.exists()) await j.delete();
    if (deleteFile && savedPath != null) {
      final f = File(savedPath!);
      if (await f.exists()) await f.delete();
    }
  }

  // ---------- основной цикл ----------

  Future<void> _run() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..autoUncompress = false
      ..userAgent = 'Mozilla/5.0 (compatible; PrismMobile/0.4)';
    _client = client;
    try {
      await work.create(recursive: true);
      if (segments.isEmpty) {
        await _probe();
        _plan();
        await _save();
      } else {
        await loadProgress();
      }
      notifyListeners();
      _lastBytes = downloaded;
      _ticker = Timer.periodic(const Duration(milliseconds: 500), _tick);

      final n = ranges ? connections : 1;
      await Future.wait(List.generate(n, (_) => _worker()));
      _ticker?.cancel();

      if (_cancel) {
        status = DlStatus.paused;
      } else if (segments.every((s) => s.complete)) {
        await _merge();
        status = DlStatus.done;
      } else {
        status = DlStatus.error;
        error ??=
            'Часть сегментов не скачалась. Нажмите ▶: докачаются только они.';
      }
    } catch (e) {
      status = _cancel ? DlStatus.paused : DlStatus.error;
      if (!_cancel) error = e is _Fatal ? e.msg : '$e';
    } finally {
      _ticker?.cancel();
      client.close(force: true);
      _client = null;
      speed = 0;
      _runFuture = null;
      await _save();
      notifyListeners();
    }
  }

  void _tick(Timer _) {
    final now = downloaded;
    final instant = (now - _lastBytes) / 0.5;
    speed = speed == 0 ? instant : speed * 0.6 + instant * 0.4;
    _lastBytes = now;
    notifyListeners();
  }

  // ---------- разведка ----------

  void _applyHeaders(HttpClientRequest r) {
    headers.forEach((k, v) => r.headers.set(k, v));
  }

  Future<void> _discard(HttpClientResponse r) async {
    final sub = r.listen((_) {});
    await sub.cancel();
  }

  Future<void> _probe() async {
    final req = await _client!.getUrl(Uri.parse(url));
    _applyHeaders(req);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
    req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final res = await req.close().timeout(const Duration(seconds: 30));

    if (res.statusCode == 206) {
      final cr = res.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      final m = RegExp(r'/(\d+)$').firstMatch(cr);
      ranges = m != null;
      total = m != null ? int.parse(m.group(1)!) : -1;
    } else if (res.statusCode == 200) {
      ranges = false;
      total = res.contentLength;
    } else {
      final code = res.statusCode;
      await _discard(res);
      throw _Fatal('Сервер ответил HTTP $code');
    }
    etag = res.headers.value(HttpHeaders.etagHeader);

    final cd = res.headers.value('content-disposition');
    if (cd != null) {
      final m = RegExp('filename\\*?=(?:UTF-8\'\')?"?([^";]+)"?',
              caseSensitive: false)
          .firstMatch(cd);
      if (m != null) {
        var name = m.group(1)!;
        try {
          name = Uri.decodeComponent(name);
        } catch (_) {}
        fileName = _sanitize(name);
      }
    }
    await _discard(res);
  }

  static String _sanitize(String s) {
    final t = s.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    return t.isEmpty ? 'download' : t;
  }

  static String nameFromUrl(String url) {
    try {
      final segs =
          Uri.parse(url).pathSegments.where((e) => e.isNotEmpty).toList();
      if (segs.isEmpty) return 'download';
      return _sanitize(Uri.decodeComponent(segs.last));
    } catch (_) {
      return 'download';
    }
  }

  void _plan() {
    segments = [];
    if (!ranges || total <= 0) {
      segments.add(
          Segment(_nextSegId++, 0, total > 0 ? total - 1 : _unknownEnd));
      return;
    }
    final n = math.max(1, math.min(connections, total ~/ _minSeg));
    final size = (total / n).ceil();
    for (var i = 0; i < n; i++) {
      final s = i * size;
      final e = math.min(total - 1, s + size - 1);
      if (s > e) break;
      segments.add(Segment(_nextSegId++, s, e));
    }
  }

  // ---------- воркеры ----------

  Future<void> _worker() async {
    while (!_cancel) {
      final s = _claim();
      if (s == null) return;
      try {
        await _runSegment(s);
      } finally {
        s.active = false;
      }
    }
  }

  Segment? _claim() {
    for (final s in segments) {
      if (!s.active && !s.complete && !s.failed) {
        s.active = true;
        return s;
      }
    }
    if (!ranges) return null;
    Segment? victim;
    for (final s in segments) {
      if (s.active &&
          s.remaining >= 2 * _minSplit &&
          (victim == null || s.remaining > victim.remaining)) {
        victim = s;
      }
    }
    if (victim == null) return null;
    final mid = victim.pos + victim.remaining ~/ 2;
    final ns = Segment(_nextSegId++, mid, victim.end)..active = true;
    victim.end = mid - 1;
    segments.add(ns);
    unawaited(_save());
    return ns;
  }

  Future<void> _runSegment(Segment s) async {
    var fails = 0;
    while (!_cancel && !s.complete) {
      final before = s.pos;
      try {
        await _fetch(s);
      } on _Fatal catch (e) {
        error = e.msg;
        s.failed = true;
        return;
      } catch (e) {
        if (_cancel) return;
        if (ranges) await _syncPos(s);
        if (s.pos > before) fails = 0;
        fails++;
        if (fails > _maxRetries) {
          s.failed = true;
          error = 'Сегмент ${s.id}: $e';
          return;
        }
        final delay = math.min(15000, 500 * (1 << fails));
        await Future.delayed(Duration(milliseconds: delay));
      }
    }
  }

  Future<void> _fetch(Segment s) async {
    final part = _part(s);
    if (ranges) {
      await _syncPos(s);
      if (s.complete) return;
    } else {
      if (await part.exists()) await part.delete();
      s.pos = s.start;
    }

    final req = await _client!.getUrl(Uri.parse(url));
    _applyHeaders(req);
    req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    if (ranges) {
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=${s.pos}-${s.end}');
      final tag = etag;
      if (tag != null && !tag.startsWith('W/')) {
        req.headers.set(HttpHeaders.ifRangeHeader, tag);
      }
    }
    final res = await req.close().timeout(const Duration(seconds: 30));

    final code = res.statusCode;
    if (ranges ? code != 206 : code != 200) {
      await _discard(res);
      if (ranges && code == 200) {
        throw _Fatal(
            'Файл на сервере изменился или сервер игнорирует Range. Удалите загрузку и начните заново.');
      }
      if (code >= 400 && code < 500 && code != 408 && code != 429) {
        throw _Fatal('HTTP $code');
      }
      throw HttpException('HTTP $code');
    }
    if (ranges) {
      final cr = res.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      final m = RegExp(r'bytes (\d+)-').firstMatch(cr);
      if (m == null || int.parse(m.group(1)!) != s.pos) {
        await _discard(res);
        throw const HttpException('Сервер вернул не тот диапазон');
      }
    }

    final raf = await part.open(mode: FileMode.append);
    try {
      await for (final chunk in res.timeout(const Duration(seconds: 30))) {
        if (_cancel) break;
        final allowed = s.end - s.pos + 1;
        if (allowed <= 0) break;
        final n = math.min(chunk.length, allowed);
        s.pos += n;
        await raf.writeFrom(chunk, 0, n);
        if (s.pos > s.end) break;
      }
    } finally {
      await raf.close();
    }
    if (_cancel) return;

    if (!ranges) {
      if (total > 0 && s.pos != total) {
        throw const HttpException('Файл скачан не полностью');
      }
      s.end = s.pos - 1;
      total = s.pos;
      return;
    }
    if (!s.complete) throw const HttpException('Соединение оборвалось');
  }

  // ---------- сборка ----------

  Future<void> _merge() async {
    status = DlStatus.merging;
    notifyListeners();
    final sorted = [...segments]..sort((a, b) => a.start.compareTo(b.start));
    final tmp = File('${work.path}/$id.tmp');

    // 1. Склеиваем части во временный файл внутри приложения.
    try {
      final out = tmp.openWrite();
      try {
        for (final s in sorted) {
          final need = s.end - s.start + 1;
          final f = _part(s);
          if (!await f.exists() || await f.length() < need) {
            throw _Fatal('Часть ${s.id} повреждена. Нажмите ▶ для докачки.');
          }
          await out.addStream(f.openRead(0, need));
        }
      } finally {
        await out.close();
      }
    } catch (_) {
      await loadProgress();
      rethrow;
    }

    // 2. Копируем в выбранную папку. Части удаляем только после успеха,
    //    поэтому при ошибке записи докачка не начинается с нуля.
    File? target;
    try {
      target = await _freeTarget();
      await tmp.copy(target.path);
    } catch (_) {
      if (target != null && await target.exists()) {
        await target.delete();
      }
      throw _Fatal(
          'Нет доступа к папке «${base.path}». Скачанное сохранено: выберите другую папку в настройках и нажмите ▶.');
    }

    savedPath = target.path;
    await tmp.delete();
    for (final s in segments) {
      final f = _part(s);
      if (await f.exists()) await f.delete();
    }
  }

  Future<File> _freeTarget() async {
    var target = File('${base.path}/$fileName');
    var i = 1;
    while (await target.exists()) {
      target = File('${base.path}/${_suffixed(fileName, i++)}');
    }
    return target;
  }

  static String _suffixed(String name, int n) {
    final i = name.lastIndexOf('.');
    return i > 0
        ? '${name.substring(0, i)} ($n)${name.substring(i)}'
        : '$name ($n)';
  }
}

class DownloadManager extends ChangeNotifier {
  final List<Download> items = [];
  late Directory defaultDir;
  late Directory base;
  late Directory work;

  /// Проверяет, что в папку можно писать.
  static Future<bool> canWrite(Directory d) async {
    try {
      if (!await d.exists()) await d.create(recursive: true);
      final f = File('${d.path}/.prism_probe');
      await f.writeAsString('ok');
      await f.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> init(String? preferredDir) async {
    final docs = await getApplicationDocumentsDirectory();
    work = Directory('${docs.path}/.prism');
    await work.create(recursive: true);

    defaultDir = Platform.isAndroid
        ? (await getExternalStorageDirectory() ?? docs)
        : docs;
    base = defaultDir;
    if (preferredDir != null && await canWrite(Directory(preferredDir))) {
      base = Directory(preferredDir);
    }

    for (final e in work.listSync()) {
      if (e is File && e.path.endsWith('.json')) {
        try {
          final d = Download.fromJson(
              jsonDecode(await e.readAsString()), base, work);
          await d.loadProgress();
          d.addListener(notifyListeners);
          items.add(d);
        } catch (_) {}
      }
    }
    items.sort((a, b) => b.created.compareTo(a.created));
    notifyListeners();
  }

  /// Меняет папку для новых загрузок. null — вернуть папку по умолчанию.
  Future<bool> setBaseDir(String? path) async {
    final d = path == null ? defaultDir : Directory(path);
    if (!await canWrite(d)) return false;
    base = d;
    notifyListeners();
    return true;
  }

  Download add(String url, int connections,
      {Map<String, String> headers = const <String, String>{}}) {
    final d = Download(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      url: url,
      fileName: Download.nameFromUrl(url),
      base: base,
      work: work,
      connections: connections,
      headers: headers,
    );
    d.addListener(notifyListeners);
    items.insert(0, d);
    notifyListeners();
    d.start();
    return d;
  }

  /// Останавливает загрузку и удаляет её части.
  /// deleteFile: true также удаляет уже готовый файл.
  Future<void> remove(Download d, {required bool deleteFile}) async {
    await d.pause();
    await d.wipe(deleteFile: deleteFile);
    items.remove(d);
    notifyListeners();
  }
}