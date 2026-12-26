import 'dart:async';
import 'dart:io' show Platform;

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/pages/vertical_feed/feed_perf.dart';
import 'package:PiliPlus/pages/vertical_feed/prefetch_policy.dart';
import 'package:PiliPlus/services/service_locator.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

enum FeedSlotState {
  idle,
  opening,
  ready,
  active,
  failed,
}

class FeedPlayerSlot {
  FeedPlayerSlot({
    required this.player,
    required this.videoController,
  });

  final Player player;
  final VideoController videoController;

  String? bvid;
  String? videoUrl;
  String? audioUrl;
  int? width;
  int? height;
  int? durationMs;
  String? error;

  FeedSlotState state = FeedSlotState.idle;

  /// 每次换绑/重置 +1，异步 open/seek 完成后校验，作废过期操作
  int opId = 0;

  bool get isReady =>
      state == FeedSlotState.ready || state == FeedSlotState.active;

  void clearBinding() {
    bvid = null;
    videoUrl = null;
    audioUrl = null;
    width = null;
    height = null;
    durationMs = null;
    error = null;
    state = FeedSlotState.idle;
    opId++;
  }
}

/// B 站式竖屏：最多 3 路 media_kit Player；每页常驻绑定自己的 VideoController。
/// 只有 active 槽出声，其余槽静音暂停；滑动只是切换出声焦点。
class VerticalFeedPlayerPool {
  VerticalFeedPlayerPool({
    this.maxSlots = 3,
    this.perf,
    this.prefetchPolicy,
  }) {
    // media_kit 1.1.11 (73771ec) 没有 Player.swapSource()。
    // 当前策略：复用同一个 Player/VideoController，只调用 open(play: false)。
    perf?.noteSourceStrategy(
      strategy: _sourceStrategy,
      swapSourceSupported: false,
    );
  }

  static const _sourceStrategy = 'reuse_open';
  static const _defaultPreloadBytes = 1572864;
  final int maxSlots;
  bool _lowMemoryMode = false;
  int get effectiveMaxSlots => _lowMemoryMode ? 1 : maxSlots;
  bool get isLowMemoryMode => _lowMemoryMode;
  final VerticalFeedPerf? perf;
  final VerticalFeedPrefetchPolicy? prefetchPolicy;
  final List<FeedPlayerSlot> _slots = [];
  final Map<String, Future<void>> _prepareFutures = {};
  final Set<String> _protectedBvids = {};
  final Set<String> _cancelPreparingBvids = {};
  int _activationEpoch = 0;

  final activeBvid = RxnString();
  final generation = 0.obs;
  final Map<String, RxInt> _revisions = {};

  /// 某个 bvid 绑定的 VideoController 发生变化时通知对应页面重建，
  /// 避免任意槽位变动都让所有已构建页面一起刷新 Video 层。
  RxInt revisionFor(String? bvid) =>
      _revisions.putIfAbsent(bvid ?? '', () => 0.obs);

  void _touchBvid(String? bvid) {
    if (bvid == null || bvid.isEmpty) return;
    revisionFor(bvid).value++;
  }

  /// 当前页和即将切换到的下一页不允许被后台预开任务淘汰。
  void setProtectedBvids(Iterable<String> bvids) {
    _protectedBvids
      ..clear()
      ..addAll(bvids.where((e) => e.isNotEmpty));
  }

  /// 快速连续切页时让旧 activate 失效，避免旧视频晚到后覆盖当前页。
  void cancelPendingActivation() {
    _activationEpoch++;
  }

  /// 取消不再需要的预打开任务。调用后立即 stop 对应 Player，
  /// 打开 future 会在 opId/取消标记保护下自行丢弃结果，不会抢走当前页槽位。
  void cancelPendingPrepares({Set<String> keep = const {}}) {
    if (_disposed) return;
    for (final s in _slots) {
      final bvid = s.bvid;
      if (bvid == null || s.state != FeedSlotState.opening) continue;
      if (keep.contains(bvid) ||
          _protectedBvids.contains(bvid) ||
          bvid == activeBvid.value) {
        continue;
      }
      if (!_cancelPreparingBvids.add(bvid)) continue;
      perf?.notePrepareCancel(bvid);
      unawaited(() async {
        try {
          await s.player.stop();
        } catch (_) {}
      }());
    }
  }

  /// 收到系统内存压力后降到单路：取消预打开并重置非 active 槽，
  /// 释放其媒体/解码器缓冲，保留可复用的 Player/VideoController。
  Future<void> enterLowMemoryMode() async {
    if (_disposed || _lowMemoryMode) return;
    _lowMemoryMode = true;
    _protectedBvids.clear();
    cancelPendingPrepares();
    final active = activeBvid.value;
    final keep = <String>{
      if (active != null && active.isNotEmpty) active,
    };
    await evictExcept(keep);
  }

