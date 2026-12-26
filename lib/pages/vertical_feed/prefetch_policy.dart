import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';

enum _PrefetchTier {
  wifi,
  mobile,
  none,
}

/// 竖屏预加载策略。
///
/// connectivity_plus 无法区分 4G/5G，因此把蜂窝网络统一按 4G 量级处理；
/// 无网络时不再预加载下一条。预加载前向缓冲目标 10s / 8-16MB，
/// 起播等待仍保持 0.5s 的低阈值；当前页激活后使用独立的 4s 稳态缓冲；
/// 离开竖屏页面时调用 [dispose]。
class VerticalFeedPrefetchPolicy {
  VerticalFeedPrefetchPolicy({this.onChanged}) {
    _init();
  }

  static const preloadCacheSecs = 10.0;
  static const startupHysteresisSecs = 0.5;
  static const playbackCacheSecs = 4.0;
  static const playbackHysteresisSecs = 0.5;

  final void Function(VerticalFeedPrefetchPolicy policy)? onChanged;

  final Connectivity _connectivity = Connectivity();
  StreamSubscription<List<ConnectivityResult>>? _subscription;
  _PrefetchTier _tier = _PrefetchTier.mobile;
  bool _disposed = false;

  bool get allowPreload => _tier != _PrefetchTier.none;

  int get preloadBytes => switch (_tier) {
        _PrefetchTier.wifi => 16777216, // 16 MB
        _PrefetchTier.mobile => 8388608, // 8 MB
        _PrefetchTier.none => 4194304, // 4 MB
      };

  int get playbackBytes => switch (_tier) {
        _PrefetchTier.wifi => 8388608, // 8 MB
        _PrefetchTier.mobile => 4194304, // 4 MB
        _PrefetchTier.none => 2097152, // 2 MB
      };

  int get playbackBackBytes => switch (_tier) {
        _PrefetchTier.wifi => 2097152, // 2 MB
        _PrefetchTier.mobile => 1048576, // 1 MB
        _PrefetchTier.none => 524288, // 512 KB
      };

  String get debugLabel => 'network=${_tier.name} '
      'preload_bytes=$preloadBytes playback_bytes=$playbackBytes';

  Future<void> _init() async {
    try {
      final results = await _connectivity.checkConnectivity();
      if (_disposed) return;
      _update(results);
      final subscription =
          _connectivity.onConnectivityChanged.listen(_update);
      if (_disposed) {
        await subscription.cancel();
      } else {
        _subscription = subscription;
      }
    } catch (_) {}
  }

  void _update(List<ConnectivityResult> results) {
    if (_disposed) return;
    final next = results.contains(ConnectivityResult.wifi) ||
            results.contains(ConnectivityResult.ethernet)
        ? _PrefetchTier.wifi
        : results.contains(ConnectivityResult.mobile)
            ? _PrefetchTier.mobile
            : _PrefetchTier.none;
    if (next == _tier) return;
    _tier = next;
    onChanged?.call(this);
  }

  void dispose() {
    _disposed = true;
    _subscription?.cancel();
    _subscription = null;
  }
}
