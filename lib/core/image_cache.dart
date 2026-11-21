import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'image_worker.dart';

import 'package:pointycastle/api.dart' show KeyParameter, ParametersWithIV;
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/cbc.dart';

import 'jm_protocol.dart';
import 'jm_service.dart';
import 'app_log.dart';
import 'net_throttle.dart';

class ImageCacheManager {
  ImageCacheManager._();
  static final ImageCacheManager instance = ImageCacheManager._();

  Directory? _dir;

  final Map<String, ui.Image> _uiCache = {};

  final Map<String, Uint8List> _bytesCache = {};

  final Map<String, Future<Uint8List?>> _inflight = {};

  final LinkedHashSet<String> _lru = LinkedHashSet<String>();

  final Map<String, int> _bytesSize = {};

  final Map<String, int> _uiSize = {};

  final Set<String> _pinned = {};

  static const int _maxBytesTotal = 96 * 1024 * 1024;

  static const int _maxUiTotal = 320 * 1024 * 1024;

  /// 是否每次写入即强制落盘。
  /// 离线下载开 true（下载完必须可靠）；边看边缓存用 false（速度优先）。
  bool flushWrites = false;

  static const int _maxUiImages = 320;
  static const int _maxBytes = 512;

  int _bytesTotal = 0;
  int _uiTotal = 0;

  int get memoryBytes => _bytesTotal + _uiTotal;

  static const int _maxConcurrent = 6;
  int _active = 0;
  final List<Future<void> Function()> _waiting = [];

  static const String _cacheSecret = 'jmoe-cache-v1-9f3a7c';

  static Uint8List _keyFor(String url) {
    final digest = sha256.convert(utf8.encode('$_cacheSecret|$url')).bytes;
    return Uint8List.fromList(digest.sublist(0, 32));
  }

  static final math.Random _rnd = math.Random.secure();