  /// 仅用于错误页的显式“重试”：失败槽可能已经卡在异常状态，换一套
  /// Player/VideoController。正常滑动换页仍走复用路径，不调用本方法。
  Future<bool> recreateFailedSlot(String bvid) async {
    if (_disposed || bvid.isEmpty) return false;
    final slot = slotFor(bvid);
    if (slot == null || slot.state != FeedSlotState.failed) return false;

    final wasActive = activeBvid.value == bvid;
    if (wasActive) {
      await _unbindActiveStreams();
      activeBvid.value = null;
      activeWidth = null;
      activeHeight = null;
      isBuffering.value = false;
      isPlaying.value = false;
      _activePosition = Duration.zero;
      positionSec.value = 0;
      durationSec.value = 0;
      if (!_positionCtrl.isClosed) _positionCtrl.add(Duration.zero);
      if (!_playingCtrl.isClosed) _playingCtrl.add(false);
      audioSessionHandler?.setActive(false);
    }
    if (_firstFrameBvid == bvid) {
      _firstFramePending = false;
      _firstFrameBvid = null;
      _firstFrameEpoch = null;
    }

    _slots.remove(slot);
    slot.clearBinding();
    _touchBvid(bvid);
    perf?.noteSlotRecreate(bvid);

    // 等待旧 Video 控件在下一帧卸载，再释放 Player/纹理。
    SchedulerBinding.instance.scheduleFrame();
    await SchedulerBinding.instance.endOfFrame.timeout(
      const Duration(milliseconds: 250),
      onTimeout: () {},
    );

    final sw = Stopwatch()..start();
    try {
      await slot.player.dispose();
    } catch (_) {}
    perf?.notePlayerDispose(sw.elapsedMilliseconds);

    if (_disposed) return false;
    try {
      final fresh = await _createSlot();
      if (_disposed) {
        await fresh.player.dispose();
        return false;
      }
      _slots.add(fresh);
      return true;
    } catch (_) {
      return false;
    }
  }

  bool _isActivationValid(int epoch, bool Function()? isValid) {
    return !_disposed &&
        epoch == _activationEpoch &&
        (isValid?.call() ?? true);
  }

  final isBuffering = false.obs;
  final positionSec = 0.obs;
  final durationSec = 0.obs;
  final isPlaying = false.obs;

  int? activeWidth;
  int? activeHeight;

  StreamSubscription<bool>? _bufSub;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playSub;
  StreamSubscription<bool>? _completedSub;

  final _positionCtrl = StreamController<Duration>.broadcast();
  final _playingCtrl = StreamController<bool>.broadcast();
  Duration _activePosition = Duration.zero;

  /// 当前 active 播放器的位置/播放状态流（给弹幕等单例组件用）
  Stream<Duration> get positionStream => _positionCtrl.stream;
  Stream<bool> get playingStream => _playingCtrl.stream;
  Duration get activePosition => _activePosition;

  void Function()? onCompleted;
  void Function(String bvid, int positionMs)? onFirstFrame;

  bool _firstFramePending = false;
  String? _firstFrameBvid;
  int? _firstFrameEpoch;
  int _firstFrameBasePositionMs = 0;

  bool _disposed = false;

  FeedPlayerSlot? get activeSlot {
    final id = activeBvid.value;
    if (id == null) return null;
    return slotFor(id);
  }

  FeedPlayerSlot? slotFor(String? bvid) {
    if (bvid == null || bvid.isEmpty) return null;
    for (final s in _slots) {
      if (s.bvid == bvid) return s;
    }
    return null;
  }

  VideoController? controllerFor(String? bvid) {
    final s = slotFor(bvid);
    if (s == null || !s.isReady) return null;
    return s.videoController;
  }

  (int?, int?) dimsFor(String? bvid) {
    final s = slotFor(bvid);
    return (s?.width, s?.height);
  }

  VideoController? get activeVideoController => activeSlot?.videoController;

  Player? get activePlayer => activeSlot?.player;

  /// 当前正在出声的播放器实际速度，长按倍速结束时按它恢复。
  double get activeRate {
    try {
      return activePlayer?.state.rate ?? 1.0;
    } catch (_) {
      return 1.0;
    }
  }

