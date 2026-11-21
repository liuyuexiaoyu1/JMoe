import 'dart:async';
import 'dart:isolate';

import 'package:pointycastle/export.dart';
import 'dart:typed_data';

import 'package:image/image.dart' as im;

class ImageWorker {
  ImageWorker._();
  static final ImageWorker instance = ImageWorker._();

  /// 并行 worker 数。
  ///
  /// 单个 isolate 是串行队列：一次只还原一页，其余全部排队。
  /// 全部缓存完成时几十页都未还原，串行会导致
  /// 「划过去等十几秒，然后一口气出几页」。
  static const int _poolSize = 3;

  final List<_Worker> _pool = [];
  int _rr = 0;

  int _seq = 0;
  final Map<int, Completer<Uint8List?>> _pending = {};
  Timer? _idleTimer;

  bool get isRunning => _pool.any((w) => w.isolate != null);

  Future<_Worker> _pickWorker() async {
    // 优先取空闲的，其次轮转，避免总压在同一个 isolate 上
    for (final w in _pool) {
      if (w.isolate != null && w.busy == 0) return w;
    }
    while (_pool.length < _poolSize) {
      _pool.add(_Worker());
    }
    final w = _pool[_rr++ % _pool.length];
    await w.ensureStarted(_pending);
    return w;
  }

  void _scheduleIdleStop() {
    _idleTimer?.cancel();
    _idleTimer = Timer(const Duration(seconds: 20), () {
      if (_pending.isNotEmpty) {
        _scheduleIdleStop();
        return;
      }
      _stop();
    });
  }

  void _stop() {
    _idleTimer?.cancel();
    _idleTimer = null;
    for (final w in _pool) {
      w.stop();
    }
    _pool.clear();
  }

  Future<Uint8List?> unscrambleToJpeg({
    required Uint8List bytes,
    required int segments,
    int? maxWidth,
    int quality = 92,
  }) async {
    try {
      final w = await _pickWorker();
      final id = ++_seq;
      final c = Completer<Uint8List?>();
      _pending[id] = c;
      w.busy++;
      w.port!.send({
        'id': id,
        'bytes': bytes,
        'segments': segments,
        'maxWidth': maxWidth,
        'quality': quality,
      });
      _scheduleIdleStop();
      final r = await c.future;
      w.busy--;
      return r;
    } catch (_) {
      return null;
    }
  }

  /// 在后台 isolate 做 AES-CBC 加解密。
  ///
  /// 每页图片几百 KB，纯 Dart 逐块运算放在主 isolate 会直接掉帧；

  /// 把 RGBA 原始像素编码成 JPEG。只编码，不重新解码原图。
  Future<Uint8List?> encodeRgba({
    required Uint8List rgba,
    required int width,
    required int height,
    int quality = 88,
  }) async {
    try {
      final w = await _pickWorker();
      final id = ++_seq;
      final c = Completer<Uint8List?>();
      _pending[id] = c;
      w.busy++;
      w.port!.send({
        'id': id,
        'op': 'encodeRgba',
        'bytes': rgba,
        'w': width,
        'h': height,
        'quality': quality,
      });
      _scheduleIdleStop();
      final r = await c.future;
      w.busy--;
      return r;
    } catch (_) {
      return null;
    }
  }

  static void _workerMain(SendPort reply) {
    final rp = ReceivePort();
    reply.send(rp.sendPort);
    rp.listen((dynamic msg) {
      if (msg is! Map) return;
      final id = msg['id'] as int;
      try {
        if (msg['op'] == 'encodeRgba') {
          final out = _encodeRgba(
            msg['bytes'] as Uint8List,
            msg['w'] as int,
            msg['h'] as int,
            msg['quality'] as int? ?? 88,
          );
          reply.send({'id': id, 'data': out});
          return;
        }
        if (msg['op'] == 'crypt') {
          final out = _crypt(
            msg['bytes'] as Uint8List,
            msg['key'] as List<int>,
            msg['iv'] as List<int>,
            msg['encrypt'] as bool,
            msg['ready'] as bool,
          );
          reply.send({'id': id, 'data': out});
          return;
        }
        final out = _process(
          msg['bytes'] as Uint8List,
          msg['segments'] as int,
          msg['maxWidth'] as int?,
          msg['quality'] as int? ?? 92,
        );
        reply.send({'id': id, 'data': out});
      } catch (_) {
        reply.send({'id': id, 'data': null});
      }
    });
  }

  static const _magic = [0x4A, 0x4D, 0x43, 0x01];
  static const _magicReady = [0x4A, 0x4D, 0x43, 0x02];

