import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Размер блока. Блок скачивается целиком, проверяется и только потом сохраняется.
const int blockSize = 4 * 1024 * 1024;
const int _maxBlockRetries = 6;
const Duration _ioTimeout = Duration(seconds: 30);

enum DlStatus { queued, running, paused, error, checking, done }

/// Категории по расширению. Имя категории — название папки внутри папки загрузок.
const Map<String, List<String>> _categoryExt = {
  'Архивы': ['zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'iso'],
  'Игры и программы': [
    'pkg', 'ipa', 'apk', 'exe', 'msi', 'dmg', 'deb', 'rpm', 'appimage'
  ],
  'Видео': ['mp4', 'mkv', 'webm', 'mov', 'avi'],
  'Музыка': ['mp3', 'flac', 'wav', 'm4a', 'ogg'],
  'Документы': [
    'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'epub', 'txt'
  ],
  'Модели ИИ': ['gguf', 'safetensors'],
};

/// Категория файла по расширению. Всё неизвестное — «Прочее».
String categoryFor(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0) return 'Прочее';
  final ext = name.substring(dot + 1).toLowerCase();
  for (final e in _categoryExt.entries) {
    if (e.value.contains(ext)) return e.key;
  }
  return 'Прочее';
}

class _Fatal implements Exception {
  _Fatal(this.msg);
  final String msg;
  @override
  String toString() => msg;
}