  String get perfSummary {
    var active = 0;
    var ready = 0;
    var opening = 0;
    var failed = 0;
    var idle = 0;
    for (final s in _slots) {
      switch (s.state) {
        case FeedSlotState.active:
          active++;
          break;
        case FeedSlotState.ready:
          ready++;
          break;
        case FeedSlotState.opening:
          opening++;
          break;
        case FeedSlotState.failed:
          failed++;
          break;
        case FeedSlotState.idle:
          idle++;
          break;
      }
    }
    return 'players=${_slots.length}/$maxSlots '
        'effective=$effectiveMaxSlots low_memory=$_lowMemoryMode active=$active '
        'ready=$ready opening=$opening failed=$failed idle=$idle '
        'preparing=${_prepareFutures.length} '
        'cancelling=${_cancelPreparingBvids.length} '
        'epoch=$_activationEpoch';
  }

  Future<FeedPlayerSlot> _createSlot() async {
    final sw = Stopwatch()..start();
    final opt = <String, String>{
      'video-sync': Pref.videoSync,
      if (Platform.isAndroid) 'ao': Pref.audioOutput,
      'volume': (PlatformUtils.isMobile ? Pref.playerVolume : 100).toString(),
    };
    final autosync = Pref.autosync;
    if (autosync != '0') {
      opt['autosync'] = autosync;
    }

    final hwdec = Pref.enableHA ? Pref.hardwareDecoding : null;
    final player = await Player.create(
      configuration: PlayerConfiguration(
        logLevel: kDebugMode ? .warn : .error,
        options: opt,
      ),
    );

    final vc = await VideoController.create(
      player,
      configuration: VideoControllerConfiguration(
        enableHardwareAcceleration: hwdec != null,
        androidAttachSurfaceAfterVideoParameters: false,
        hwdec: hwdec,
      ),
    );

    if (Platform.isAndroid) {
      // 避免 mpv 在换源时用 idle window 重新调整 Android surface，导致切页抖动。
      player.setProperty('force-window', 'no');
    }

    player.setMediaHeader(
      userAgent: BrowserUa.pc,
      referer: HttpString.baseUrl,
    );

    perf?.notePlayerCreate(
      elapsedMs: sw.elapsedMilliseconds,
      players: _slots.length + 1,
    );
    return FeedPlayerSlot(player: player, videoController: vc);
  }

  /// 取一个可复用的槽；池满且都在忙、只剩当前播放槽时返回 null，
  /// 由调用方放弃本次预开，避免把正在看的视频挤掉。
  Future<FeedPlayerSlot?> _acquireSlot({
    String? preferEvictExcept,
    Set<String>? keep,
    bool evictActive = false,
  }) async {
    for (final s in _slots) {
      if (s.state == FeedSlotState.idle && s.bvid == null) return s;
    }
    if (_slots.length < effectiveMaxSlots) {
      final s = await _createSlot();
      _slots.add(s);
      return s;
    }
    final active = activeBvid.value;
    bool evictable(FeedPlayerSlot s) {
      if (s.state == FeedSlotState.opening) return false;
      final id = s.bvid;
      if (id != null && _prepareFutures.containsKey(id)) return false;
      if (!evictActive) {
        if (s.state == FeedSlotState.active) return false;
        if (s.bvid == active) return false;
        if (id != null && _protectedBvids.contains(id)) return false;
      }
      if (!evictActive && id != null && keep != null && keep.contains(id)) {
        return false;
      }
      return true;
    }

    // 优先回收与本次 bvid 无关的空闲槽
    for (final s in _slots) {
      if (evictable(s) && s.bvid != preferEvictExcept) {
        await _resetSlot(s);
        return s;
      }
    }
    // 其次允许复用本次 bvid 自己的槽（URL 过期重新 open）
    for (final s in _slots) {
      if (evictable(s)) {
        await _resetSlot(s);
        return s;
      }
    }
    // 都忙或都属于 keep：不抢，交给下次
    return null;
  }

  String _buildMediaUrl(String videoUrl, String? audioUrl) {
    if (audioUrl == null || audioUrl.isEmpty) return videoUrl;
    return 'edl://'
        '!no_chapters;'
        '%${videoUrl.length}%$videoUrl;'
        '!new_stream;!no_chapters;'
        '%${audioUrl.length}%$audioUrl';
  }

  /// media_kit 1.1.11 没有 Player.swapSource()。
  /// 正常切页复用同一个 Player/VideoController，通过 open(play:false) 换源。
  Future<void> _openOnReusedSlot(FeedPlayerSlot slot, Media media) {
    return slot.player
        .open(media, play: false)
        .timeout(const Duration(seconds: 20));
  }

