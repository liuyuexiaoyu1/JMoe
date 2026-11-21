import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 页面宽高比的持久化缓存。
///
/// 每页真实比例要靠解析文件头得到，成本约 3~10ms/页；
/// 一章 80 页就是几百毫秒，而且每次进章节都要重来。
/// 这里按「章节 id」存一份，之后直接命中，跳过整个探测流程。
class RatioStore {
  RatioStore._();
  static final RatioStore instance = RatioStore._();

  static const _prefix = 'ratios_';

  SharedPreferences? _prefs;
  final _mem = <String, Map<int, double>>{};

  Future<void> init() async {
    _prefs ??= await SharedPreferences.getInstance();
  }

  Map<int, double> get(String chapterId) {
    final hit = _mem[chapterId];
    if (hit != null) return hit;
    final raw = _prefs?.getString('$_prefix$chapterId');
    if (raw == null || raw.isEmpty) return {};
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return {};
      final out = <int, double>{};
      m.forEach((k, v) {
        final i = int.tryParse('$k');
        final d = double.tryParse('$v');
        if (i != null && d != null && d > 0) out[i] = d;
      });
      _mem[chapterId] = out;
      return out;
    } catch (_) {
      return {};
    }
  }

  Future<void> save(String chapterId, Map<int, double> ratios) async {
    if (ratios.isEmpty) return;
    _mem[chapterId] = Map<int, double>.from(ratios);
    final json = jsonEncode(
      ratios.map((k, v) => MapEntry('$k', v)),
    );
    await _prefs?.setString('$_prefix$chapterId', json);
  }

  Future<void> clearAll() async {
    _mem.clear();
    final p = _prefs;
    if (p == null) return;
    for (final k in p.getKeys().where((e) => e.startsWith(_prefix)).toList()) {
      await p.remove(k);
    }
  }
}
