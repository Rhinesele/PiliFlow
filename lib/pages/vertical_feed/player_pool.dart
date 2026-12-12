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

/// 竖屏 Feed 用的轻量播放器槽。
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

  /// 已 open 完成（不一定在播）
  bool prepared = false;

  /// 是否正在 prepare / open
  bool busy = false;

  void clearBinding() {
    bvid = null;
    videoUrl = null;
    audioUrl = null;
    width = null;
    height = null;
    durationMs = null;
    prepared = false;
    busy = false;
  }
}

/// 竖屏「最多 3 路」media_kit 播放器池。
///
/// 设计目标：
/// - 当前：有声播放
/// - 相邻：已 open + 静音暂停，滑过去时直接 activate，避免现 setDataSource
/// - 远离：dispose 后重建空槽，控制内存
class VerticalFeedPlayerPool {
  VerticalFeedPlayerPool({this.maxSlots = 3});

  final int maxSlots;

  final List<FeedPlayerSlot> _slots = [];

  /// 当前正在展示的 bvid
  final activeBvid = RxnString();

  /// 每次切换画面时 +1，方便 Obx 刷新 Video
  final generation = 0.obs;

  /// 池内缓冲状态（当前槽）
  final isBuffering = false.obs;

  /// 当前进度（秒）
  final positionSec = 0.obs;

  /// 当前时长（秒）
  final durationSec = 0.obs;

  /// 是否在播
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
    for (final s in _slots) {
      if (s.bvid == id) return s;
    }
    return null;
  }

  VideoController? get activeVideoController => activeSlot?.videoController;

  Player? get activePlayer => activeSlot?.player;

  /// 创建空槽（Player + VideoController）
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

    late final Player player;
    // PiliFlow 的 media_kit 可能带 Player.create；失败则回退普通构造
    try {
      player = await Player.create(
        configuration: PlayerConfiguration(options: opt),
      );
    } catch (_) {
      try {
        player = Player(configuration: PlayerConfiguration(options: opt));
      } catch (_) {
        player = Player();
      }
    }

    final vc = await VideoController.create(
      player,
      configuration: const VideoControllerConfiguration(
        enableHardwareAcceleration: true,
        androidAttachSurfaceAfterVideoParameters: false,
      ),
    );

    try {
      player.setMediaHeader(
        userAgent: BrowserUa.pc,
        referer: HttpString.baseUrl,
      );
    } catch (_) {}

    return FeedPlayerSlot(player: player, videoController: vc);
  }

  Future<FeedPlayerSlot> _acquireFreeSlot() async {
    for (final s in _slots) {
      if (s.bvid == null && !s.busy) return s;
    }
    if (_slots.length < maxSlots) {
      final s = await _createSlot();
      _slots.add(s);
      return s;
    }
    // 回收一个非 active、非 busy 的槽
    final active = activeBvid.value;
    for (final s in _slots) {
      if (s.bvid != active && !s.busy) {
        await _resetSlot(s);
        return s;
      }
    }
    // 兜底：硬拿第一个非 active
    for (final s in _slots) {
      if (s.bvid != active) {
        await _resetSlot(s);
        return s;
      }
    }
    return _slots.first;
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

  /// 后台预打开（静音、不自动 play）
  Future<void> prepare({
    required String bvid,
    required String videoUrl,
    String? audioUrl,
    int? width,
    int? height,
    int? durationMs,
  }) async {
    if (_disposed || bvid.isEmpty || videoUrl.isEmpty) return;

    // 已有同 bvid 且 URL 一致
    for (final s in _slots) {
      if (s.bvid == bvid && s.prepared && s.videoUrl == videoUrl) {
        return;
      }
    }

    // 已有同 bvid 但在忙
    for (final s in _slots) {
      if (s.bvid == bvid && s.busy) return;
    }

    final slot = await _acquireFreeSlot();
    if (_disposed) return;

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
        Media(
          mediaUrl,
          extras: extras.isEmpty ? null : extras,
        ),
        play: false,
      );
      try {
        await slot.player.setVolume(0);
      } catch (_) {}
      try {
        await slot.player.pause();
      } catch (_) {}
      slot.prepared = true;
    } catch (e, st) {
      if (kDebugMode) {
        debugPrint('VerticalFeedPlayerPool.prepare error: $e\n$st');
      }
      slot.clearBinding();
    } finally {
      slot.busy = false;
    }
  }

  /// 切换到指定 bvid 为当前播放。
  /// 若池中已 prepare，则直接出声播放；否则现场 open（兜底，可能仍有一次卡顿）。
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

    // 已经是当前且在播
    if (activeBvid.value == bvid && activeSlot?.prepared == true) {
      final p = activePlayer;
      if (p != null) {
        try {
          await p.setVolume(muted ? 0 : Pref.playerVolume);
          await p.play();
        } catch (_) {}
      }
      return true;
    }

    // 先把旧的当前静音暂停
    final prev = activeSlot;
    if (prev != null && prev.bvid != bvid) {
      try {
        await prev.player.pause();
        await prev.player.setVolume(0);
      } catch (_) {}
    }

    FeedPlayerSlot? target;
    for (final s in _slots) {
      if (s.bvid == bvid && s.prepared) {
        target = s;
        break;
      }
    }

    // 池里没有：必须有 URL，现场 prepare
    if (target == null) {
      if (videoUrl == null || videoUrl.isEmpty) return false;
      await prepare(
        bvid: bvid,
        videoUrl: videoUrl,
        audioUrl: audioUrl,
        width: width,
        height: height,
        durationMs: durationMs,
      );
      for (final s in _slots) {
        if (s.bvid == bvid && s.prepared) {
          target = s;
          break;
        }
      }
    }

    if (target == null || !target.prepared) return false;

    activeBvid.value = bvid;
    activeWidth = target.width ?? width;
    activeHeight = target.height ?? height;
    if (target.durationMs != null) {
      durationSec.value = (target.durationMs! / 1000).round();
    }

    _bindActiveStreams(target.player);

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

    generation.value++;
    return true;
  }

  void _bindActiveStreams(Player player) {
    _bufSub?.cancel();
    _posSub?.cancel();
    _durSub?.cancel();
    _playSub?.cancel();
    _completedSub?.cancel();

    try {
      isBuffering.value = player.state.buffering;
      positionSec.value = player.state.position.inSeconds;
      durationSec.value = player.state.duration.inSeconds;
      isPlaying.value = player.state.playing;
    } catch (_) {}

    _bufSub = player.stream.buffering.listen((v) {
      if (!_disposed) isBuffering.value = v;
    });
    _posSub = player.stream.position.listen((d) {
      if (!_disposed) positionSec.value = d.inSeconds;
    });
    _durSub = player.stream.duration.listen((d) {
      if (!_disposed) durationSec.value = d.inSeconds;
    });
    _playSub = player.stream.playing.listen((v) {
      if (!_disposed) isPlaying.value = v;
    });
    _completedSub = player.stream.completed.listen((v) {
      if (!_disposed && v) {
        onCompleted?.call();
      }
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

  /// 只保留 keepBvids 中的槽，其余重置（Player 实例保留以复用）
  Future<void> evictExcept(Set<String> keepBvids) async {
    if (_disposed) return;
    for (final s in _slots) {
      final id = s.bvid;
      if (id == null) continue;
      if (!keepBvids.contains(id)) {
        // 不要清掉当前正在播的
        if (id == activeBvid.value) continue;
        await _resetSlot(s);
      }
    }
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