  static Uint8List? _crypt(
    Uint8List input,
    List<int> key,
    List<int> iv,
    bool encrypt,
    bool ready,
  ) {
    final cipher = CBCBlockCipher(AESEngine())
      ..init(
        encrypt,
        ParametersWithIV(
          KeyParameter(Uint8List.fromList(key)),
          Uint8List.fromList(iv),
        ),
      );

    if (encrypt) {
      final padLen = 16 - (input.length % 16);
      final padded = Uint8List(input.length + padLen)
        ..setRange(0, input.length, input)
        ..fillRange(input.length, input.length + padLen, padLen);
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

    if (input.length < 4 + 16 + 16) return null;
    final body = Uint8List.sublistView(input, 20);
    final out = Uint8List(body.length);
    for (var off = 0; off < body.length; off += 16) {
      cipher.processBlock(body, off, out, off);
    }
    final pad = out[out.length - 1];
    if (pad <= 0 || pad > 16) return null;
    return Uint8List.sublistView(out, 0, out.length - pad);
  }

  /// RGBA 原始像素编码成 JPEG（只编码，不解码）。
  static Uint8List? _encodeRgba(
    Uint8List rgba,
    int width,
    int height,
    int quality,
  ) {
    if (width <= 0 || height <= 0) return null;
    if (rgba.length < width * height * 4) return null;
    final img = im.Image.fromBytes(
      width: width,
      height: height,
      bytes: rgba.buffer,
      numChannels: 4,
    );
    return Uint8List.fromList(im.encodeJpg(img, quality: quality));
  }

  static Uint8List? _process(
    Uint8List bytes,
    int segments,
    int? maxWidth,
    int quality,
  ) {
    var img = im.decodeImage(bytes);
    if (img == null) return null;

    final srcW = img.width;
    final srcH = img.height;

    if (segments > 1 && srcH >= segments) {
      // 严格对齐官方实现（main.d1acd2e5.js 模块 3751 的 x 函数）：
      //
      //   u = srcH % n
      //   h = floor(srcH / n)
      //   p = h * f              // 目标槽位顶部
      //   g = srcH - h*(f+1) - u // 源顶部
      //   f==0 ? h += u : p += u
      //
      // 关键在非最后一条要**多画 1 像素**（官方 y 的 +1），
      // 这是为了盖住 drawImage 舍入产生的亚像素缝隙。
      // 少这一像素，条与条之间就会出现肉眼可见的横向细线，
      // 放大到高 DPI 屏幕上就被拉成明显错位。
      final u = srcH % segments;
      final h = srcH ~/ segments;
      final dst = im.Image(width: srcW, height: srcH, numChannels: 3);
      for (var f = 0; f < segments; f++) {
        var bh = h;
        var p = h * f;
        final g = srcH - h * (f + 1) - u;
        if (f == 0) {
          bh += u;
        } else {
          p += u;
        }
        if (bh <= 0) continue;
        // 非最后一条多取 1 行，覆盖接缝
        final extra = f == segments - 1 ? 0 : 1;
        final take = (bh + extra).clamp(1, srcH - g);
        final strip = im.copyCrop(img, x: 0, y: g, width: srcW, height: take);
        // BlendMode.direct：直接覆盖像素。
        // 默认的 alpha 混合每像素要做一次乘加，整章几十页累积下来
        // 就是秒级开销 —— 这里只是搬运像素，不需要混合。
        im.compositeImage(
          dst,
          strip,
          dstX: 0,
          dstY: p,
          blend: im.BlendMode.direct,
        );
      }
      img = dst;
    }

    // 缩放放在拼好之后（分块坐标按原尺寸算，必须如此）。
    if (maxWidth != null && maxWidth > 0 && img.width > maxWidth) {
      img = im.copyResize(img, width: maxWidth, interpolation: im.Interpolation.average);
    }

    return Uint8List.fromList(im.encodeJpg(img, quality: quality));
  }
}

class _Worker {
  Isolate? isolate;
  SendPort? port;
  ReceivePort? _from;
  int busy = 0;

  Future<void> ensureStarted(
    Map<int, Completer<Uint8List?>> pending,
  ) async {
    if (port != null) return;
    final ready = Completer<SendPort>();
    final rp = ReceivePort();
    _from = rp;
    rp.listen((dynamic msg) {
      if (msg is SendPort) {
        port = msg;
        if (!ready.isCompleted) ready.complete(msg);
        return;
      }
      if (msg is Map) {
        final id = msg['id'] as int?;
        if (id == null) return;
        final c = pending.remove(id);
        if (c == null) return;
        final data = msg['data'];
        c.complete(data is Uint8List ? data : null);
      }
    });
    isolate = await Isolate.spawn(ImageWorker._workerMain, rp.sendPort);
    await ready.future;
  }

  void stop() {
    _from?.close();
    _from = null;
    isolate?.kill(priority: Isolate.immediate);
    isolate = null;
    port = null;
    busy = 0;
  }
}