  Map<String, String> _bufferExtras() {
    final bytes = prefetchPolicy?.preloadBytes ?? _defaultPreloadBytes;
    return {
      'cache': 'yes',
      'cache-secs':
          VerticalFeedPrefetchPolicy.preloadCacheSecs.toStringAsFixed(3),
      'demuxer-hysteresis-secs': VerticalFeedPrefetchPolicy
          .startupHysteresisSecs
          .toStringAsFixed(3),
      'demuxer-max-bytes': bytes.toString(),
      'demuxer-max-back-bytes': '0',
    };
  }

  Map<String, String> _steadyBufferExtras() {
    final policy = prefetchPolicy;
    return {
      'cache-secs':
          VerticalFeedPrefetchPolicy.playbackCacheSecs.toStringAsFixed(3),
      'demuxer-hysteresis-secs': VerticalFeedPrefetchPolicy
          .playbackHysteresisSecs
          .toStringAsFixed(3),
      'demuxer-max-bytes': (policy?.playbackBytes ?? 6291456).toString(),
      'demuxer-max-back-bytes':
          (policy?.playbackBackBytes ?? 1048576).toString(),
    };
  }

  void _applySteadyBuffer(Player player, String bvid) {
    final extras = _steadyBufferExtras();
    var applied = 0;
    for (final entry in extras.entries) {
      try {
        player.setProperty(entry.key, entry.value);
        applied++;
      } catch (_) {}
    }
    perf?.noteActiveBuffer(
      bvid: bvid,
      buffer: '${_describeBuffer(extras)} '
          '${prefetchPolicy?.debugLabel ?? ''} '
          'applied=$applied/${extras.length}',
    );
  }

  String _describeBuffer(Map<String, String> extras) =>
      'cache_secs=${extras['cache-secs']} '
      'hysteresis=${extras['demuxer-hysteresis-secs']} '
      'max_bytes=${extras['demuxer-max-bytes']} '
      'back_bytes=${extras['demuxer-max-back-bytes']}';

  Future<void> _resetSlot(FeedPlayerSlot slot) async {
    final oldBvid = slot.bvid;
    final sw = Stopwatch()..start();
    // 先清空槽位绑定，避免重置期间又有同 bvid 的 prepare 命中这个槽。
    slot.clearBinding();
    slot.state = FeedSlotState.opening;
    _touchBvid(oldBvid);
    try {
      try {
        await slot.player.setVolume(0);
      } catch (_) {}
      try {
        await slot.player.pause();
      } catch (_) {}
      try {
        await slot.player.stop();
      } catch (_) {}
    } finally {
      if (slot.state == FeedSlotState.opening) {
        slot.state = FeedSlotState.idle;
      }
    }
    perf?.noteSlotReset(
      bvid: oldBvid,
      elapsedMs: sw.elapsedMilliseconds,
      state: perfSummary,
    );
  }

  Future<void> prepare({
    required String bvid,
    required String videoUrl,
    String? audioUrl,
    int? width,
    int? height,
    int? durationMs,
    Set<String>? keep,
    Duration? startAt,
    bool evictActive = false,
  }) {
    if (_disposed || bvid.isEmpty || videoUrl.isEmpty) {
      return Future.value();
    }
    final existing = _prepareFutures[bvid];
    if (existing != null) {
      if (!_cancelPreparingBvids.contains(bvid)) {
        perf?.notePrepareCoalesced(bvid);
        return existing;
      }
      // 这次预打开正在取消：等它收尾后再按新请求重新打开，
      // 避免把已取消的旧任务误当成最终页面可用的槽。
      return existing.then((_) => prepare(
            bvid: bvid,
            videoUrl: videoUrl,
            audioUrl: audioUrl,
            width: width,
            height: height,
            durationMs: durationMs,
            keep: keep,
            startAt: startAt,
            evictActive: evictActive,
          ));
    }
    late final Future<void> future;
    future = _prepareImpl(
      bvid: bvid,
      videoUrl: videoUrl,
      audioUrl: audioUrl,
      width: width,
      height: height,
      durationMs: durationMs,
      keep: keep,
      startAt: startAt,
      evictActive: evictActive,
    ).whenComplete(() {
      _cancelPreparingBvids.remove(bvid);
      if (identical(_prepareFutures[bvid], future)) {
        _prepareFutures.remove(bvid);
      }
    });
    _prepareFutures[bvid] = future;
    return future;
  }