  static Uint8List _randomIv() {
    final iv = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      iv[i] = _rnd.nextInt(256);
    }
    return iv;
  }

  static const List<int> _magic = [0x4A, 0x4D, 0x43, 0x01];

  static const List<int> _magicReady = [0x4A, 0x4D, 0x43, 0x02];

  static Uint8List encryptBytes(
    Uint8List plain,
    String url, {
    bool ready = false,
  }) {
    final iv = _randomIv();
    final cipher = CBCBlockCipher(AESEngine())
      ..init(true, ParametersWithIV(KeyParameter(_keyFor(url)), iv));
    final padLen = 16 - (plain.length % 16);
    final padded = Uint8List(plain.length + padLen)
      ..setRange(0, plain.length, plain)
      ..fillRange(plain.length, plain.length + padLen, padLen);
    final out = Uint8List(padded.length);
    for (var off = 0; off < padded.length; off += 16) {
      cipher.processBlock(padded, off, out, off);
    }
    return Uint8List.fromList([
      ...(ready ? _magicReady : _magic),
      ...iv,
      ...out,
    ]);
  }

  static bool isReadyFormat(Uint8List raw) {
    if (raw.length < 4) return false;
    for (var i = 0; i < 4; i++) {
      if (raw[i] != _magicReady[i]) return false;
    }
    return true;
  }

  /// 判断 20 字节头之后是否为明文图片（区分新旧缓存格式）。
  static bool _isPlain(Uint8List raw) {
    if (raw.length < 24) return false;
    final b0 = raw[20];
    final b1 = raw[21];
    // JPEG: FF D8
    if (b0 == 0xFF && b1 == 0xD8) return true;
    // PNG: 89 50
    if (b0 == 0x89 && b1 == 0x50) return true;
    // WebP: 52 49 ("RIFF")
    if (b0 == 0x52 && b1 == 0x49) return true;
    return false;
  }

  static Uint8List? decryptBytes(Uint8List raw, String url) {
    try {
      if (raw.length < 4 + 16 + 16) return null;
      var ok = true;
      for (var i = 0; i < 4; i++) {
        if (raw[i] != _magic[i]) {
          ok = false;
          break;
        }
      }
      if (!ok) {
        ok = true;
        for (var i = 0; i < 4; i++) {
          if (raw[i] != _magicReady[i]) {
            ok = false;
            break;
          }
        }
      }
      if (!ok) return null;
      final iv = Uint8List.sublistView(raw, 4, 20);
      final body = Uint8List.sublistView(raw, 20);
      final cipher = CBCBlockCipher(AESEngine())
        ..init(false, ParametersWithIV(KeyParameter(_keyFor(url)), iv));
      final out = Uint8List(body.length);
      for (var off = 0; off < body.length; off += 16) {
        cipher.processBlock(body, off, out, off);
      }
      final pad = out.last;
      if (pad < 1 || pad > 16 || pad > out.length) return out;
      return Uint8List.sublistView(out, 0, out.length - pad);
    } catch (_) {
      return null;
    }
  }

  Future<Directory> _ensureDir() async {
    if (_dir != null) return _dir!;
    final base = await getApplicationCacheDirectory();
    final d = Directory('${base.path}/imgcache');
    if (!d.existsSync()) d.createSync(recursive: true);
    _dir = d;
    return d;
  }

  Future<void> ensureReady() async {
    await _ensureDir();
  }

  bool get dirReady => _dir != null;

  String _keyOf(String url) => md5.convert(utf8.encode(url)).toString();

  File? _fileFor(String url) {
    if (_dir == null) return null;
    return File('${_dir!.path}/${_keyOf(url)}.jmc');
  }

  Uint8List? readSync(String url) {
    final mem = _bytesCache[url];
    if (mem != null) {
      _touch(url);
      return mem;
    }
    return null;
  }

  Future<Uint8List?> readDiskOnly(String url) async {
    try {
      final d = _dir;
      if (d == null) return null;
      final raw = await File('${d.path}/${_keyOf(url)}.jmc').readAsBytes();
      if (raw.length > 24 && _isPlain(raw)) {
        return Uint8List.sublistView(raw, 20);
      }
      final plain = decryptBytes(raw, url);
      if (plain == null || plain.isEmpty) return null;
      return plain;
    } catch (_) {
      return null;
    }
  }

  Future<({Uint8List bytes, bool ready})?> readDiskTagged(
    String url,
  ) async {
    try {
      // _dir 已在 main 里 ensureReady 过，这里不再 await _ensureDir()：
      // 那是每页一次的多余异步跳转。
      final d = _dir;
      if (d == null) return null;
      final f = File('${d.path}/${_keyOf(url)}.jmc');
      // 只做一次 IO：直接读，不存在会抛异常，省掉 existsSync 那次 syscall。
      final raw = await f.readAsBytes();
      if (raw.length < 20) return null;
      final ready = isReadyFormat(raw);
      // 新格式（明文）：直接切片，零 CPU
      if (_isPlain(raw)) {
        return (bytes: Uint8List.sublistView(raw, 20), ready: ready);
      }
      // 旧格式（加密）：仍需解密一次以兼容
      if (raw.length < 36) return null;
      final plain = decryptBytes(raw, url);
      if (plain == null || plain.isEmpty) return null;
      return (bytes: plain, ready: ready);
    } catch (_) {
      return null;
    }
  }

  /// 预读一页的原始字节到内存（不解码）。
  ///
  /// 滑动时每页要 读盘(22~43ms) + 解码(25~90ms) 串行完成。
  /// 提前把字节读进来，解码阶段就只剩纯计算。
  /// 必须连 ready 标记一起存 —— 丢了它会把未还原的图当成成品
  /// 直接显示，画面就会撕裂。
  final Map<String, ({Uint8List bytes, bool ready})> _prefetched = {};
  final LinkedHashSet<String> _prefetchLru = LinkedHashSet<String>();
  static const int _maxPrefetchBytes = 12 * 1024 * 1024;

  int _prefetchedSize = 0;

  void _putPrefetched(String url, Uint8List bytes, bool ready) {
    if (_prefetched.containsKey(url)) return;
    _prefetched[url] = (bytes: bytes, ready: ready);
    _prefetchLru.add(url);
    _prefetchedSize += bytes.length;
    while (_prefetchedSize > _maxPrefetchBytes && _prefetchLru.isNotEmpty) {
      final k = _prefetchLru.first;
      _prefetchLru.remove(k);
      final v = _prefetched.remove(k);
      if (v != null) _prefetchedSize -= v.bytes.length;
    }
    if (_prefetchedSize < 0) _prefetchedSize = 0;
  }

  Future<void> prefetchBytes(String url) async {
    if (url.isEmpty) return;
    if (_prefetched.containsKey(url)) return;
    final tagged = await readDiskTagged(url);
    if (tagged == null || tagged.bytes.isEmpty) return;
    _putPrefetched(url, tagged.bytes, tagged.ready);
  }

  /// 取出预读的字节与真实 ready 标记。
  ({Uint8List bytes, bool ready})? takePrefetched(String url) =>
      _prefetched[url];

  /// 只读文件前 64KB 解析尺寸，不读整页。
  ///
  /// `_probeAllRatios` 会逐页调用；每页读满 300KB 的话，
  /// 一章 80 页就是 24MB 的无谓 IO，而且和滑动抢带宽。
  /// JPEG 的 SOF / PNG 的 IHDR 都在文件头部，64KB 足够。
  /// 新格式缓存是明文，直接读头即可；旧加密格式退回读整页。
  Future<({int width, int height})?> probeSizeFromFile(String url) async {
    RandomAccessFile? raf;
    try {
      final d = _dir;
      if (d == null) return null;
      final f = File('${d.path}/${_keyOf(url)}.jmc');
      raf = await f.open();
      final head = await raf.read(20 + 65536);
      if (head.length < 24) return null;
      if (_isPlain(head)) {
        final body = Uint8List.sublistView(head, 20);
        return await probeSize(body);
      }
      // 旧加密格式：无法只解头部（CBC 链式依赖），退回整页
      return null;
    } catch (_) {
      return null;
    } finally {
      await raf?.close();
    }
  }

  /// 磁盘上是否存在**有效**缓存。
  ///
  /// 只判 exists 不够：写入中断会留下 0 字节或截断文件，
  /// 那种情况读取必然失败，却会让上层误判为"已缓存"。
  bool hasDisk(String url) {
    final d = _dir;
    if (d == null) return false;
    try {
      final f = File('${d.path}/${_keyOf(url)}.jmc');
      if (!f.existsSync()) return false;
      // magic(4) + iv(16) + 至少一个块(16)
      return f.lengthSync() >= 36;
    } catch (_) {
      return false;
    }
  }

  Future<Uint8List?> load(
    String url, {
    Future<Uint8List?> Function(String url)? fetcher,
    bool persist = false,
  }) async {
    final mem = _bytesCache[url];
    if (mem != null) {
      _touch(url);
      return mem;
    }
    final pending = _inflight[url];
    if (pending != null) return pending;

    final future = _loadQueued(url, fetcher, persist);
    _inflight[url] = future;
    try {
      return await future;
    } finally {
      _inflight.remove(url);
    }
  }

  Future<Uint8List?> _loadQueued(
    String url,
    Future<Uint8List?> Function(String url)? fetcher,
    bool persist,
  ) async {
    if (_active >= _maxConcurrent) {
      final completer = Completer<void>();
      _waiting.add(() async => completer.complete());
      await completer.future;
    }
    _active++;
    try {
      return await _loadInternal(url, fetcher, persist);
    } finally {
      _active--;
      if (_waiting.isNotEmpty) {
        final next = _waiting.removeAt(0);
        unawaited(next());
      }
    }
  }

  Future<Uint8List?> _loadInternal(
    String url,
    Future<Uint8List?> Function(String url)? fetcher,
    bool persist,
  ) async {
    final mem = _bytesCache[url];
    if (mem != null) {
      _touch(url);
      return mem;
    }
    await _ensureDir();
    final f = _fileFor(url);
    if (f != null && f.existsSync()) {
      try {
        final plain = decryptBytes(await f.readAsBytes(), url);
        if (plain != null && plain.isNotEmpty) {
          _putBytes(url, plain);
          return plain;
        }
      } catch (_) {}
    }
    final bytes = await fetcher?.call(url);
    if (bytes == null || bytes.isEmpty) return null;
    await NetThrottle.instance.consume(bytes.length);
    _putBytes(url, bytes);
    if (persist) {
      unawaited(
        Future(() async {
          try {
            final enc = encryptBytes(bytes, url);
            await f?.writeAsBytes(enc, flush: false);
          } catch (_) {}
        }),
      );
    }
    return bytes;
  }

  Future<bool> persistBytes(
    String url,
    Uint8List bytes, {
    bool overwrite = false,
    bool ready = false,
  }) async {
    try {
      await _ensureDir();
      final f = _fileFor(url);
      if (f == null) return false;
      if (!overwrite && await f.exists() && await f.length() > 0) {
        return true;
      }
      // 不再 AES 加密。这些是已还原的漫画图，属于公开内容，
      // 加密只带来纯 CPU 开销：解密 300KB 实测 60~80ms，
      // 而这段正好落在滑动路径上 —— 是"划一页卡一下"的主因。
      // 头部保留 magic(4) + 16 字节占位，与旧格式长度对齐。
      final out = Uint8List(20 + bytes.length);
      out.setRange(0, 4, ready ? _magicReady : _magic);
      out.setRange(20, 20 + bytes.length, bytes);
      await f.writeAsBytes(out, flush: flushWrites);
      return true;
    } catch (e) {
      unawaited(AppLog.instance.log('IMG', 'persist failed $url: $e'));
      return false;
    }
  }

  Future<Uint8List?> loadForDownload(
    String url, {
    Future<Uint8List?> Function(String url)? fetcher,
  }) {
    return load(url, fetcher: fetcher, persist: true);
  }

  bool isCached(String url) =>
      _bytesCache.containsKey(url) ||
      (_fileFor(url)?.existsSync() ?? false);

  void _putBytes(String url, Uint8List b) {
    final old = _bytesSize[url];
    if (old != null) _bytesTotal -= old;
    _bytesCache[url] = b;
    _bytesSize[url] = b.length;
    _bytesTotal += b.length;
    _touch(url);
    _evictBytes();
  }

  void _evictBytes() {
    var guard = 0;
    while ((_bytesTotal > _maxBytesTotal || _bytesCache.length > _maxBytes) &&
        guard++ < 4096) {
      if (_lru.isEmpty) break;
      var evictKey = '';
      for (final k in _lru) {
        if (!_pinned.contains(k)) {
          evictKey = k;
          break;
        }
      }
      if (evictKey.isEmpty) break;
      final oldest = evictKey;
      _lru.remove(oldest);
      _bytesCache.remove(oldest);
      final sz = _bytesSize.remove(oldest);
      if (sz != null) _bytesTotal -= sz;
      if (_bytesTotal < 0) _bytesTotal = 0;
    }
  }

  void pin(String url) {
    if (url.isEmpty) return;
    _pinned.add(url);
    _touch(url);
  }

  void unpin(String url) {
    _pinned.remove(url);
  }

  void _touch(String url) {
    _lru.remove(url);
    _lru.add(url);
  }

  ui.Image? getUiSync(String url) => _uiCache[url];

  void putUi(String url, ui.Image img) {
    final old = _uiSize[url];
    if (old != null) _uiTotal -= old;
    _uiCache[url] = img;
    final sz = img.width * img.height * 4;
    _uiSize[url] = sz;
    _uiTotal += sz;
    _touchUi(url);
    var guard = 0;
    while ((_uiTotal > _maxUiTotal || _uiCache.length > _maxUiImages) &&
        guard++ < 4096) {
      if (_uiLru.isEmpty) break;
      final oldest = _uiLru.first;
      if (oldest == url) break;
      _uiLru.remove(oldest);
      final removed = _uiCache.remove(oldest);
      if (removed == null) continue;
      final s = _uiSize.remove(oldest);
      if (s != null) _uiTotal -= s;
    }
    if (_uiTotal < 0) _uiTotal = 0;
  }

  final LinkedHashSet<String> _uiLru = LinkedHashSet<String>();

  void trimToPages(int maxPages) {
    var guard = 0;
    while (_uiCache.length > maxPages && _uiLru.isNotEmpty && guard++ < 4096) {
      final oldest = _uiLru.first;
      _uiLru.remove(oldest);
      final removed = _uiCache.remove(oldest);
      if (removed == null) continue;
      final s = _uiSize.remove(oldest);
      if (s != null) _uiTotal -= s;
    }
    if (_uiTotal < 0) _uiTotal = 0;
  }

  int get uiPageCount => _uiCache.length;

  int get uiBytes => _uiTotal;

  void _touchUi(String url) {
    _uiLru.remove(url);
    _uiLru.add(url);
  }

  static Future<ui.Image?> decode(Uint8List bytes) async {
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      return frame.image;
    } catch (_) {
      return null;
    }
  }

  /// 解码闸门：同时最多 N 页在解码。
  ///
  /// 滑动时一屏会同时创建多页，各自都要整图解码；
  /// 不限并发会让 CPU 打满、单页耗时成倍上升（实测 400ms→5s）。
  static const int _maxDecodeConcurrent = 2;
  static int _decoding = 0;
  static final List<Completer<void>> _decodeQueue = [];

  static Future<void> _acquireDecode() async {
    if (_decoding < _maxDecodeConcurrent) {
      _decoding++;
      return;
    }
    final c = Completer<void>();
    _decodeQueue.add(c);
    await c.future;
  }

  static void _releaseDecode() {
    if (_decodeQueue.isNotEmpty) {
      final c = _decodeQueue.removeAt(0);
      if (!c.isCompleted) c.complete();
      return;
    }
    if (_decoding > 0) _decoding--;
  }

  static Future<ui.Image?> decodeScaled(
    Uint8List bytes, {
    int? targetWidth,
  }) async {
    await _acquireDecode();
    try {
      if (targetWidth == null || targetWidth <= 0) {
        return await decode(bytes);
      }
      try {
        final codec = await ui.instantiateImageCodec(
          bytes,
          targetWidth: targetWidth,
        );
        final frame = await codec.getNextFrame();
        return frame.image;
      } catch (_) {
        return await decode(bytes);
      }
    } finally {
      _releaseDecode();
    }
  }

  /// GPU 路径还原分块，再缩放到目标宽度。
  ///
  /// 关键：**必须按原尺寸拼块，最后才缩放**。
  /// 官方分块边界是相对原始像素计算的（h ~/ segments），
  /// 若先缩到 targetWidth 再按缩放后的高度切分，每条边界都会偏移，
  /// 表现为整页布满均匀的细横线。
  static Future<ui.Image?> unscrambleImage({
    required Uint8List bytes,
    required int segments,
    required int targetWidth,
    String? persistUrl,
  }) async {
    ui.Image? src;
    try {
      // 先按原始尺寸解码，保证 h 是官方算法看到的高度
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      src = frame.image;

      if (segments <= 1 || src.height < segments) return src;

      final w = src.width;
      final h = src.height;
      final u = h % segments;
      final baseH = h ~/ segments;

      // 拼块 + 缩放合并成一次渲染。
      //
      // 之前是「按原尺寸拼 → toImage → 再缩一次 → toImage」，
      // 两次全图渲染、两次纹理分配。这里直接把源矩形的分块边界
      // 乘上缩放比画进目标尺寸的画布，只渲染一次。
      final scale = (targetWidth > 0 && w > targetWidth)
          ? targetWidth / w
          : 1.0;
      final outW = (w * scale).round();
      final outH = (h * scale).round();

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.scale(scale);
      for (var f = 0; f < segments; f++) {
        var bh = baseH;
        var py = baseH * f;
        final y = h - baseH * (f + 1) - u;
        if (f == 0) {
          bh += u;
        } else {
          py += u;
        }
        if (bh <= 0) continue;
        final pyEnd = f == segments - 1 ? h : py + bh;
        final dh = pyEnd - py;
        if (dh <= 0) continue;
        final sh = dh > (h - y) ? (h - y) : dh;
        if (sh <= 0) continue;
        canvas.drawImageRect(
          src,
          Rect.fromLTWH(0, y.toDouble(), w.toDouble(), sh.toDouble()),
          Rect.fromLTWH(0, py.toDouble(), w.toDouble(), dh.toDouble()),
          Paint()..filterQuality = FilterQuality.none,
        );
      }
      final picture = recorder.endRecording();
      final out = await picture.toImage(outW, outH);
      picture.dispose();

      if (persistUrl != null && persistUrl.isNotEmpty) {
        try {
          final bd = await out.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          if (bd != null) {
            final jpg = await ImageWorker.instance.encodeRgba(
              rgba: bd.buffer.asUint8List(),
              width: out.width,
              height: out.height,
              quality: 88,
            );
            if (jpg != null) {
              await instance.persistBytes(
                persistUrl,
                jpg,
                overwrite: true,
                ready: true,
              );
            }
          }
        } catch (_) {}
      }
      return out;
    } catch (_) {
      return null;
    } finally {
      src?.dispose();
    }
  }

  /// 只解析图片头拿到宽高，不解码像素。
  ///
  /// `instantiateImageCodec` 会把整张图解码成纹理（很贵），
  /// 而布局占位只需要尺寸，所以走轻量的头解析。
  static Future<({int width, int height})?> probeSize(Uint8List bytes) async {
    try {
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width;
      final h = descriptor.height;
      descriptor.dispose();
      buffer.dispose();
      if (w <= 0 || h <= 0) return null;
      return (width: w, height: h);
    } catch (_) {
      return null;
    }
  }

  /// 窗口式预热：只解码 [from, to) 区间的页。
  ///
  /// 不做整章预解码 —— 700 页的作品会吃掉 GB 级内存。
  /// 只维护读者当前可见区间，滑走的部分由 LRU 自然淘汰。
  Future<void> predecodeRange(
    List<String> urls, {
    required int from,
    required int to,
    int? targetWidth,
    int budgetPages = 12,
    bool Function()? shouldCancel,
    int Function(String url)? segmentsOf,
  }) async {
    final lo = from < 0 ? 0 : from;
    final hi = to > urls.length ? urls.length : to;
    var n = 0;
    for (var i = lo; i < hi; i++) {
      if (n >= budgetPages) break;
      if (shouldCancel != null && shouldCancel()) return;
      final url = urls[i];
      if (url.isEmpty) continue;
      if (getUiSync(url) != null) continue;
      final cached = await readDiskTagged(url);
      if (cached == null || cached.bytes.isEmpty) continue;
      // 顺带把字节留在内存：预热已经花了读盘成本，
      // 不留下的话滑到该页时还要再读一遍（22~43ms）。
      // 预读暂不启用（实测反而更卡，疑似内存压力）
      // 未还原的页也要预热：跳过它们等于预热形同虚设，
      // 滑到那些页时仍要现算 55~160ms。
      ui.Image? img;
      if (cached.ready) {
        img = await decodeScaled(cached.bytes, targetWidth: targetWidth);
      } else if (segmentsOf != null) {
        final seg = segmentsOf(url);
        if (seg > 1) {
          img = await unscrambleImage(
            bytes: cached.bytes,
            segments: seg,
            targetWidth: targetWidth ?? 0,
          );
        } else {
          img = await decodeScaled(cached.bytes, targetWidth: targetWidth);
        }
      }
      if (img != null) {
        putUi(url, img);
        n++;
      }
      await Future<void>.delayed(Duration.zero);
    }
  }

  static Future<ui.Image?> resizeImage(ui.Image src, int targetWidth) async {
    if (targetWidth <= 0 || targetWidth >= src.width) return src;
    try {
      final ratio = targetWidth / src.width;
      final th = (src.height * ratio).round().clamp(1, 1 << 20);
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawImageRect(
        src,
        Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()),
        Rect.fromLTWH(0, 0, targetWidth.toDouble(), th.toDouble()),
        Paint()..filterQuality = FilterQuality.medium,
      );
      final pic = recorder.endRecording();
      final out = await pic.toImage(targetWidth, th);
      pic.dispose();
      return out;
    } catch (_) {
      return src;
    }
  }

  Future<int> prefetchChapter({
    required List<({String key, String? directUrl, String? resolveUrl})> items,
    required Future<Uint8List?> Function(String url) fetch,
    required Future<String?> Function(String pageUrl) resolve,
    String? scrambleId,
    String albumId = '',
    int concurrency = 5,
    void Function(int done, int total)? onProgress,
  }) async {
    if (items.isEmpty) return 0;
    var done = 0;
    var cursor = 0;

    Future<void> worker() async {
      while (true) {
        final i = cursor++;
        if (i >= items.length) return;
        final it = items[i];
        try {
          if (!isCached(it.key) || getUiSync(it.key) == null) {
            var url = it.directUrl;
            if (url == null && it.resolveUrl != null) {
              url = await resolve(it.resolveUrl!);
            }
            if (url != null && url.isNotEmpty) {
              final bytes = await load(url, fetcher: fetch);
              if (bytes != null && getUiSync(url) == null) {
                var data = bytes;
                final img = await decode(data);
                if (img != null) putUi(url, img);
                data = bytes;
              }
            }
          }
        } catch (_) {}
        done++;
        onProgress?.call(done, items.length);
      }
    }

    await Future.wait(List.generate(concurrency.clamp(1, 8), (_) => worker()));
    return done;
  }

  Future<void> evict(String url) async {
    try {
      final old = _bytesSize.remove(url);
      if (old != null) _bytesTotal -= old;
      _bytesCache.remove(url);
      _lru.remove(url);
      final ui = _uiCache.remove(url);
      ui?.dispose();
      final uiOld = _uiSize.remove(url);
      if (uiOld != null) _uiTotal -= uiOld;
      _uiLru.remove(url);
      _pinned.remove(url);
      await _ensureDir();
      final f = _fileFor(url);
      if (f != null && await f.exists()) await f.delete();
    } catch (_) {}
  }

  Future<void> clearDisk() async {
    try {
      final d = await _ensureDir();
      if (d.existsSync()) {
        for (final f in d.listSync()) {
          try {
            f.deleteSync(recursive: true);
          } catch (_) {}
        }
      }
      _bytesCache.clear();
      _bytesSize.clear();
      _lru.clear();
      _bytesTotal = 0;
      for (final i in _uiCache.values) {
        i.dispose();
      }
      _uiCache.clear();
      _uiSize.clear();
      _uiLru.clear();
      _uiTotal = 0;
    } catch (_) {}
  }

  Future<int> diskUsage() async {
    try {
      final d = await _ensureDir();
      var total = 0;
      for (final f in d.listSync()) {
        if (f is File) total += f.lengthSync();
      }
      return total;
    } catch (_) {
      return 0;
    }
  }
}

