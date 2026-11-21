import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'chapter_cache.dart';
import 'image_cache.dart';
import 'memory_budget.dart';

enum ScrollDir { forward, backward, idle }

class PrefetchController {
  PrefetchController._();

  static final PrefetchController instance = PrefetchController._();

  final _queue = Queue<_Job>();
  final _pending = <String>{};
  bool _draining = false;
  ScrollDir _dir = ScrollDir.idle;

  int _forwardSpan = 4;
  int _backwardSpan = 2;

  int get forwardSpan => _forwardSpan;
  int get backwardSpan => _backwardSpan;
  int get queued => _queue.length;

  void noteScroll(double delta) {
    if (delta > 0.5) {
      _dir = ScrollDir.forward;
      _forwardSpan = 6;
      _backwardSpan = 2;
    } else if (delta < -0.5) {
      _dir = ScrollDir.backward;
      _forwardSpan = 2;
      _backwardSpan = 6;
    }
  }

  /// 当前滚动方向：-1 向上（看前一页），+1 向下（看后一页），0 静止。
  int get scrollDir {
    if (_dir == ScrollDir.forward) return 1;
    if (_dir == ScrollDir.backward) return -1;
    return 0;
  }

  void settle() {
    if (_dir == ScrollDir.idle) return;
    _dir = ScrollDir.idle;
    _forwardSpan = 4;
    _backwardSpan = 3;
  }

  List<int> windowFor(int current, int total) {
    final out = <int>[current];
    for (var d = 1; d <= _forwardSpan; d++) {
      final i = current + d;
      if (i < total) out.add(i);
    }
    for (var d = 1; d <= _backwardSpan; d++) {
      final i = current - d;
      if (i >= 0) out.add(i);
    }
    return out;
  }

  /// 解码并发上限：磁盘读取串行（避免 IO 争抢），
  /// 解码交给多个 worker 并行（充分利用多核）。
  // 解码只能在主 isolate 跑（instantiateImageCodec 的硬限制），
  // 并发越高不是越快，而是越多任务抢占同一帧的空隙。
  // 设 1，让解码严格串行，把帧预算留给滚动本身。
  static const int decodeConcurrency = 1;

  int _decoding = 0;

  void submit(String key, Future<Object?> Function() task) {
    if (_pending.contains(key)) return;
    _pending.add(key);
    _queue.add(_Job(key, task));
    unawaited(_drain());
  }

  /// 串行读取：一次只从磁盘读一页，读完立即交给解码池。
  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_queue.isNotEmpty) {
        final job = _queue.removeFirst();
        // 解码槽位满则等待
        while (_decoding >= decodeConcurrency) {
          await Future<void>.delayed(const Duration(milliseconds: 16));
        }
        _decoding++;
        unawaited(
          job
              .run()
              .catchError((_) => null)
              .whenComplete(() {
            _decoding--;
            _pending.remove(job.key);
          }),
        );
        // 读下一张前让出一帧，保持主线程响应
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      _draining = false;
    }
  }

  void clear() {
    _queue.clear();
    _pending.clear();
  }

  int get pageLimit => MemoryBudget.maxPages;

  void trimUiCache() {
    final cache = ImageCacheManager.instance;
    cache.trimToPages(pageLimit);
  }

  @visibleForTesting
  void resetForTest() {
    clear();
    _dir = ScrollDir.idle;
    _forwardSpan = 4;
    _backwardSpan = 3;
  }
}

class _Job {
  _Job(this.key, this.run);
  final String key;
  final Future<Object?> Function() run;
}

PrefetchController get prefetch => PrefetchController.instance;

ChapterCacheManager get chapterCache => ChapterCacheManager.instance;
