import 'dart:async';
import 'dart:io' show Platform;

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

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
  bool prepared = false;
  bool busy = false;

  /// 首帧预热任务；activate 前要先等它结束，避免 play/pause 互相打架
  Future<void>? priming;

  /// 预热代号：activate 或换绑后 +1，作废仍在跑的预热，
  /// 免得它把已经开播的画面按停
  int primeGeneration = 0;

  void clearBinding() {
    bvid = null;
    videoUrl = null;
    audioUrl = null;
    width = null;
    height = null;
    durationMs = null;
    prepared = false;
    busy = false;
    priming = null;
    primeGeneration++;
  }
}

/// B 站式竖屏：最多 3 路 Player；每页可常驻绑定自己的 VideoController。
/// 滑动主要切换出声焦点，而不是现 open + 现挂纹理。
class VerticalFeedPlayerPool {
  VerticalFeedPlayerPool({this.maxSlots = 3});

  final int maxSlots;
  final List<FeedPlayerSlot> _slots = [];

  final activeBvid = RxnString();
  final generation = 0.obs;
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

  void Function()? onCompleted;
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
    if (s == null || !s.prepared) return null;
    return s.videoController;
  }

  (int?, int?) dimsFor(String? bvid) {
    final s = slotFor(bvid);
    return (s?.width, s?.height);
  }

  VideoController? get activeVideoController => activeSlot?.videoController;

  Player? get activePlayer => activeSlot?.player;

  Future<FeedPlayerSlot> _createSlot() async {
    final opt = <String, String>{
      'video-sync': Pref.videoSync,
      if (Platform.isAndroid) 'ao': Pref.audioOutput,
      'volume': (PlatformUtils.isMobile ? Pref.playerVolume : 100).toString(),
    };
    final autosync = Pref.autosync;
    if (autosync != '0') {
      opt['autosync'] = autosync;
    }

    final player = await Player.create(
      configuration: PlayerConfiguration(
        logLevel: kDebugMode ? .warn : .error,
        options: opt,
      ),
    );

    final vc = await VideoController.create(
      player,
      configuration: const VideoControllerConfiguration(
        enableHardwareAcceleration: true,
        androidAttachSurfaceAfterVideoParameters: true,
      ),
    );

    player.setMediaHeader(
      userAgent: BrowserUa.pc,
      referer: HttpString.baseUrl,
    );

    return FeedPlayerSlot(player: player, videoController: vc);
  }

  /// 取一个可复用的槽；池满且都在忙、只剩当前播放槽时返回 null，
  /// 由调用方放弃本次预开，避免把正在看的视频挤掉。
  Future<FeedPlayerSlot?> _acquireFreeSlot({
    String? preferEvictExcept,
    Set<String>? keep,
  }) async {
    for (final s in _slots) {
      if (s.bvid == null && !s.busy) return s;
    }
    if (_slots.length < maxSlots) {
      final s = await _createSlot();
      _slots.add(s);
      return s;
    }
    final active = activeBvid.value;
    bool evictable(FeedPlayerSlot s) {
      if (s.busy || s.bvid == active) return false;
      final id = s.bvid;
      if (id != null && keep != null && keep.contains(id)) return false;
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
    // 都 busy 或都属于 keep：不抢，交给下次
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

  Map<String, String> _bufferExtras() => Pref.initBuffer();

  Future<void> _resetSlot(FeedPlayerSlot slot) async {
    slot.busy = true;
    try {
      try {
        await slot.player.pause();
      } catch (_) {}
      try {
        await slot.player.stop();
      } catch (_) {}
      slot.clearBinding();
    } finally {
      slot.busy = false;
    }
  }

  Future<void> prepare({
    required String bvid,
    required String videoUrl,
    String? audioUrl,
    int? width,
    int? height,
    int? durationMs,
    Set<String>? keep,
  }) async {
    if (_disposed || bvid.isEmpty || videoUrl.isEmpty) return;

    for (final s in _slots) {
      if (s.bvid == bvid && s.prepared && s.videoUrl == videoUrl) {
        if (width != null) s.width = width;
        if (height != null) s.height = height;
        return;
      }
      if (s.bvid == bvid && s.busy) return;
    }

    final slot = await _acquireFreeSlot(
      preferEvictExcept: bvid,
      keep: keep,
    );
    if (_disposed || slot == null) return;

    slot.busy = true;
    slot.bvid = bvid;
    slot.videoUrl = videoUrl;
    slot.audioUrl = audioUrl;
    slot.width = width;
    slot.height = height;
    slot.durationMs = durationMs;
    slot.prepared = false;

    try {
      final mediaUrl = _buildMediaUrl(videoUrl, audioUrl);
      final extras = _bufferExtras();
      await slot.player.open(
        Media(mediaUrl, extras: extras.isEmpty ? null : extras),
        play: false,
      );
      try {
        await slot.player.setVolume(0);
      } catch (_) {}
      try {
        await slot.player.pause();
      } catch (_) {}
      slot.prepared = true;
      final primeGen = ++slot.primeGeneration;
      slot.priming = _primeFirstFrame(slot, primeGen);
      _seedDuration(slot);
      generation.value++;
    } catch (e, st) {
      if (kDebugMode) {
        debugPrint('VerticalFeedPlayerPool.prepare error: $e\n$st');
      }
      slot.clearBinding();
    } finally {
      slot.busy = false;
    }
  }

  /// open 完成后等媒体报出真实片长并写回槽位。
  /// 这样相邻视频在滑过去之前就有时长，activate 不必盲读 state.duration。
  void _seedDuration(FeedPlayerSlot slot) {
    final bvid = slot.bvid;
    if (bvid == null) return;
    slot.player.stream.duration
        .firstWhere((d) => d > Duration.zero)
        .timeout(const Duration(seconds: 8), onTimeout: () => Duration.zero)
        .then((d) {
      if (_disposed || d <= Duration.zero || slot.bvid != bvid) return;
      slot.durationMs = d.inMilliseconds;
      if (activeBvid.value == bvid) {
        durationSec.value = d.inSeconds;
      }
    }).catchError((_) {});
  }

  /// 预热首帧：短暂播到第一帧再暂停，让解码器就绪。
  /// 切过去时画面是连续的，不会先停一下再起播。
  /// 全程音量 0，不会出声；已经在播的槽直接跳过。
  Future<void> _primeFirstFrame(FeedPlayerSlot slot, int gen) async {
    final bvid = slot.bvid;
    if (bvid == null || _disposed) return;
    final sw = Stopwatch()..start();
    try {
      if (activeBvid.value == bvid) return;
      await slot.player.play();
      await slot.player.stream.position
          .firstWhere((p) => p > Duration.zero)
          .timeout(
            const Duration(milliseconds: 800),
            onTimeout: () => Duration.zero,
          );
      // 期间可能已经被激活/换绑，别把正在播的画面按停
      if (_disposed || slot.bvid != bvid) return;
      if (slot.primeGeneration != gen) return;
      if (activeBvid.value == bvid) return;
      await slot.player.pause();
      if (slot.primeGeneration != gen) return;
      if (activeBvid.value == bvid) return;
      // 预热会把进度往前推一点，回到 0，切过去时从头播
      await slot.player.seek(Duration.zero);
      await slot.player.setVolume(0);
      if (kDebugMode) {
        debugPrint('[vfeed] prime $bvid ${sw.elapsedMilliseconds}ms');
      }
    } catch (_) {}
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
  }) async {
    if (_disposed || bvid.isEmpty) return false;

    FeedPlayerSlot? target = slotFor(bvid);
    if (target == null || !target.prepared) {
      if (videoUrl == null || videoUrl.isEmpty) return false;
      await prepare(
        bvid: bvid,
        videoUrl: videoUrl,
        audioUrl: audioUrl,
        width: width,
        height: height,
        durationMs: durationMs,
      );
      target = slotFor(bvid);
    }

    if (target == null || !target.prepared) return false;

    final sw = kDebugMode ? (Stopwatch()..start()) : null;

    if (width != null) target.width = width;
    if (height != null) target.height = height;
    if (durationMs != null) target.durationMs = durationMs;

    // 首帧预热还没结束就先等它，避免随后的 play/pause 交错打断起播；
    // 最多等 400ms，剩下的交给下面的 activeBvid 判断去兜底
    final priming = target.priming;
    if (priming != null) {
      await priming.timeout(
        const Duration(milliseconds: 400),
        onTimeout: () {},
      );
      target.priming = null;
    }
    // 作废仍在跑的预热，它后续的 pause/seek 会被代号检查挡掉
    target.primeGeneration++;

    activeBvid.value = bvid;
    activeWidth = target.width;
    activeHeight = target.height;
    if (target.durationMs != null && target.durationMs! > 0) {
      durationSec.value = (target.durationMs! / 1000).round();
    } else {
      // 没有缓存片长时先清 0，等 stream.duration；不要沿用上一条
      durationSec.value = 0;
    }

    _bindActiveStreams(target.player, knownDurationMs: target.durationMs);

    try {
      if (seekTo != null && seekTo > Duration.zero) {
        await target.player.seek(seekTo);
      }
      await target.player.setVolume(muted ? 0 : Pref.playerVolume);
      await target.player.play();
    } catch (e, st) {
      if (kDebugMode) {
        debugPrint('VerticalFeedPlayerPool.activate play error: $e\n$st');
      }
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

    // 其它槽 prepare 时已静音，晚几百毫秒暂停也不会出声，
    // 不阻塞当前视频起播
    for (final s in _slots) {
      if (s.bvid == null || s.bvid == bvid || !s.prepared) continue;
      unawaited(_silenceSlot(s));
    }

    if (sw != null) {
      debugPrint('[vfeed] activate $bvid ${sw.elapsedMilliseconds}ms');
    }

    generation.value++;
    return true;
  }

  Future<void> _silenceSlot(FeedPlayerSlot slot) async {
    try {
      await slot.player.pause();
      await slot.player.setVolume(0);
    } catch (_) {}
  }

  void _bindActiveStreams(Player player, {int? knownDurationMs}) {
    _bufSub?.cancel();
    _posSub?.cancel();
    _durSub?.cancel();
    _playSub?.cancel();
    _completedSub?.cancel();

    try {
      isBuffering.value = player.state.buffering;
      positionSec.value = player.state.position.inSeconds;
      // 片长只信已知值：同一个 Player 复用后 state.duration 可能还是
      // 上一条视频的旧值，盲读会把旧片长写回界面
      if (knownDurationMs != null && knownDurationMs > 0) {
        durationSec.value = (knownDurationMs / 1000).round();
      }
      isPlaying.value = player.state.playing;
    } catch (_) {}

    _bufSub = player.stream.buffering.listen((v) {
      if (!_disposed) isBuffering.value = v;
    });
    _posSub = player.stream.position.listen((d) {
      if (!_disposed) positionSec.value = d.inSeconds;
    });
    _durSub = player.stream.duration.listen((d) {
      if (!_disposed && d.inSeconds > 0) durationSec.value = d.inSeconds;
    });
    _playSub = player.stream.playing.listen((v) {
      if (!_disposed) isPlaying.value = v;
    });
    _completedSub = player.stream.completed.listen((v) {
      if (!_disposed && v) onCompleted?.call();
    });
  }

  Future<void> pause() async {
    try {
      await activePlayer?.pause();
    } catch (_) {}
  }

  Future<void> play() async {
    try {
      await activePlayer?.play();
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
    for (final s in _slots) {
      final id = s.bvid;
      if (id == null) continue;
      if (keepBvids.contains(id)) continue;
      if (id == activeBvid.value) continue;
      await _resetSlot(s);
    }
    generation.value++;
  }

  Future<void> dispose() async {
    _disposed = true;
    onCompleted = null;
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
    for (final s in _slots) {
      try {
        await s.player.dispose();
      } catch (_) {}
    }
    _slots.clear();
    activeBvid.value = null;
  }
}
