import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../core/app_log.dart';
import '../core/app_state.dart';
import '../core/image_cache.dart';
import '../core/jm_protocol.dart';
import '../core/reading_stats.dart';
import '../core/jm_service.dart';
import '../core/image_scrambler.dart';
import '../core/image_worker.dart';
import '../core/source.dart';
import '../core/temp_store.dart';
import '../core/l10n.dart';

class ReaderPageView extends StatefulWidget {
  final PageRef ref;
  final String? scrambleId;
  final String scrambleAid;
  final String albumId;
  final ComicSource source;
  final String cacheKey;
  final BoxFit fit;

  final bool enableZoom;

  /// 外层正在高速滚动：此时不做解码，避免主线程排队卡顿。
  final bool deferDecode;

  /// 缩放状态变化时回调，供外层禁用列表滚动
  final ValueChanged<bool>? onZoomChanged;

  final double fallbackRatio;

  final String? tempDir;

  final String chapterId;

  final ValueChanged<double>? onLoaded;

  final int? decodeWidth;

  const ReaderPageView({
    super.key,
    required this.ref,
    required this.scrambleId,
    required this.scrambleAid,
    required this.albumId,
    required this.source,
    required this.cacheKey,
    this.chapterId = '',
    this.tempDir,
    this.fit = BoxFit.fitWidth,
    this.enableZoom = true,
    this.deferDecode = false,
    this.onZoomChanged,
    this.fallbackRatio = 0.72,
    this.decodeWidth,
    this.onLoaded,
  });

  @override
  State<ReaderPageView> createState() => _ReaderPageViewState();
}

class _ReaderPageViewState extends State<ReaderPageView> {
  ui.Image? _image;
  bool _failed = false;
  bool _started = false;

  bool get _zoomEnabled =>
      widget.enableZoom && !AppState.instance.disableZoom;

  @override
  void initState() {
    super.initState();
    _syncHit();
  }

  void _syncHit() {
    final key = widget.cacheKey;
    if (key.startsWith('http') && widget.ref.directUrl != null) {
      final cached = ImageCacheManager.instance.getUiSync(key);
      if (cached != null) {
        _image = cached;
        unawaited(
          ReadingStats.instance.recordCache(hit: true, savedBytes: 0),
        );
        return;
      }
    }
    unawaited(ReadingStats.instance.recordCache(hit: false));
    if (widget.deferDecode) {
      _started = false;
      return;
    }
    _start();
  }

  @override
  void didUpdateWidget(covariant ReaderPageView old) {
    super.didUpdateWidget(old);
    // 滚动停止后补上之前推迟的解码
    if (!old.deferDecode && widget.deferDecode) return;
    if (old.deferDecode && !widget.deferDecode && !_started) {
      _syncHit();
    }
  }


