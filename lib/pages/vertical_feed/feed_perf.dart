import 'dart:async';

import 'package:PiliPlus/services/logger.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/scheduler.dart';

/// 竖屏播放器性能埋点。
///
/// 日志统一带 `[VF_PERF]` 前缀，可通过日志设置或 logcat 检索。
/// 埋点只记录事件边界和聚合数据，不逐帧输出，避免本身造成明显开销。
class VerticalFeedPerf {
  static const _tag = '[VF_PERF]';
  static const _frameBudgetUs = 16667;
  static const _maxSamples = 200;
  static const _settleKeepUs = 2000000;

  final bool _enabled = Pref.enableLog;
  final Stopwatch _clock = Stopwatch()..start();

  int? _swipeStartUs;
  int? _swipeSettleUs;
  int _swipeSeq = 0;

  int _requestSeq = 0;
  int _requestStartUs = 0;
  int? _requestIndex;
  String? _requestBvid;
  bool _firstFramePending = false;
  int? _firstFrameAtUs;
  bool _afterSettleSampleRecorded = false;
  int _supersededSwitches = 0;

  int _bufferedUs = 0;
  int? _bufferingStartUs;

  final List<int> _firstFrameSwitchSamplesUs = [];
  final List<int> _firstFrameSettleSamplesUs = [];

  bool _collectFrames = false;
  bool _timingsRegistered = false;
  int _frameCount = 0;
  int? _frameSeq;
  final List<int> _frameBuildUs = [];
  final List<int> _frameRasterUs = [];
  final List<int> _frameTotalUs = [];
  Timer? _frameTimer;

  int _playerCreates = 0;
  int _playerCreateMs = 0;
  int _openCount = 0;
  int _openMs = 0;
  int _openFailures = 0;
  int _resetCount = 0;
  int _resetMs = 0;
  int _playerDisposes = 0;
  int _playerDisposeMs = 0;
  int _prepareCancels = 0;
  int _pageChanges = 0;
  int _slotRecreates = 0;
  bool _lowMemory = false;