  Future<void> _prepareImpl({
    required String bvid,
    required String videoUrl,
    String? audioUrl,
    int? width,
    int? height,
    int? durationMs,
    Set<String>? keep,
    Duration? startAt,
    bool evictActive = false,
  }) async {
    if (_disposed || bvid.isEmpty || videoUrl.isEmpty) return;

    FeedPlayerSlot? slot;
    for (final s in _slots) {
      if (s.bvid != bvid) continue;
      if (s.state == FeedSlotState.opening) return;
      if (s.isReady && s.videoUrl == videoUrl) {
        var changed = false;
        if (width != null && s.width != width) {
          s.width = width;
          changed = true;
        }
        if (height != null && s.height != height) {
          s.height = height;
          changed = true;
        }
        if (durationMs != null && durationMs > 0 && s.durationMs == null) {
          s.durationMs = durationMs;
        }
        if (changed) _touchBvid(bvid);
        return;
      }
      slot = s;
      break;
    }

    if (slot != null) {
      // URL 变了或上一次失败：复用这个槽，重新 open
      await _resetSlot(slot);
    } else {
      slot = await _acquireSlot(
        preferEvictExcept: bvid,
        keep: keep,
        evictActive: evictActive,
      );
    }
    if (_disposed || slot == null) return;
    if (_cancelPreparingBvids.contains(bvid)) {
      slot.clearBinding();
      slot.state = FeedSlotState.idle;
      return;
    }

    final op = ++slot.opId;
    slot.bvid = bvid;
    slot.videoUrl = videoUrl;
    slot.audioUrl = audioUrl;
    slot.width = width;
    slot.height = height;
    slot.durationMs = durationMs;
    slot.error = null;
    slot.state = FeedSlotState.opening;

    final prepareSw = Stopwatch()..start();
    try {
      final mediaUrl = _buildMediaUrl(videoUrl, audioUrl);
      final extras = _bufferExtras();
      perf?.noteOpenStart(
        bvid: bvid,
        path: _sourceStrategy,
        buffer: '${_describeBuffer(extras)} '
            '${prefetchPolicy?.debugLabel ?? ''}',
        state: perfSummary,
      );
      final openSw = Stopwatch()..start();
      try {
        await _openOnReusedSlot(
          slot,
          Media(
            mediaUrl,
            start: startAt,
            extras: extras.isEmpty ? null : extras,
          ),
        );
        perf?.noteOpenEnd(
          bvid: bvid,
          elapsedMs: openSw.elapsedMilliseconds,
          ok: true,
          state: perfSummary,
        );
      } catch (_) {
        perf?.noteOpenEnd(
          bvid: bvid,
          elapsedMs: openSw.elapsedMilliseconds,
          ok: false,
          state: perfSummary,
        );
        rethrow;
      }
      final cancelledAfterOpen = _cancelPreparingBvids.contains(bvid);
      if (cancelledAfterOpen || _disposed || slot.opId != op) {
        if (cancelledAfterOpen && !_disposed && slot.opId == op) {
          slot.clearBinding();
          slot.state = FeedSlotState.idle;
          perf?.notePrepareDiscarded(
            bvid: bvid,
            reason: 'cancelled_after_open',
            state: perfSummary,
          );
        } else {
          perf?.notePrepareDiscarded(
            bvid: bvid,
            reason: 'stale_after_open',
            state: perfSummary,
          );
        }
        return;
      }
      try {
        await slot.player.setVolume(0);
      } catch (_) {}
      try {
        await slot.player.pause();
      } catch (_) {}
      // 暂停态 seek 到 0，让 mpv 提前解码并显示第一帧；
      // 切过去时直接 play，不再现解首帧。带 startAt 时由 Media.start 定位。
      if (startAt == null || startAt <= Duration.zero) {
        try {
          await slot.player.seek(Duration.zero);
        } catch (_) {}
      }
      final cancelledAfterSeek = _cancelPreparingBvids.contains(bvid);
      if (cancelledAfterSeek || _disposed || slot.opId != op) {
        if (cancelledAfterSeek && !_disposed && slot.opId == op) {
          slot.clearBinding();
          slot.state = FeedSlotState.idle;
          perf?.notePrepareDiscarded(
            bvid: bvid,
            reason: 'cancelled_after_seek',
            state: perfSummary,
          );
        } else {
          perf?.notePrepareDiscarded(
            bvid: bvid,
            reason: 'stale_after_seek',
            state: perfSummary,
          );
        }
        return;
      }
      slot.state = FeedSlotState.ready;
      _seedDuration(slot, op);
      perf?.noteSlotReady(
        bvid: bvid,
        totalMs: prepareSw.elapsedMilliseconds,
        openMs: openSw.elapsedMilliseconds,
        state: perfSummary,
      );
      _touchBvid(bvid);
      generation.value++;
    } catch (e, st) {
      if (_cancelPreparingBvids.contains(bvid)) {
        if (!_disposed && slot.opId == op) {
          slot.clearBinding();
          slot.state = FeedSlotState.idle;
        }
        perf?.notePrepareDiscarded(
          bvid: bvid,
          reason: 'cancelled_open_error',
          state: perfSummary,
        );
        return;
      }
      if (slot.opId == op) {
        slot.state = FeedSlotState.failed;
        slot.error = e.toString();
        perf?.notePrepareDiscarded(
          bvid: bvid,
          reason: 'open_error',
          state: perfSummary,
        );
        // 超时/失败时尝试取消底层打开，避免后台继续占用解码器。
        unawaited(() async {
          try {
            await slot!.player.stop();
          } catch (_) {}
        }());
      }
      if (kDebugMode) {
        debugPrint('VerticalFeedPlayerPool.prepare error: $e\n$st');
      }
    }
  }