  Future<void> _start() async {
    if (_started) return;
    _started = true;
    final sw = Stopwatch()..start();

    final tempDir = widget.tempDir;
    if (tempDir != null && tempDir.isNotEmpty) {
      final entry = await TempStore.instance.getTagged(
        tempDir,
        widget.ref.index,
        sourceId: widget.source.id,
        chapterId: widget.chapterId,
      );
      if (entry != null && entry.bytes.isNotEmpty) {
        var tdata = entry.bytes;
        // 只有标记为「未还原」的旧缓存才需要还原；
        // 新写入的 TempStore 已经是成品图，再还原一次就是撕裂。
        if (!entry.ready) {
          final tsid = widget.scrambleId;
          final turi = widget.ref.directUrl ?? widget.ref.resolveUrl ?? '';
          if (tsid != null &&
              turi.isNotEmpty &&
              ImageScrambler.needScramble(widget.scrambleAid, tsid, turi)) {
            final pk = ImageScrambler.pageKeyFromUrl(turi, widget.ref.index);
            final seg = ImageScrambler.segments(widget.scrambleAid, pk);
            final jpg = await ImageWorker.instance.unscrambleToJpeg(
              bytes: entry.bytes,
              segments: seg,
              maxWidth: widget.decodeWidth,
              quality: 88,
            );
            if (jpg != null) tdata = jpg;
          }
        }
        final img = await ImageCacheManager.decodeScaled(
          tdata,
          targetWidth: widget.decodeWidth,
        );
        if (!mounted) {
          img?.dispose();
          return;
        }
        if (img != null) {
          // 必须入缓存统一管理：否则这张图无人持有引用，
          // 既不进 LRU 也不会被 dispose，读得越多泄漏越严重，
          // 最终表现为画面撕裂 / 错乱。
          ImageCacheManager.instance.putUi(widget.cacheKey, img);
        }
        setState(() {
          _image = img;
          _failed = img == null;
        });
        if (img == null) _started = false;
        return;
      }
    }

    var url = widget.ref.directUrl;
    if (url == null && widget.ref.resolveUrl != null) {
      url = await widget.source.resolvePageUrl(widget.ref.resolveUrl!);
    }
    if (url == null || url.isEmpty) {
      if (mounted) setState(() => _failed = true);
      _started = false;
      return;
    }

    final cached = ImageCacheManager.instance.getUiSync(url);
    if (cached != null) {
      if (mounted) setState(() => _image = cached);
      return;
    }

    final tRead = sw.elapsedMilliseconds;
    final local = ImageCacheManager.instance.takePrefetched(url) ??
        await ImageCacheManager.instance.readDiskTagged(url);
    final tRead2 = sw.elapsedMilliseconds;
    if (local != null && local.bytes.isNotEmpty) {
      var data = local.bytes;
      ui.Image? img;
      final tDecodeBegin = sw.elapsedMilliseconds;
      if (!local.ready) {
        final sid0 = widget.scrambleId;
        if (sid0 != null &&
            ImageScrambler.needScramble(widget.scrambleAid, sid0, url)) {
          // GPU 路径：解码时就缩到目标宽度，拼块走 Canvas，
          // 直接拿到 ui.Image，省掉 JPEG 编解码往返。
          final pk = ImageScrambler.pageKeyFromUrl(url, widget.ref.index);
          final seg = ImageScrambler.segments(widget.scrambleAid, pk);
          img = await ImageCacheManager.unscrambleImage(
            bytes: local.bytes,
            segments: seg,
            targetWidth: widget.decodeWidth ?? 0,
            // 不回写：toByteData 需要把整张纹理从 GPU 回读到 CPU，
            // 单页几百毫秒，放在显示路径就是"每页都要多卡一下"。
            // 回写交给后台迁移任务，见 _migrateLegacyCache。
          );
        }
      }
      img ??= await ImageCacheManager.decodeScaled(
        data,
        targetWidth: widget.decodeWidth,
      );
      if (img != null) {
        ImageCacheManager.instance.putUi(url, img);
        if (!mounted) return;
        AppLog.instance.log(
          'PAGE',
          'idx=${widget.ref.index} total=${sw.elapsedMilliseconds}ms'
          ' read=${tRead2 - tRead}ms'
          ' decode=${sw.elapsedMilliseconds - tDecodeBegin}ms'
          ' ready=${local.ready}'
          ' size=${img.width}x${img.height}',
        );
        setState(() {
          _image = img;
          _failed = false;
        });
        return;
      }
    }

    final bytes = await ImageCacheManager.instance.load(
      url,
      persist: true,
      fetcher: (u) async {
        final b = await JmApi.instance.fetchBytes(
          u,
          referer: widget.source.id == 'ehentai' ? widget.ref.resolveUrl : null,
        );
        if (b != null) return b;
        for (final alt in JmService.instance.imageUrlCandidates(u)) {
          final r = await JmApi.instance.fetchBytes(
            alt,
            referer:
                widget.source.id == 'ehentai' ? widget.ref.resolveUrl : null,
          );
          if (r != null) return r;
        }
        return null;
      },
    );
    if (bytes == null) {
      if (mounted) setState(() => _failed = true);
      _started = false;
      return;
    }

    var data = bytes;
    final sid = widget.scrambleId;
    if (sid != null &&
        ImageScrambler.needScramble(widget.scrambleAid, sid, url)) {
      final pk = ImageScrambler.pageKeyFromUrl(url, widget.ref.index);
      final seg = ImageScrambler.segments(widget.scrambleAid, pk);
      final jpg = await ImageWorker.instance.unscrambleToJpeg(
        bytes: bytes,
        segments: seg,
        maxWidth: widget.decodeWidth,
        quality: 92,
      );
      final img = await ImageCacheManager.decodeScaled(
        jpg ?? bytes,
        targetWidth: widget.decodeWidth,
      );
      if (img != null) ImageCacheManager.instance.putUi(url, img);
      if (!mounted) return;
      setState(() {
        _image = img;
        _failed = img == null;
      });
      if (img == null) _started = false;
      return;
    }

    final img = await ImageCacheManager.decodeScaled(
      data,
      targetWidth: widget.decodeWidth,
    );
    if (img != null) ImageCacheManager.instance.putUi(url, img);
    if (!mounted) return;
    setState(() {
      _image = img;
      _failed = img == null;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return GestureDetector(
        onTap: () {
          setState(() {
            _failed = false;
            _started = false;
          });
          _start();
        },
        child: Container(
          height: 200,
          alignment: Alignment.center,
          color: Colors.transparent,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.broken_image_outlined,
                color: Colors.white38,
                size: 28,
              ),
              const SizedBox(height: 6),
              Text(
                L.tp('pageNFailed', {'n': widget.ref.index}),
                style: const TextStyle(color: Colors.white38, fontSize: 11),
              ),
            ],
          ),
        ),
      );
    }
    final img = _image;
    if (img == null) {
      return AspectRatio(
        aspectRatio: widget.fallbackRatio <= 0 ? 0.72 : widget.fallbackRatio,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 1.5,
                  color: Colors.white24,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                L.tp('pageN', {'n': widget.ref.index}),
                style: const TextStyle(color: Colors.white24, fontSize: 11),
              ),
            ],
          ),
        ),
      );
    }
    // 用固定的 fallbackRatio 布局，避免图片加载后比例变化导致
    // 整个列表重新测量（35 页会累积成几十次布局跳动 = 明显卡顿）。
    final ratio = widget.fallbackRatio <= 0 ? 0.72 : widget.fallbackRatio;
    widget.onLoaded?.call(img.width / img.height);

    final pic = RawImage(
      image: img,
      fit: widget.fit,
      filterQuality: FilterQuality.low,
    );

    if (!_zoomEnabled) {
      return AspectRatio(aspectRatio: ratio, child: pic);
    }

    // 每页独立缩放（开源图片查看器的标准做法）。
    //
    // 之前试过"整条列表一起缩放"，但它包的是一层视口：
    // 纵向平移和 ListView 滚动必然互相干扰 —— 纵向要么拖不动，
    // 要么把整层画面推出屏幕看不到下一页，边界也无法正确约束。
    //
    // 每页各自 InteractiveViewer 则没有这些问题：
    //   * 未放大时手势透传给列表，滚动完全不受影响
    //   * 放大后在本页范围内自由平移，边界由框架钳制
    //   * 焦点锚定与回弹是框架实现，手感和系统相册一致
    return AspectRatio(
      aspectRatio: ratio,
      child: InteractiveViewer(
        transformationController: _zoomCtrl,
        minScale: 1,
        maxScale: 5,
        boundaryMargin: const EdgeInsets.all(24),
        onInteractionEnd: _reportZoom,
        child: pic,
      ),
    );
  }

  final _zoomCtrl = TransformationController();

  void _reportZoom(ScaleEndDetails _) {
    final sc = _zoomCtrl.value.getMaxScaleOnAxis();
    final nowZoomed = sc > 1.01;
    if (!nowZoomed) _zoomCtrl.value = Matrix4.identity();
    widget.onZoomChanged?.call(nowZoomed);
  }


}