class _Cancelled implements Exception {
  const _Cancelled();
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
    this.expectedSha256,
  }) : created = DateTime.now().millisecondsSinceEpoch;

  final String id;
  final String url;
  final Map<String, String> headers;
  final String? expectedSha256;
  String fileName;
  Directory base; // папка загрузок (корень, категории создаются внутри)
  final Directory work; // блоки и манифест (внутри приложения)
  int connections;
  int created;

  int total = -1;
  String? etag;
  String? lastModified;
  bool ranges = true;
  List<String> hashes = []; // '' = блок не готов
  String? dataPath; // частичный файл, потом готовый файл
  String? savedPath;
  DlStatus status = DlStatus.queued;
  String? error;
  String? note;
  double speed = 0;

  /// Суммарное время активной загрузки по всем сессиям (мс).
  int activeMs = 0;
  DateTime? _sessionStart;

  HttpClient? _client;
  Timer? _ticker;
  Timer? _saveTimer;
  Future<void>? _runFuture;
  Future<void> _saveChain = Future.value();
  final Set<int> _inFlight = {};
  final Set<int> _givenUp = {};
  bool _cancel = false;
  bool _fatal = false;
  int _received = 0;
  int _lastReceived = 0;
  int _plainDone = 0;
  bool _plainFinished = false;

  bool get busy => status == DlStatus.running || status == DlStatus.checking;
  int get blockCount => hashes.length;

  int get doneBlocks {
    var n = 0;
    for (final h in hashes) {
      if (h.isNotEmpty) n++;
    }
    return n;
  }

  bool isInFlight(int i) => _inFlight.contains(i);

  /// Сколько прошло времени активной загрузки (мс), включая текущую сессию.
  int get elapsedMs {
    final s = _sessionStart;
    final cur = s == null ? 0 : DateTime.now().difference(s).inMilliseconds;
    return activeMs + cur;
  }

  /// Оставшееся время в секундах. null, если скорость ещё не определена.
  double? get etaSeconds {
    if (status != DlStatus.running) return null;
    if (total <= 0 || speed < 1) return null;
    final left = total - downloaded;
    if (left <= 0) return 0;
    return left / speed;
  }

  int blockLen(int i) => math.min(blockSize, total - i * blockSize);
  int _offsetOf(int i) => math.min(i * blockSize, total);
  int _blockCount() => (total + blockSize - 1) ~/ blockSize;
  String _blkPath(int i) => '${work.path}/$id.$i.blk';
  String get _mergePath => '${work.path}/$id.merge';
  String get _jsonPath => '${work.path}/$id.json';

  int get downloaded {
    if (status == DlStatus.done) return total > 0 ? total : 0;
    if (!ranges) return _plainDone;
    var sum = 0;
    for (var i = 0; i < hashes.length; i++) {
      if (hashes[i].isNotEmpty) sum += blockLen(i);
    }
    return sum;
  }

  double get progress {
    if (status == DlStatus.done) return 1;
    if (total <= 0) return 0;
    return (downloaded / total).clamp(0.0, 1.0).toDouble();
  }

  // ---------- манифест ----------

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'fileName': fileName,
        'base': base.path,
        'connections': connections,
        'created': created,
        'total': total,
        'etag': etag,
        'lastModified': lastModified,
        'ranges': ranges,
        'hashes': hashes,
        'dataPath': dataPath,
        'savedPath': savedPath,
        'status': status.name,
        'error': error,
        'headers': headers,
        'expectedSha256': expectedSha256,
        'activeMs': activeMs,
      };

  factory Download.fromJson(
      Map<String, dynamic> j, Directory fallbackBase, Directory work) {
    final savedBase = j['base'];
    final st = DlStatus.values.byName(j['status'] as String);
    final d = Download(
      id: j['id'] as String,
      url: j['url'] as String,
      fileName: j['fileName'] as String,
      base: savedBase is String ? Directory(savedBase) : fallbackBase,
      work: work,
      connections: j['connections'] as int,
      headers: Map<String, String>.from((j['headers'] ?? {}) as Map),
      expectedSha256: j['expectedSha256'] as String?,
    )
      ..created = j['created'] as int
      ..total = j['total'] as int
      ..etag = j['etag'] as String?
      ..lastModified = j['lastModified'] as String?
      ..ranges = j['ranges'] as bool
      ..hashes = List<String>.from(j['hashes'] as List)
      ..dataPath = j['dataPath'] as String?
      ..savedPath = j['savedPath'] as String?
      ..error = j['error'] as String?
      ..activeMs = (j['activeMs'] as int?) ?? 0;
    d.status = (st == DlStatus.done || st == DlStatus.error)
        ? st
        : DlStatus.paused;
    return d;
  }

  Future<void> _save() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _saveChain = _saveChain.then((_) async {
      final f = File(_jsonPath);
      final t = File('${f.path}.tmp');
      await t.writeAsString(jsonEncode(toJson()), flush: true);
      await t.rename(f.path);
    }).catchError((_) {});
    return _saveChain;
  }

  /// Сохранение не чаще раза в 2 секунды, чтобы не писать большой манифест на каждый блок.
  void _scheduleSave() {
    _saveTimer ??= Timer(const Duration(seconds: 2), () {
      _saveTimer = null;
      _save();
    });
  }

  // ---------- управление ----------

  bool _allDone() => ranges
      ? hashes.isNotEmpty && hashes.every((h) => h.isNotEmpty)
      : _plainFinished;

  /// ▶: докачивает недостающие блоки. Для готового файла это ремонт на месте.
  void start() {
    if (busy || _runFuture != null || status == DlStatus.done) return;
    _cancel = false;
    _fatal = false;
    error = null;
    note = null;
    _received = 0;
    status = DlStatus.running;
    speed = 0;
    notifyListeners();
    _runFuture = _run();
  }

  Future<void> pause() async {
    final f = _runFuture;
    if (f == null) return;
    _cancel = true;
    _client?.close(force: true);
    await f;
  }

  /// Удаляет блоки и частичный файл, начинает загрузку с нуля.
  Future<void> restart() async {
    await pause();
    await _cleanBlocks();
    final p = dataPath;
    if (p != null) {
      final f = File(p);
      if (await f.exists()) await f.delete();
    }
    dataPath = null;
    savedPath = null;
    hashes = [];
    total = -1;
    etag = null;
    lastModified = null;
    ranges = true;
    _plainDone = 0;
    _plainFinished = false;
    error = null;
    note = null;
    activeMs = 0;
    status = DlStatus.paused;
    await _save();
    start();
  }

  /// Удаляет служебные файлы. Готовый файл удаляется только при deleteFile.
  Future<void> wipe({required bool deleteFile}) async {
    await pause();
    await _cleanBlocks();
    final p = dataPath;
    if (p != null && (savedPath == null || deleteFile)) {
      final f = File(p);
      if (await f.exists()) await f.delete();
    }
    final j = File(_jsonPath);
    if (await j.exists()) await j.delete();
  }

  /// Проверка блоков. Испорченные блоки помечаются, и ▶ докачает только их.
  Future<void> verify() async {
    if (busy || _runFuture != null || !ranges || hashes.isEmpty) return;
    if (dataPath == null) return;
    _cancel = false;
    error = null;
    note = null;
    status = DlStatus.checking;
    notifyListeners();
    final f = _runVerify();
    _runFuture = f;
    await f;
  }

  Future<void> _runVerify() async {
    final merged = savedPath != null;
    var bad = 0;
    var failed = false;
    RandomAccessFile? raf;
    try {
      if (merged) raf = await File(dataPath!).open(mode: FileMode.read);
      for (var i = 0; i < hashes.length && !_cancel; i++) {
        if (hashes[i].isEmpty) continue;
        final len = blockLen(i);
        Uint8List? bytes;
        if (merged) {
          await raf!.setPosition(i * blockSize);
          bytes = await raf.read(len);
        } else {
          final f = File(_blkPath(i));
          if (await f.exists()) bytes = await f.readAsBytes();
        }
        if (bytes == null ||
            bytes.length != len ||
            sha256.convert(bytes).toString() != hashes[i]) {
          hashes[i] = '';
          bad++;
          if (!merged) {
            final f = File(_blkPath(i));
            if (await f.exists()) await f.delete();
          }
        }
        if (i % 16 == 0) notifyListeners();
      }
    } catch (e) {
      failed = true;
      error = 'Проверка не удалась: $e';
    } finally {
      await raf?.close();
    }

    if (failed) {
      status = DlStatus.error;
    } else if (bad > 0) {
      status = DlStatus.error;
      error = merged
          ? 'Повреждено блоков: $bad. Нажмите ▶ — они докачаются и заменятся прямо в файле.'
          : 'Повреждено блоков: $bad. Нажмите ▶ — докачаются только они.';
    } else if (_cancel) {
      status = merged ? DlStatus.done : DlStatus.paused;
    } else {
      status = merged ? DlStatus.done : DlStatus.paused;
      note = 'Проверка пройдена: повреждённых блоков нет.';
    }
    await _save();
    _runFuture = null;
    notifyListeners();
  }

  // ---------- основной цикл ----------

  Future<void> _run() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..autoUncompress = false
      ..userAgent = 'Mozilla/5.0 (compatible; PrismMobile/0.7)';
    _client = client;
    _givenUp.clear();
    _lastReceived = _received;
    _sessionStart = DateTime.now();
    _ticker = Timer.periodic(const Duration(milliseconds: 500), _tick);
    try {
      await work.create(recursive: true);
      if (dataPath == null) {
        await _probe();
        dataPath = '${base.path}/.$id.prism-part';
        hashes = ranges ? List<String>.filled(_blockCount(), '') : <String>[];
        await _save();
      }
      if (ranges) {
        await _workers();
      } else {
        await _plainStream();
      }

      if (_fatal) {
        status = DlStatus.error;
      } else if (_cancel) {
        status = DlStatus.paused;
      } else if (_allDone()) {
        await _finish();
      } else {
        status = DlStatus.error;
        error ??=
            'Не скачалось блоков: ${hashes.where((h) => h.isEmpty).length}. Нажмите ▶ — докачаются только они.';
      }
    } catch (e) {
      if (_cancel && !_fatal) {
        status = DlStatus.paused;
      } else {
        status = DlStatus.error;
        error = e is _Fatal ? e.msg : '$e';
      }
    } finally {
      _ticker?.cancel();
      _ticker = null;
      client.close(force: true);
      _client = null;
      final s = _sessionStart;
      if (s != null) activeMs += DateTime.now().difference(s).inMilliseconds;
      _sessionStart = null;
      speed = 0;
      _runFuture = null;
      await _save();
      notifyListeners();
    }
  }

  void _tick(Timer _) {
    final delta = _received - _lastReceived;
    _lastReceived = _received;
    speed = speed * 0.5 + (delta / 0.5) * 0.5;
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
    final res = await req.close().timeout(_ioTimeout);

    if (res.statusCode == 206) {
      final cr = res.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      final m = RegExp(r'/(\d+)$').firstMatch(cr);
      total = m != null ? int.parse(m.group(1)!) : -1;
      ranges = m != null && total > 0;
    } else if (res.statusCode == 200) {
      ranges = false;
      total = res.contentLength;
    } else {
      final code = res.statusCode;
      await _discard(res);
      throw _Fatal('Сервер ответил HTTP $code');
    }
    etag = res.headers.value(HttpHeaders.etagHeader);
    lastModified = res.headers.value(HttpHeaders.lastModifiedHeader);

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

  // ---------- загрузка блоков ----------

  Future<void> _workers() async {
    final n = math.max(1, math.min(connections, hashes.length));
    await Future.wait(List.generate(n, (_) => _worker()));
  }

  int? _nextBlock() {
    for (var i = 0; i < hashes.length; i++) {
      if (hashes[i].isEmpty &&
          !_inFlight.contains(i) &&
          !_givenUp.contains(i)) {
        return i;
      }
    }
    return null;
  }

  Future<void> _worker() async {
    while (!_cancel) {
      final i = _nextBlock();
      if (i == null) return;
      _inFlight.add(i);
      try {
        await _downloadWithRetry(i);
      } finally {
        _inFlight.remove(i);
        notifyListeners();
      }
    }
  }

  Future<void> _downloadWithRetry(int i) async {
    var fails = 0;
    while (!_cancel) {
      try {
        await _fetchBlock(i);
        return;
      } on _Cancelled {
        return;
      } on _Fatal catch (e) {
        if (!_cancel) {
          _fatal = true;
          error = e.msg;
          _cancel = true;
          _client?.close(force: true);
        }
        return;
      } catch (e) {
        if (_cancel) return;
        fails++;
        if (fails > _maxBlockRetries) {
          _givenUp.add(i);
          error = 'Блок ${i + 1}: $e';
          return;
        }
        await Future.delayed(
            Duration(milliseconds: math.min(15000, 500 * (1 << fails))));
      }
    }
  }

  Future<void> _fetchBlock(int i) async {
    final start = i * blockSize;
    final len = blockLen(i);
    final end = start + len - 1;

    final req = await _client!.getUrl(Uri.parse(url));
    _applyHeaders(req);
    req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    final tag = etag;
    final validator =
        (tag != null && !tag.startsWith('W/')) ? tag : lastModified;
    if (validator != null) {
      req.headers.set(HttpHeaders.ifRangeHeader, validator);
    }
    final res = await req.close().timeout(_ioTimeout);

    if (_cancel) {
      await _discard(res);
      throw const _Cancelled();
    }
    if (res.statusCode != 206) {
      final code = res.statusCode;
      await _discard(res);
      if (code == 200) {
        throw _Fatal('Файл на сервере изменился. Нажмите «Заново».');
      }
      if (code >= 400 && code < 500 && code != 408 && code != 429) {
        throw _Fatal('HTTP $code');
      }
      throw HttpException('HTTP $code');
    }

    final cr = res.headers.value(HttpHeaders.contentRangeHeader) ?? '';
    final m = RegExp(r'bytes (\d+)-(\d+)/(\d+)').firstMatch(cr);
    if (m == null || int.parse(m.group(3)!) != total) {
      await _discard(res);
      throw _Fatal('Размер файла на сервере изменился. Нажмите «Заново».');
    }
    if (int.parse(m.group(1)!) != start || int.parse(m.group(2)!) != end) {
      await _discard(res);
      throw HttpException('Сервер вернул другой диапазон');
    }

    final builder = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(_ioTimeout)) {
      if (_cancel) throw const _Cancelled();
      builder.add(chunk);
      _received += chunk.length;
    }
    final bytes = builder.takeBytes();
    if (bytes.length != len) {
      throw HttpException('Блок пришёл не полностью');
    }

    final hash = sha256.convert(bytes).toString();
    final out = savedPath;
    if (out != null) {
      // Готовый файл: ремонт. Блок пишется прямо на своё место.
      final raf = await File(out).open(mode: FileMode.append);
      try {
        await raf.setPosition(start);
        await raf.writeFrom(bytes);
        await raf.flush();
      } finally {
        await raf.close();
      }
    } else {
      final tmp = File('${_blkPath(i)}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(_blkPath(i));
    }
    hashes[i] = hash;
    _scheduleSave();
  }

  /// Сервер без Range: качаем одним потоком с нуля, докачки нет.
  Future<void> _plainStream() async {
    final p = File(dataPath!);
    if (await p.exists()) await p.delete();
    _plainDone = 0;

    final req = await _client!.getUrl(Uri.parse(url));
    _applyHeaders(req);
    req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final res = await req.close().timeout(_ioTimeout);
    if (res.statusCode != 200) {
      final code = res.statusCode;
      await _discard(res);
      throw _Fatal('HTTP $code');
    }

    final sink = p.openWrite();
    try {
      await for (final chunk in res.timeout(_ioTimeout)) {
        if (_cancel) break;
        sink.add(chunk);
        _plainDone += chunk.length;
        _received += chunk.length;
      }
    } finally {
      await sink.close();
    }
    if (_cancel) return;
    if (total > 0 && _plainDone != total) {
      throw HttpException('Файл скачан не полностью');
    }
    total = _plainDone;
    _plainFinished = true;
  }

  // ---------- сборка ----------

  Future<String> _readOrEmpty(String path) async {
    final f = File(path);
    if (!await f.exists()) return '';
    return f.readAsString();
  }

  Future<int> _readMergeMark() async {
    return int.tryParse((await _readOrEmpty(_mergePath)).trim()) ?? 0;
  }

  Future<void> _writeMergeMark(int n) async {
    await File(_mergePath).writeAsString('$n', flush: true);
  }

  /// Склеивает блоки в частичный файл. Прогресс склейки сохраняется,
  /// поэтому после сбоя она продолжается с места остановки.
  Future<void> _merge() async {
    final p = File(dataPath!);
    var from = await _readMergeMark();
    if (from > hashes.length) from = 0;
    final raf = await p.open(mode: FileMode.append);
    try {
      final len = await raf.length();
      if (len < _offsetOf(from)) {
        throw _Fatal('Часть файла потеряна. Нажмите «Заново».');
      }
      // Убираем всё, что могло записаться после последней отметки.
      await raf.truncate(_offsetOf(from));
      for (var i = from; i < hashes.length; i++) {
        if (_cancel) throw const _Cancelled();
        final bytes = await File(_blkPath(i)).readAsBytes();
        await raf.writeFrom(bytes);
        await raf.flush();
        await _writeMergeMark(i + 1);
        await File(_blkPath(i)).delete();
      }
    } finally {
      await raf.close();
    }
  }

  Future<void> _finish() async {
    status = DlStatus.checking;
    notifyListeners();

    if (savedPath == null) {
      if (ranges) await _merge();
      if (!ranges) _plainFinished = true;
      final target = await _freeTarget();
      await File(dataPath!).rename(target.path);
      savedPath = target.path;
      dataPath = savedPath;
      await _cleanBlocks();
    }

    final want = expectedSha256;
    if (want != null && want.isNotEmpty) {
      final digest = await sha256.bind(File(savedPath!).openRead()).first;
      if (digest.toString() != want) {
        status = DlStatus.error;
        error =
            'SHA-256 не совпал с указанным. Данные, полученные по сети, неверны. Нажмите «Заново».';
        return;
      }
    }
    status = DlStatus.done;
    note = null;
  }

  /// Готовый файл кладётся в папку своей категории внутри папки загрузок.
  Future<File> _freeTarget() async {
    final dir = Directory('${base.path}/${categoryFor(fileName)}');
    await dir.create(recursive: true);
    var target = File('${dir.path}/$fileName');
    var i = 1;
    while (await target.exists()) {
      target = File('${dir.path}/${_suffixed(fileName, i++)}');
    }
    return target;
  }

  Future<void> _cleanBlocks() async {
    for (var i = 0; i < hashes.length; i++) {
      final f = File(_blkPath(i));
      if (await f.exists()) await f.delete();
    }
    final m = File(_mergePath);
    if (await m.exists()) await m.delete();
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

  /// true, если загрузки идут в папку по умолчанию.
  bool get usingDefault => base.path == defaultDir.path;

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

  /// Папка по умолчанию, которую всегда можно создать и которая видна пользователю.
  /// iPhone / LiveContainer: Documents/Prism — видна в «Файлах» → Prism Mobile → Prism.
  /// Android: внешняя папка приложения/Prism.
  static Future<Directory> _makeDefault() async {
    final docs = await getApplicationDocumentsDirectory();
    if (Platform.isAndroid) {
      final ext = await getExternalStorageDirectory();
      return Directory('${(ext ?? docs).path}/Prism');
    }
    return Directory('${docs.path}/Prism');
  }

  Future<void> init(String? preferredDir) async {
    final docs = await getApplicationDocumentsDirectory();
    work = Directory('${docs.path}/.prism');
    await work.create(recursive: true);

    defaultDir = await _makeDefault();
    await defaultDir.create(recursive: true);
    base = defaultDir;

    if (preferredDir != null && await canWrite(Directory(preferredDir))) {
      base = Directory(preferredDir);
    }

    for (final e in work.listSync()) {
      if (e is File && e.path.endsWith('.json')) {
        try {
          final d = Download.fromJson(
              jsonDecode(await e.readAsString()) as Map<String, dynamic>,
              base,
              work);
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

  Download add(
    String url,
    int connections, {
    Map<String, String> headers = const <String, String>{},
    String? expectedSha256,
  }) {
    final d = Download(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      url: url,
      fileName: Download.nameFromUrl(url),
      base: base,
      work: work,
      connections: connections,
      headers: headers,
      expectedSha256: expectedSha256,
    );
    d.addListener(notifyListeners);
    items.insert(0, d);
    notifyListeners();
    d.start();
    return d;
  }

  /// Останавливает загрузку и удаляет служебные файлы.
  /// deleteFile: true также удаляет готовый файл.
  Future<void> remove(Download d, {required bool deleteFile}) async {
    await d.wipe(deleteFile: deleteFile);
    items.remove(d);
    notifyListeners();
  }
}