class CachedCover extends StatefulWidget {
  final String? url;
  final BoxFit fit;
  final BorderRadius? borderRadius;
  final int? memCacheWidth;

  const CachedCover({
    super.key,
    required this.url,
    this.fit = BoxFit.cover,
    this.borderRadius,
    this.memCacheWidth,
  });

  @override
  State<CachedCover> createState() => _CachedCoverState();
}

class _CachedCoverState extends State<CachedCover> {
  Uint8List? _bytes;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant CachedCover old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) {
      if (old.url != null && old.url!.isNotEmpty) {
        ImageCacheManager.instance.unpin(old.url!);
      }
      _bytes = null;
      _failed = false;
      _load();
    }
  }

  void _load() {
    final url = widget.url;
    if (url == null || url.isEmpty) return;
    ImageCacheManager.instance.pin(url);
    final sync = ImageCacheManager.instance.readSync(url);
    if (sync != null) {
      _bytes = sync;
      return;
    }
    ImageCacheManager.instance
        .load(url, fetcher: _fetch, persist: true)
        .then((b) {
      if (!mounted) return;
      if (b == null) {
        unawaited(AppLog.instance.log('IMG', 'cover fetch failed: $url'));
      }
      setState(() {
        _bytes = b;
        _failed = b == null;
      });
    });
  }

  static Future<Uint8List?> _fetch(String url) async {
    final b = await JmApi.instance.fetchBytes(url);
    if (b != null && b.isNotEmpty) return b;
    for (final alt in JmService.instance.imageUrlCandidates(url)) {
      final r = await JmApi.instance.fetchBytes(alt);
      if (r != null && r.isNotEmpty) {
        unawaited(
          ImageCacheManager.instance.persistBytes(url, r),
        );
        return r;
      }
    }
    unawaited(AppLog.instance.log('IMG', 'all mirrors failed: $url'));
    return null;
  }

  @override
  void dispose() {
    final url = widget.url;
    if (url != null && url.isNotEmpty) {
      ImageCacheManager.instance.unpin(url);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget child;
    if (_bytes != null) {
      child = Image.memory(
        _bytes!,
        fit: widget.fit,
        width: double.infinity,
        height: double.infinity,
        gaplessPlayback: true,
        cacheWidth: widget.memCacheWidth,
        filterQuality: FilterQuality.low,
      );
    } else {
      child = Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              scheme.surfaceContainerHighest,
              scheme.surfaceContainerHigh,
            ],
          ),
        ),
        alignment: Alignment.center,
        child: Icon(
          _failed ? Icons.broken_image_outlined : Icons.image_outlined,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.32),
          size: 22,
        ),
      );
    }
    if (widget.borderRadius != null) {
      child = ClipRRect(borderRadius: widget.borderRadius!, child: child);
    }
    return child;
  }
}