  VerticalFeedPerf() {
    if (_enabled) {
      _timingsRegistered = true;
      SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);
    }
  }

  int _nowUs() => _clock.elapsedMicroseconds;

  String _ms(num microseconds) =>
      (microseconds / 1000).toStringAsFixed(1);

  String _pct(List<int> samples, double p) {
    if (samples.isEmpty) return '-';
    final sorted = [...samples]..sort();
    final index = ((sorted.length - 1) * p).round();
    return _ms(sorted[index]);
  }

  void _log(String message) {
    if (!_enabled) return;
    logger.w('$_tag $message');
  }

  void noteSourceStrategy({
    required String strategy,
    required bool swapSourceSupported,
  }) {
    _log(
      'source_strategy=$strategy swap_source_supported=$swapSourceSupported',
    );
  }

  void noteSessionStart({
    required int maxSlots,
    required bool lowEnd,
    required String network,
  }) {
    _log(
      'session max_slots=$maxSlots low_end=$lowEnd $network',
    );
  }

  void noteNetworkPolicy(String label) {
    _log('network_policy $label');
  }

  void noteLowMemory() {
    _lowMemory = true;
    _log('memory_pressure low_memory_mode=true');
  }

  void noteMemoryPressureIgnored(String reason) {
    _log('memory_pressure ignored reason=$reason');
  }

  void noteSwipeStart() {
    if (!_enabled) return;
    if (_collectFrames && _frameSeq != null) {
      _finishFrameStats(_frameSeq!);
    }
    _swipeSeq++;
    _swipeStartUs = _nowUs();
    _swipeSettleUs = null;
    _firstFrameAtUs = null;
    _afterSettleSampleRecorded = false;
    _frameSeq = _swipeSeq;
    _frameBuildUs.clear();
    _frameRasterUs.clear();
    _frameTotalUs.clear();
    _frameCount = 0;
    _collectFrames = true;
    _frameTimer?.cancel();
    _frameTimer = null;
    _log('swipe_start seq=$_swipeSeq');
  }

  void noteSwitchRequest({
    required int index,
    String? bvid,
    required bool preloaded,
    required bool buffering,
  }) {
    if (!_enabled) return;
    final now = _nowUs();
    final lastSettle = _swipeSettleUs;
    if (lastSettle != null && now - lastSettle > _settleKeepUs) {
      _swipeSettleUs = null;
    }
    final previousPending = _firstFramePending;
    final previousBvid = _requestBvid;
    final swipeActive =
        _swipeStartUs != null && _swipeSettleUs == null;
    _requestSeq++;
    _requestStartUs = now;
    _requestIndex = index;
    _requestBvid = bvid;
    _firstFramePending = true;
    _firstFrameAtUs = null;
    _afterSettleSampleRecorded = false;
    _bufferedUs = 0;
    _bufferingStartUs = buffering ? now : null;
    if (previousPending) _supersededSwitches++;
    _log(
      'switch_request seq=$_requestSeq index=$index bvid=${bvid ?? '-'} '
      'preloaded=$preloaded swipe_active=$swipeActive '
      'superseded=${previousPending ? previousBvid ?? '-' : 'none'} '
      'buffering=$buffering',
    );
  }

  void noteActivateStart(
    int index,
    String? bvid, {
    required String state,
  }) {
    _log(
      'activate_start index=$index bvid=${bvid ?? '-'} $state',
    );
  }

  void noteActivateEnd(
    int index,
    String? bvid, {
    required bool ok,
    required int elapsedMs,
    required String state,
  }) {
    _log(
      'activate_end index=$index bvid=${bvid ?? '-'} ok=$ok '
      'elapsed_ms=$elapsedMs $state',
    );
  }

  void notePlaybackStart({
    required int index,
    required String? bvid,
  }) {
    _log(
      'play_started index=$index bvid=${bvid ?? '-'}',
    );
  }

  void noteBuffering(bool buffering) {
    if (!_enabled || !_firstFramePending) return;
    final now = _nowUs();
    if (buffering) {
      _bufferingStartUs ??= now;
    } else {
      final start = _bufferingStartUs;
      if (start != null) {
        _bufferedUs += now - start;
        _bufferingStartUs = null;
      }
    }
  }

  void noteFirstFrame({
    required String bvid,
    required int positionMs,
    required String state,
  }) {
    if (!_enabled || !_firstFramePending || _requestBvid != bvid) return;
    final now = _nowUs();
    if (_bufferingStartUs != null) {
      _bufferedUs += now - _bufferingStartUs!;
      _bufferingStartUs = null;
    }
    final sinceSwitch = now - _requestStartUs;
    final settle = _swipeSettleUs;
    final sinceSettle =
        settle != null && now >= settle ? now - settle : null;
    _firstFrameAtUs = now;
    _firstFramePending = false;
    _addSample(_firstFrameSwitchSamplesUs, sinceSwitch);
    if (sinceSettle != null && !_afterSettleSampleRecorded) {
      _addSample(_firstFrameSettleSamplesUs, sinceSettle);
      _afterSettleSampleRecorded = true;
    }
    _log(
      'first_frame seq=$_requestSeq index=${_requestIndex ?? '-'} '
      'bvid=$bvid since_switch_ms=${_ms(sinceSwitch)} '
      'after_settle_ms=${sinceSettle == null ? '-' : _ms(sinceSettle)} '
      'buffering_ms=${_ms(_bufferedUs)} position_ms=$positionMs $state',
    );
    if (_firstFrameSwitchSamplesUs.length % 10 == 0) {
      logSummary();
    }
  }

  void noteSwitchFailed(String? bvid, String reason) {
    if (!_enabled) return;
    if (bvid != null && _requestBvid != bvid) return;
    _firstFramePending = false;
    _bufferingStartUs = null;
    _log(
      'switch_failed seq=$_requestSeq index=${_requestIndex ?? '-'} '
      'bvid=${bvid ?? '-'} reason=$reason',
    );
  }

  void noteSwipeSettled({required int index, String? bvid}) {
    if (!_enabled) return;
    final now = _nowUs();
    final start = _swipeStartUs;
    _swipeSettleUs = now;
    if (!_firstFramePending &&
        _firstFrameAtUs != null &&
        !_afterSettleSampleRecorded) {
      _addSample(_firstFrameSettleSamplesUs, 0);
      _afterSettleSampleRecorded = true;
    }
    final already = _firstFrameAtUs == null
        ? null
        : now - _firstFrameAtUs!;
    _log(
      'swipe_settle seq=$_swipeSeq index=$index bvid=${bvid ?? '-'} '
      'dt_ms=${start == null ? '-' : _ms(now - start)} '
      'first_frame_pending=$_firstFramePending '
      'first_frame_before_settle_ms='
      '${already == null || already < 0 ? '-' : _ms(already)}',
    );
    if (_collectFrames) {
      _frameSeq = _swipeSeq;
      _frameTimer?.cancel();
      _frameTimer = Timer(const Duration(milliseconds: 180), () {
        if (_frameSeq == _swipeSeq) {
          _finishFrameStats(_swipeSeq);
        }
      });
    }
  }

  void noteOpenStart({
    required String bvid,
    required String path,
    required String buffer,
    required String state,
  }) {
    _log(
      'open_start bvid=$bvid path=$path $buffer $state',
    );
  }

  void noteOpenEnd({
    required String bvid,
    required int elapsedMs,
    required bool ok,
    required String state,
  }) {
    _openCount++;
    _openMs += elapsedMs;
    if (!ok) _openFailures++;
    _log(
      'open_end bvid=$bvid path=reuse_open ok=$ok '
      'elapsed_ms=$elapsedMs $state',
    );
  }

  void noteActiveBuffer({
    required String bvid,
    required String buffer,
  }) {
    _log('active_buffer bvid=$bvid $buffer');
  }

  void noteSlotReady({
    required String bvid,
    required int totalMs,
    required int openMs,
    required String state,
  }) {
    _log(
      'slot_ready bvid=$bvid total_ms=$totalMs open_ms=$openMs $state',
    );
  }

  /// activate 交接信息：preloaded=false 表示预加载未命中；
  /// [bufferMs] 是 demuxer 已缓存的前向时长，[startupBufferMs] 是起播阈值。
  /// 用来确认“切页加载”究竟是预加载未命中，还是已命中但 UI 状态投影错误。
  void noteActivationHandoff({
    required String bvid,
    required bool preloaded,
    required int bufferMs,
    required int startupBufferMs,
  }) {
    _log(
      'activate_handoff bvid=$bvid preloaded=$preloaded '
      'buffer_ms=$bufferMs startup_ms=$startupBufferMs',
    );
  }

  void notePrepareDiscarded({
    required String bvid,
    required String reason,
    required String state,
  }) {
    _log(
      'prepare_discarded bvid=$bvid reason=$reason $state',
    );
  }

  void noteSlotReset({
    required String? bvid,
    required int elapsedMs,
    required String state,
  }) {
    _resetCount++;
    _resetMs += elapsedMs;
    _log(
      'slot_reset bvid=${bvid ?? '-'} path=reuse_reset '
      'elapsed_ms=$elapsedMs $state',
    );
  }

  void notePrepareCoalesced(String bvid) {
    _log('prepare_coalesced bvid=$bvid');
  }

  void notePrepareCancel(String bvid) {
    _prepareCancels++;
    _log('prepare_cancel bvid=$bvid');
  }

  void notePageChange(int index) {
    _pageChanges++;
    _log('page_changed index=$index');
  }

  void notePlayerCreate({
    required int elapsedMs,
    required int players,
  }) {
    _playerCreates++;
    _playerCreateMs += elapsedMs;
    _log(
      'player_create elapsed_ms=$elapsedMs players=$players',
    );
  }

  void noteSlotRecreate(String bvid) {
    _slotRecreates++;
    _log('slot_recreate bvid=$bvid');
  }

  void notePlayerDispose(int elapsedMs) {
    _playerDisposes++;
    _playerDisposeMs += elapsedMs;
    _log('player_dispose elapsed_ms=$elapsedMs');
  }

  void notePoolDispose({
    required int players,
    required int elapsedMs,
  }) {
    _log(
      'pool_dispose players=$players elapsed_ms=$elapsedMs',
    );
  }

  void logSummary() {
    if (!_enabled) return;
    _log(
      'summary switches=$_requestSeq '
      'superseded=$_supersededSwitches '
      'first_frames=${_firstFrameSwitchSamplesUs.length} '
      'switch_p50_ms=${_pct(_firstFrameSwitchSamplesUs, 0.5)} '
      'switch_p90_ms=${_pct(_firstFrameSwitchSamplesUs, 0.9)} '
      'after_settle_samples=${_firstFrameSettleSamplesUs.length} '
      'after_settle_p50_ms=${_pct(_firstFrameSettleSamplesUs, 0.5)} '
      'after_settle_p90_ms=${_pct(_firstFrameSettleSamplesUs, 0.9)} '
      'player_creates=$_playerCreates/${_playerCreateMs}ms '
      'opens=$_openCount/${_openMs}ms open_failures=$_openFailures '
      'resets=$_resetCount/${_resetMs}ms '
      'disposals=$_playerDisposes/${_playerDisposeMs}ms '
      'prepare_cancels=$_prepareCancels '
      'page_changes=$_pageChanges '
      'slot_recreates=$_slotRecreates '
      'low_memory=$_lowMemory',
    );
  }

  void dispose() {
    _frameTimer?.cancel();
    _frameTimer = null;
    _collectFrames = false;
    if (_timingsRegistered) {
      SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
      _timingsRegistered = false;
    }
  }

  void _addSample(List<int> samples, int value) {
    samples.add(value);
    if (samples.length > _maxSamples) {
      samples.removeAt(0);
    }
  }

  void _onFrameTimings(List<FrameTiming> timings) {
    if (!_collectFrames) return;
    for (final timing in timings) {
      _frameCount++;
      _frameBuildUs.add(timing.buildDuration.inMicroseconds);
      _frameRasterUs.add(timing.rasterDuration.inMicroseconds);
      _frameTotalUs.add(timing.totalSpan.inMicroseconds);
    }
  }

  void _finishFrameStats(int seq) {
    _collectFrames = false;
    final frames = _frameCount;
    final slow = _frameTotalUs
        .where((totalUs) => totalUs > _frameBudgetUs)
        .length;
    _log(
      'swipe_frames seq=$seq frames=$frames '
      'build_p90_ms=${_pct(_frameBuildUs, 0.9)} '
      'raster_p90_ms=${_pct(_frameRasterUs, 0.9)} '
      'total_p90_ms=${_pct(_frameTotalUs, 0.9)} '
      'slow_frames=$slow',
    );
    _frameBuildUs.clear();
    _frameRasterUs.clear();
    _frameTotalUs.clear();
    _frameCount = 0;
  }
}