  /// open 完成后等媒体报出真实片长并写回槽位。
  void _seedDuration(FeedPlayerSlot slot, int op) {
    final bvid = slot.bvid;
    if (bvid == null) return;
    slot.player.stream.duration
        .firstWhere((d) => d > Duration.zero)
        .timeout(const Duration(seconds: 8), onTimeout: () => Duration.zero)
        .then((d) {
      if (_disposed || d <= Duration.zero) return;
      if (slot.opId != op || slot.bvid != bvid) return;
      slot.durationMs = d.inMilliseconds;
      if (activeBvid.value == bvid) {
        durationSec.value = d.inSeconds;
      }
    }).catchError((_) {});
  }

  Future<bool> activate(
    String bvid, {
    String? videoUrl,
    String? audioUrl,
    int? width,
    int? height,
    int? durationMs,
    Duration? seekTo,
    bool muted = false,
    bool Function()? isValid,
  }) async {
    if (_disposed || bvid.isEmpty) return false;
    final epoch = ++_activationEpoch;
    bool stillValid() => _isActivationValid(epoch, isValid);
    if (!stillValid()) return false;

    FeedPlayerSlot? target = slotFor(bvid);
    final needPrepare = target == null ||
        !target.isReady ||
        (videoUrl != null &&
            videoUrl.isNotEmpty &&
            target.videoUrl != videoUrl);
    // 已经 ready 的槽位就是上一页预加载完成、可直接复用的目标。
    // 后续 prepare 仅发生在未预加载或 URL 变化的兜底路径。
    final reusedReady = !needPrepare && target != null && target.isReady;
    if (needPrepare && (videoUrl == null || videoUrl.isEmpty)) return false;

    // 先暂停旧的 active，准备下一条期间不要让旧视频继续出声。
    final prevBvid = activeBvid.value;
    final previous = (prevBvid != null && prevBvid != bvid)
        ? slotFor(prevBvid)
        : null;
    if (previous != null && previous != target) {
      await _pauseSlotForSwitch(previous, epoch);
      if (!stillValid()) return false;
    }

    if (needPrepare) {
      await prepare(
        bvid: bvid,
        videoUrl: videoUrl!,
        audioUrl: audioUrl,
        width: width,
        height: height,
        durationMs: durationMs,
        startAt: seekTo,
        evictActive: effectiveMaxSlots <= 1,
      );
      if (!stillValid()) return false;
      target = slotFor(bvid);
    }

    if (target == null || !target.isReady) return false;
    if (!stillValid()) return false;

    if (width != null) target.width = width;
    if (height != null) target.height = height;
    if (durationMs != null) target.durationMs = durationMs;

    // 旧的 active 槽降回 ready
    for (final s in _slots) {
      if (s.bvid != null &&
          s.bvid != bvid &&
          s.state == FeedSlotState.active) {
        s.state = FeedSlotState.ready;
      }
    }

    activeBvid.value = bvid;
    target.state = FeedSlotState.active;
    activeWidth = target.width;
    activeHeight = target.height;
    if (target.durationMs != null && target.durationMs! > 0) {
      durationSec.value = (target.durationMs! / 1000).round();
    } else {
      // 没有缓存片长时先清 0，等 stream.duration；不要沿用上一条
      durationSec.value = 0;
    }

    perf?.noteActivationHandoff(
      bvid: bvid,
      preloaded: reusedReady,
      bufferMs: target.player.state.buffer.inMilliseconds,
      startupBufferMs:
          (VerticalFeedPrefetchPolicy.startupHysteresisSecs * 1000).round(),
    );
    _bindActiveStreams(
      target.player,
      knownDurationMs: target.durationMs,
      preloadedReady: reusedReady,
    );

    try {
      if (seekTo != null && seekTo > Duration.zero) {
        await target.player.seek(seekTo);
        if (!stillValid()) return false;
      }
      await target.player.setVolume(muted ? 0 : Pref.playerVolume);
      if (!stillValid()) return false;
      _firstFramePending = true;
      _firstFrameBvid = bvid;
      _firstFrameEpoch = epoch;
      try {
        _firstFrameBasePositionMs =
            target.player.state.position.inMilliseconds;
      } catch (_) {
        _firstFrameBasePositionMs = 0;
      }
      await target.player.play();
      if (!stillValid()) {
        if (_firstFrameEpoch == epoch) _firstFramePending = false;
        if (activeBvid.value == bvid) {
          try {
            await target.player.pause();
          } catch (_) {}
        }
        return false;
      }
      audioSessionHandler?.setActive(true);
      _applySteadyBuffer(target.player, bvid);
      if (effectiveMaxSlots <= 1) {
        // 单路/内存压力模式：切到新页后释放上一条已暂停的媒体，
        // 避免虽然不预开、但旧槽仍占着解码器与媒体缓冲。
        unawaited(evictExcept({bvid}));
      }
    } catch (e, st) {
      if (_firstFrameEpoch == epoch) _firstFramePending = false;
      if (kDebugMode) {
        debugPrint('VerticalFeedPlayerPool.activate play error: $e\n$st');
      }
      if (stillValid()) {
        target.state = FeedSlotState.failed;
        target.error = e.toString();
        isPlaying.value = false;
        if (!_playingCtrl.isClosed) _playingCtrl.add(false);
        isBuffering.value = false;
      }
      return false;
    }

    if ((activeWidth == null || activeWidth == 0) ||
        (activeHeight == null || activeHeight == 0)) {
      try {
        final w = target.player.state.width;
        final h = target.player.state.height;
        if (w > 0 && h > 0) {
          activeWidth = w;
          activeHeight = h;
          target.width = w;
          target.height = h;
        }
      } catch (_) {}
    }

    // 注意：这里不写 generation，activate 只需要换出声焦点，
    // 槽位 controller/尺寸没变，不需要让所有页重建 Video。
    return true;
  }

  Future<void> _pauseSlotForSwitch(FeedPlayerSlot slot, int epoch) async {
    if (epoch != _activationEpoch) return;
    try {
      await slot.player.setVolume(0);
    } catch (_) {}
    if (epoch != _activationEpoch) return;
    try {
      await slot.player.pause();
    } catch (_) {}
  }

  Future<void> _unbindActiveStreams() async {
    await _bufSub?.cancel();
    await _posSub?.cancel();
    await _durSub?.cancel();
    await _playSub?.cancel();
    await _completedSub?.cancel();
    _bufSub = null;
    _posSub = null;
    _durSub = null;
    _playSub = null;
    _completedSub = null;
  }

  void _bindActiveStreams(
    Player player, {
    int? knownDurationMs,
    bool preloadedReady = false,
  }) {
    _bufSub?.cancel();
    _posSub?.cancel();
    _durSub?.cancel();
    _playSub?.cancel();
    _completedSub?.cancel();

    try {
      // media_kit 在 open(play:false) 时会因 START_FILE 把 buffering 置为
      // true，而预加载槽位本身就是暂停态（playing=false）。切页 activate
      // 时直接映射这两个值，每次切换都会先闪一段加载脉冲和暂停图标；
      // 实际上播放器已经 ready，马上要 play。对已预加载且缓存达到起播阈值
      // 的槽位按“即将播放”处理，后续真实的 buffering/playing 事件仍会覆盖。
      final startupBuffer = Duration(
        milliseconds:
            (VerticalFeedPrefetchPolicy.startupHysteresisSecs * 1000).round(),
      );
      final hasStartupBuffer = player.state.buffer >= startupBuffer;
      isBuffering.value = preloadedReady && hasStartupBuffer
          ? false
          : player.state.buffering;
      _activePosition = player.state.position;
      positionSec.value = _activePosition.inSeconds;
      if (!_positionCtrl.isClosed) _positionCtrl.add(_activePosition);
      // 片长只信已知值：同一个 Player 复用后 state.duration 可能还是
      // 上一条视频的旧值，盲读会把旧片长写回界面
      if (knownDurationMs != null && knownDurationMs > 0) {
        durationSec.value = (knownDurationMs / 1000).round();
      }
    } catch (_) {}

    // activate 的下一个动作就是 play()；先按播放中处理，避免把切页瞬间
    // 的暂停态误显示成用户暂停。play 的 playing 事件会继续校准。
    isPlaying.value = true;
    if (!_playingCtrl.isClosed) _playingCtrl.add(true);

    _bufSub = player.stream.buffering.listen((v) {
      if (!_disposed) isBuffering.value = v;
    });
    _posSub = player.stream.position.listen((d) {
      if (_disposed) return;
      _activePosition = d;
      positionSec.value = d.inSeconds;
      if (!_positionCtrl.isClosed) _positionCtrl.add(d);
      _maybeNoteFirstFrame(d);
    });
    _durSub = player.stream.duration.listen((d) {
      if (!_disposed && d.inSeconds > 0) durationSec.value = d.inSeconds;
    });
    _playSub = player.stream.playing.listen((v) {
      if (_disposed) return;
      isPlaying.value = v;
      if (!_playingCtrl.isClosed) _playingCtrl.add(v);
    });
    _completedSub = player.stream.completed.listen((v) {
      if (!_disposed && v) onCompleted?.call();
    });
  }

  /// media_kit 的 VideoController.waitUntilFirstFrameRendered 只对首次创建
  /// 生效，复用控制器换源时不会重置，因此这里用激活后首次播放位置推进
  /// 近似首帧时间；该时间会与 open/activate 耗时一起记录。
  void _maybeNoteFirstFrame(Duration position) {
    if (!_firstFramePending) return;
    final bvid = _firstFrameBvid;
    if (bvid == null || activeBvid.value != bvid) return;
    if (_firstFrameEpoch != _activationEpoch) return;
    if (position.inMilliseconds <= _firstFrameBasePositionMs) return;
    _firstFramePending = false;
    onFirstFrame?.call(bvid, position.inMilliseconds);
  }

  Future<void> pause({bool releaseAudioFocus = true}) async {
    try {
      await activePlayer?.pause();
    } catch (_) {}
    if (releaseAudioFocus) {
      audioSessionHandler?.setActive(false);
    }
  }

  /// 加载失败/切到未预加载的视频时暂停旧视频，但不影响随后开始的新 activate。
  Future<void> pauseActiveForSwitch() async {
    final epoch = _activationEpoch;
    final slot = activeSlot;
    if (slot == null) return;
    try {
      await slot.player.pause();
    } catch (_) {}
    if (epoch == _activationEpoch) {
      audioSessionHandler?.setActive(false);
    }
  }

  Future<void> play() async {
    if (_disposed) return;
    try {
      final player = activePlayer;
      if (player == null) return;
      await player.play();
      audioSessionHandler?.setActive(true);
      final bvid = activeBvid.value;
      if (bvid != null && bvid.isNotEmpty) {
        _applySteadyBuffer(player, bvid);
      }
    } catch (_) {}
  }

  Future<void> setMuted(bool muted) async {
    try {
      await activePlayer?.setVolume(muted ? 0 : Pref.playerVolume);
    } catch (_) {}
  }

  Future<void> seek(Duration d) async {
    try {
      await activePlayer?.seek(d);
      positionSec.value = d.inSeconds;
    } catch (_) {}
  }

  Future<void> setSpeed(double speed) async {
    try {
      await activePlayer?.setRate(speed);
    } catch (_) {}
  }

  Future<void> evictExcept(Set<String> keepBvids) async {
    if (_disposed) return;
    var changed = false;
    for (final s in _slots) {
      final id = s.bvid;
      if (id == null) continue;
      if (keepBvids.contains(id)) continue;
      if (_protectedBvids.contains(id)) continue;
      if (_prepareFutures.containsKey(id)) continue;
      if (id == activeBvid.value) continue;
      if (s.state == FeedSlotState.opening) continue;
      await _resetSlot(s);
      changed = true;
    }
    if (changed) generation.value++;
  }

  Future<void> dispose() async {
    final sw = Stopwatch()..start();
    final playerCount = _slots.length;
    _disposed = true;
    onCompleted = null;
    onFirstFrame = null;
    _firstFramePending = false;
    await _unbindActiveStreams();
    for (final s in _slots) {
      final playerSw = Stopwatch()..start();
      try {
        await s.player.dispose();
      } catch (_) {}
      perf?.notePlayerDispose(playerSw.elapsedMilliseconds);
    }
    _slots.clear();
    _prepareFutures.clear();
    _protectedBvids.clear();
    _cancelPreparingBvids.clear();
    activeBvid.value = null;
    perf?.notePoolDispose(
      players: playerCount,
      elapsedMs: sw.elapsedMilliseconds,
    );
    if (!_positionCtrl.isClosed) await _positionCtrl.close();
    if (!_playingCtrl.isClosed) await _playingCtrl.close();
  }
}
