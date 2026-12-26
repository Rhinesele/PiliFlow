import 'dart:async';

import 'package:PiliPlus/http/fav.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/member.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models_new/video/video_shot/data.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/member/archive_order_type_app.dart';
import 'package:PiliPlus/models/common/member/contribute_type.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/home/rcmd/result.dart';
import 'package:PiliPlus/models_new/space/space_archive/item.dart';
import 'package:PiliPlus/pages/common/common_controller.dart';
import 'package:PiliPlus/pages/vertical_feed/feed_meta.dart';
import 'package:PiliPlus/pages/vertical_feed/feed_perf.dart';
import 'package:PiliPlus/pages/vertical_feed/player_pool.dart';
import 'package:PiliPlus/pages/vertical_feed/prefetch_policy.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/services/service_locator.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/device_perf.dart';
import 'package:PiliPlus/utils/id_utils.dart';
import 'package:PiliPlus/utils/num_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter/widgets.dart'
    show
        AppLifecycleState,
        ScrollController,
        WidgetsBinding,
        WidgetsBindingObserver;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:media_kit_video/media_kit_video.dart';

enum VerticalFeedPlayMode {
  autoNext,
  loopCurrent,
  stop,
}

class VerticalFeedController extends GetxController
    with ScrollOrRefreshMixin, WidgetsBindingObserver {
  VerticalFeedController() {
    perf = VerticalFeedPerf();
    prefetchPolicy = VerticalFeedPrefetchPolicy(
      onChanged: (policy) => perf.noteNetworkPolicy(policy.debugLabel),
    );
    playerPool = VerticalFeedPlayerPool(
      maxSlots: DevicePerf.isLowEnd ? 1 : 3,
      perf: perf,
      prefetchPolicy: prefetchPolicy,
    );
  }

  final videos = <RcmdVideoItemAppModel>[].obs;
  final currentIndex = 0.obs;
  final ready = false.obs;

  /// 竖屏专用进度预览（不要用详情页单例的 videoShot，否则会串）
  LoadingState<VideoShotData>? feedVideoShot;
  String? feedVideoShotBvid;
  final feedSeekPreviewSec = 0.obs;
  final feedShowSeekPreview = false.obs;

  final loading = false.obs;
  final muted = false.obs;
  final error = RxnString();
  final videoError = RxnString();

  final liked = false.obs;
  final liking = false.obs;
  final coined = false.obs;
  final coining = false.obs;
  final faved = false.obs;
  final faving = false.obs;
  final disliked = false.obs;
  final followed = false.obs;
  final following = false.obs;

  /// 面板打开时锁定竖滑；切页时强制关闭，避免评论区闪现
  final panelOpen = false.obs;

  /// UP 主投稿列表从底部弹出时，视频也要像评论区一样抬到上方可见区域。
  final upSheetOpen = false.obs;

  /// 当前页是否处于沉浸模式。顶部常驻的弹幕输入栏据此隐藏。
  final immersive = false.obs;

  /// 下一次路由暂停由详情页跳转自行处理（边跳转边同步进度）。
  bool skipNextRoutePause = false;

  /// 顶部固定的「播放设置」按钮点击计数，当前页监听到后打开设置面板
  final settingsMenuRequest = 0.obs;

  void openSettingsMenu() {
    settingsMenuRequest.value++;
  }

  final Map<
      String,
      ({
        String videoUrl,
        String? audioUrl,
        int? timeLength,
        int? width,
        int? height,
      })> _urlCache = {};

  final likeCount = 0.obs;
  final replyCount = 0.obs;
  final coinCount = 0.obs;
  final favCount = 0.obs;
  final shareCount = 0.obs;

  final ownerFace = ''.obs;
  final ownerFans = 0.obs;
  final ownerName = ''.obs;
  final ownerMid = 0.obs;

  late final playMode = VerticalFeedPlayMode
      .values[(_readPlayModeIndex())
          .clamp(0, VerticalFeedPlayMode.values.length - 1)]
      .obs;

  static const _playModeKey = 'verticalFeedPlayMode';

  int _readPlayModeIndex() {
    try {
      return GStorage.setting.get(_playModeKey, defaultValue: 0) as int;
    } catch (_) {
      return 0;
    }
  }

  final Map<String, FeedVideoMeta> _metaCache = {};
  final Map<String, Future<void>> _introFutures = {};
  final Map<String, Future<void>> _relationFutures = {};
  final Map<int, Future<void>> _ownerFutures = {};
  final Map<String, Future<void>> _urlFutures = {};
  final Map<int, ({String face, int fans, String name})> _ownerCache = {};

  int? _defaultFavFolderId;

  @override
  final ScrollController scrollController = ScrollController();

  /// 详情页/弹幕等仍可能用到单例；竖屏画面与切页播放走 [playerPool]
  late final PlPlayerController player = PlPlayerController.getInstance();

  /// 方案B：最多 3 路 media_kit 预开池，消除每次 setDataSource 的卡顿
  /// 低配设备只用单路，避免多路解码器互相抢资源导致播放卡顿。
  late final VerticalFeedPlayerPool playerPool;
  late final VerticalFeedPerf perf;
  late final VerticalFeedPrefetchPolicy prefetchPolicy;

  VideoController? get videoController => playerPool.activeVideoController;

  int _freshIdx = 0;
  int _loadToken = 0;
  Future<void> _speedQueue = Future<void>.value();
  int _swipeHintIndex = -1;
  int? _pendingPageIndex;
  bool _disposed = false;
  bool _handlingCompletion = false;

  Worker? _audioPlayWorker;
  Worker? _audioBufferWorker;
  Worker? _perfBufferWorker;
  bool _audioServiceAttached = false;
  Future<void>? Function()? _savedOnPlay;
  Future<void>? Function()? _savedOnPause;
  Future<void>? Function(Duration position)? _savedOnSeek;
  void Function()? _savedOnSkipToNext;
  void Function()? _savedOnSkipToPrevious;
  bool Function()? _savedIsPlaying;

  bool get isLogin => Accounts.main.isLogin;

  RcmdVideoItemAppModel? get currentItem {
    if (currentIndex.value < 0 || currentIndex.value >= videos.length) {
      return null;
    }
    return videos[currentIndex.value];
  }

  /// 重新解析地址并重试当前视频，避免失败后一直停在加载状态。
  void retryCurrentVideo() {
    final item = currentItem;
    final bvid = item?.bvid;
    if (bvid != null && bvid.isNotEmpty) {
      _urlCache.remove(bvid);
    }
    videoError.value = null;
    unawaited(_retryCurrentVideo(bvid));
  }

  Future<void> _retryCurrentVideo(String? bvid) async {
    if (bvid != null && bvid.isNotEmpty) {
      await playerPool.recreateFailedSlot(bvid);
      if (_disposed || currentItem?.bvid != bvid) return;
    }
    if (_disposed) return;
    await playIndex(currentIndex.value);
  }

  void _refreshProtectedBvids() {
    final index = currentIndex.value;
    final bvids = <String>[];
    if (index >= 0 && index < videos.length) {
      final bvid = videos[index].bvid;
      if (bvid != null && bvid.isNotEmpty) bvids.add(bvid);
    }
    final next = index + 1;
    if (playerPool.effectiveMaxSlots > 1 &&
        next >= 0 &&
        next < videos.length) {
      final bvid = videos[next].bvid;
      if (bvid != null && bvid.isNotEmpty) bvids.add(bvid);
    }
    playerPool.setProtectedBvids(bvids);
  }

  void _failVideo(String? bvid, String message) {
    perf.noteSwitchFailed(bvid, message);
    videoError.value = message;
    ready.value = false;
    if (bvid != null && bvid.isNotEmpty) {
      _urlCache.remove(bvid);
    }
    unawaited(playerPool.pauseActiveForSwitch());
  }

  void _onPoolFirstFrame(String bvid, int positionMs) {
    if (_disposed || currentItem?.bvid != bvid) return;
    perf.noteFirstFrame(
      bvid: bvid,
      positionMs: positionMs,
      state: playerPool.perfSummary,
    );
  }

  String formatCount(num n) => NumUtils.numFormat(n);

  /// 从详情页带入的初始进度（毫秒）
  int? _initialProgressMs;

  // ===== UP 主投稿模式 =====
  int? _upMid;
  String _upName = '';
  String _upOwnerFace = '';
  int _upOwnerFans = 0;
  String _upStartBvid = '';
  RcmdVideoItemAppModel? _upStartItem;
  int _upTotal = 0;
  int? _upNext;
  String? _upLastAid;
  bool _upHasMore = true;
  bool _upInitialized = false;
  /// 从本页进入 UP 主投稿页时置位；返回时据此等新页退场后再恢复播放。
  bool pendingUpChildReturn = false;

  /// 左滑进入 UP 主投稿前的播放进度，返回本页时显式恢复，避免进度丢失。
  int? upReturnPositionMs;

  bool get isUpMode => _upMid != null;

  bool get upHasMore => _upHasMore;

  String get upDisplayName {
    if (_upName.isNotEmpty) return _upName;
    final name = currentItem?.owner?.name;
    if (name != null && name.isNotEmpty) return name;
    return ownerName.value;
  }

  int get upTotalCount {
    final total = _upTotal;
    return total > 0 ? total : videos.length;
  }

  FeedVideoMeta? get currentMeta {
    final bvid = currentItem?.bvid;
    if (bvid == null || bvid.isEmpty) return null;
    return _metaCache[bvid];
  }

  FeedVideoMeta metaForBvid(String? bvid) {
    final key = bvid ?? '';
    return _metaCache.putIfAbsent(key, () => FeedVideoMeta(bvid: key));
  }

  RcmdVideoItemAppModel? _itemForBvid(String bvid) {
    for (final item in videos) {
      if (item.bvid == bvid) return item;
    }
    return null;
  }

  /// 初始化并填入能从列表项/已有缓存直接拿到的元数据。
  ///
  /// 切换视频时优先调用它，让页面在首帧就能显示标题、作者等已有信息，
  /// 而不是先把所有字段清空再等网络回来。
  FeedVideoMeta _ensureMetaForItem(RcmdVideoItemAppModel item) {
    final meta = metaForBvid(item.bvid);
    var ownerChanged = false;
    final owner = item.owner;
    final name = owner.name;
    if (meta.ownerName.isEmpty && name != null && name.isNotEmpty) {
      meta.ownerName = name;
      ownerChanged = true;
    }
    final mid = owner.mid;
    if (meta.ownerMid <= 0 && mid != null && mid > 0) {
      meta.ownerMid = mid;
      ownerChanged = true;
    }
    if (isUpMode) {
      final upMid = _upMid;
      if (upMid != null && meta.ownerMid <= 0) {
        meta.ownerMid = upMid;
        ownerChanged = true;
      }
      if (meta.ownerName.isEmpty && _upName.isNotEmpty) {
        meta.ownerName = _upName;
        ownerChanged = true;
      }
      if (meta.ownerFace.isEmpty && _upOwnerFace.isNotEmpty) {
        meta.ownerFace = _upOwnerFace;
        ownerChanged = true;
      }
      if (meta.ownerFans <= 0 && _upOwnerFans > 0) {
        meta.ownerFans = _upOwnerFans;
        ownerChanged = true;
      }
    }

    final ownerId = meta.ownerMid;
    if (ownerId > 0) {
      final cached = _ownerCache[ownerId];
      if (cached != null) {
        if (meta.ownerFace.isEmpty && cached.face.isNotEmpty) {
          meta.ownerFace = cached.face;
          ownerChanged = true;
        }
        if (meta.ownerFans <= 0 && cached.fans > 0) {
          meta.ownerFans = cached.fans;
          ownerChanged = true;
        }
        if (meta.ownerName.isEmpty && cached.name.isNotEmpty) {
          meta.ownerName = cached.name;
          ownerChanged = true;
        }
        meta.ownerLoaded = true;
      }
    }
    if (ownerChanged) meta.touchOwner();
    return meta;
  }

  /// 把某个视频的元数据同步到全局"当前视频"状态。
  ///
  /// 页面自身直接订阅 [FeedVideoMeta]，这里只是为了兼容音视频通知栏、
  /// UP 主投稿面板等仍然按当前视频读取的组件。
  void _syncCurrentGlobals(FeedVideoMeta meta) {
    final bvid = currentItem?.bvid;
    if (bvid == null || bvid != meta.bvid) return;
    if (!identical(_metaCache[bvid], meta)) return;
    ownerName.value = meta.ownerName;
    ownerMid.value = meta.ownerMid;
    ownerFace.value = meta.ownerFace;
    ownerFans.value = meta.ownerFans;
    likeCount.value = meta.likeCount;
    replyCount.value = meta.replyCount;
    coinCount.value = meta.coinCount;
    favCount.value = meta.favCount;
    shareCount.value = meta.shareCount;
    liked.value = meta.liked;
    coined.value = meta.coined;
    faved.value = meta.faved;
    disliked.value = meta.disliked;
    followed.value = meta.followed;
  }

  void _clearMetaCache() {
    _metaCache.clear();
    _introFutures.clear();
    _relationFutures.clear();
    _ownerFutures.clear();
  }

  @override
  void onInit() {
    super.onInit();
    WidgetsBinding.instance.addObserver(this);
    perf.noteSessionStart(
      maxSlots: playerPool.maxSlots,
      lowEnd: DevicePerf.isLowEnd,
      network: prefetchPolicy.debugLabel,
    );
    player.isVertical = true;
    // 每次进入竖屏都以保存的弹幕开关为准，避免沿用其他页面遗留的临时状态
    player.enableShowDanmaku.value = Pref.enableShowDanmaku;
    // 完成事件改由播放器池驱动，避免依赖单例 setDataSource
    playerPool.onCompleted = () {
      if (!_disposed) unawaited(_handleCompleted());
    };
    playerPool.onFirstFrame = _onPoolFirstFrame;
    _perfBufferWorker = ever(
      playerPool.isBuffering,
      (buffering) => perf.noteBuffering(buffering == true),
    );
    _audioPlayWorker = ever(
      playerPool.isPlaying,
      (_) => _syncAudioPlayback(),
    );
    _audioBufferWorker = ever(
      playerPool.isBuffering,
      (_) => _syncAudioPlayback(),
    );
    attachAudioService();

    final args = Get.arguments;
    if (args is Map) {
      final upMidRaw = args['upMid'];
      final upMid = upMidRaw is int
          ? upMidRaw
          : (upMidRaw is num ? upMidRaw.toInt() : null);
      if (upMid != null && upMid > 0) {
        _upMid = upMid;
        final name = args['upName'];
        _upName = name is String ? name : '';
        final startItem = args['upStartItem'];
        if (startItem is RcmdVideoItemAppModel) {
          _upStartItem = startItem;
          _upStartBvid = startItem.bvid ?? '';
        }
        final upProgress = args['upProgress'];
        if (upProgress is int && upProgress > 0) {
          _initialProgressMs = upProgress;
        } else if (upProgress is num && upProgress > 0) {
          _initialProgressMs = upProgress.toInt();
        }
        final face = args['upOwnerFace'];
        final fans = args['upOwnerFans'];
        final faceStr = face is String ? face : '';
        final fansInt = fans is num ? fans.toInt() : 0;
        _upOwnerFace = faceStr;
        _upOwnerFans = fansInt;
        ownerMid.value = upMid;
        if (_upName.isNotEmpty) ownerName.value = _upName;
        if (faceStr.isNotEmpty) ownerFace.value = faceStr;
        if (fansInt > 0) ownerFans.value = fansInt;
        unawaited(loadMore());
        return;
      }

      final aid = args['aid'];
      final bvid = args['bvid'] as String?;
      final cid = args['cid'];
      final progress = args['progress'];
      if (progress is int && progress > 0) {
        _initialProgressMs = progress;
      } else if (progress is num && progress > 0) {
        _initialProgressMs = progress.toInt();
      }

      if (bvid != null &&
          bvid.isNotEmpty &&
          cid != null &&
          (cid is int || cid is num)) {
        final cidInt = cid is int ? cid : (cid as num).toInt();
        final aidInt = aid is int
            ? aid
            : (aid is num ? aid.toInt() : null);

        // 用当前详情页视频作为竖屏列表第一条
        final item = RcmdVideoItemAppModel.fromJson({
          'bvid': bvid,
          'title': args['title'] ?? '',
          'cover': args['cover'] ?? '',
          'param': '${aidInt ?? 0}',
          'card_goto': 'av',
          'player_args': {
            if (aidInt != null) 'aid': aidInt,
            'cid': cidInt,
            'duration': 0,
          },
          'args': {
            'up_name': args['ownerName'] ?? '',
            'up_id': args['ownerMid'] ?? 0,
          },
        });
        _ensureMetaForItem(item);
        videos.add(item);
        unawaited(playIndex(0));
        unawaited(loadMore());
        return;
      }
    }

    loadMore();
  }

  void setPlayMode(VerticalFeedPlayMode mode) {
    playMode.value = mode;
    try {
      GStorage.setting.put(_playModeKey, mode.index);
    } catch (_) {}
  }

  void closePanel() {
    if (panelOpen.value) panelOpen.value = false;
  }

  void _onPlayerStatus(PlayerStatus status) {
    if (status != PlayerStatus.completed || _disposed || _handlingCompletion) {
      return;
    }
    unawaited(_handleCompleted());
  }

  Future<void> _handleCompleted() async {
    if (_disposed || _handlingCompletion) return;
    _handlingCompletion = true;
    try {
      switch (playMode.value) {
        case VerticalFeedPlayMode.autoNext:
          await _playNextVideo();
        case VerticalFeedPlayMode.loopCurrent:
          // 竖屏实际播放走 playerPool，不能改单例 player 的进度。
          await playerPool.seek(Duration.zero);
          if (!_disposed) await playerPool.play();
        case VerticalFeedPlayMode.stop:
          await playerPool.pause();
      }
    } catch (_) {
    } finally {
      _handlingCompletion = false;
    }
  }

  Future<void> _playNextVideo() async {
    if (_disposed) return;
    final next = currentIndex.value + 1;
    if (next < videos.length) {
      onCompleted?.call(next);
      return;
    }
    await loadMore();
    if (_disposed) return;
    if (currentIndex.value + 1 < videos.length) {
      onCompleted?.call(currentIndex.value + 1);
    }
  }

  void Function(int)? onCompleted;

  @override
  Future<void> onRefresh() async {
    _pendingPageIndex = null;
    _clearMetaCache();
    if (_upMid != null) {
      videos.clear();
      currentIndex.value = 0;
      ready.value = false;
      error.value = null;
      _upInitialized = false;
      _upNext = null;
      _upLastAid = null;
      _upHasMore = true;
      _upTotal = 0;
      await loadMore();
      return;
    }
    videos.clear();
    currentIndex.value = 0;
    _freshIdx = 0;
    ready.value = false;
    error.value = null;
    await loadMore();
  }

  Future<void> loadMore() async {
    if (loading.value || _disposed) return;
    if (_upMid != null) {
      if (_upInitialized) {
        await _loadUpMore();
      } else {
        await _loadUpInitial();
      }
      return;
    }
    loading.value = true;
    error.value = null;
    try {
      final res = await VideoHttp.rcmdVideoListApp(freshIdx: _freshIdx);
      if (_disposed) return;
      if (res case Success(:final response)) {
        if (response.isNotEmpty) {
          final wasEmpty = videos.isEmpty;
          videos.addAll(response);
          for (final item in response) {
            _ensureMetaForItem(item);
          }
          _freshIdx += response.length;
          if (wasEmpty) unawaited(playIndex(0));
          unawaited(_prefetchMetaAround(currentIndex.value));
          _refreshProtectedBvids();
          if (!wasEmpty) {
            unawaited(_prepareAround(currentIndex.value, _loadToken));
          }
        }
      } else if (res case Error(:final errMsg)) {
        error.value = errMsg;
      }
    } catch (e) {
      if (!_disposed) error.value = e.toString();
    } finally {
      if (!_disposed) loading.value = false;
    }
  }

  RcmdVideoItemAppModel? _convertSpaceItem(SpaceArchiveItem item) {
    final bvid = item.bvid;
    int? aid = int.tryParse(item.param ?? '');
    if (aid == null) {
      if (bvid == null || bvid.isEmpty) return null;
      aid = IdUtils.bv2av(bvid);
    }
    final name = _upName.isNotEmpty ? _upName : (item.owner.name ?? '');
    final model = RcmdVideoItemAppModel.fromJson({
      'bvid': bvid,
      'title': item.title,
      'cover': item.cover,
      'param': '$aid',
      'card_goto': 'av',
      'player_args': {
        'aid': aid,
        'cid': item.cid,
        'duration': item.duration > 0 ? item.duration : 0,
      },
      'args': {
        'up_name': name,
        'up_id': _upMid ?? 0,
      },
    });
    model.stat = item.stat;
    return model;
  }

  Future<void> _loadUpInitial() async {
    final mid = _upMid;
    if (mid == null) return;
    loading.value = true;
    error.value = null;
    try {
      final items = <RcmdVideoItemAppModel>[];
      final seen = <String>{};
      var foundIndex = -1;
      var total = 0;
      int? next;
      String? lastAid;
      var hasMore = true;
      var pages = 0;
      const maxLocatePages = 10;
      while (pages < maxLocatePages) {
        final res = await MemberHttp.spaceArchive(
          type: ContributeType.video,
          mid: mid,
          aid: lastAid,
          order: ArchiveOrderTypeApp.pubdate,
          next: next,
        );
        if (_disposed) return;
        if (res case Success(:final response)) {
          final pageItems = response.item ?? const <SpaceArchiveItem>[];
          total = response.count ?? total;
          for (final e in pageItems) {
            final converted = _convertSpaceItem(e);
            final bvid = converted?.bvid;
            if (converted == null || bvid == null || bvid.isEmpty) continue;
            if (seen.add(bvid)) {
              items.add(converted);
            }
          }
          if (foundIndex < 0 && _upStartBvid.isNotEmpty) {
            final idx = items.indexWhere((e) => e.bvid == _upStartBvid);
            if (idx >= 0) foundIndex = idx;
          }
          lastAid = pageItems.isNotEmpty ? pageItems.last.param : lastAid;
          next = response.next;
          hasMore = response.hasNext != false && pageItems.isNotEmpty;
          pages++;
          if (foundIndex >= 0 || !hasMore) break;
        } else if (res case Error(:final errMsg)) {
          error.value = errMsg ?? '加载UP主投稿失败';
          return;
        } else {
          break;
        }
      }
      if (foundIndex < 0 && _upStartItem != null) {
        final start = _upStartItem!;
        final bvid = start.bvid;
        if (bvid != null && bvid.isNotEmpty && seen.add(bvid)) {
          items.insert(0, start);
          foundIndex = 0;
        }
      }
      if (items.isEmpty) {
        error.value = '该UP主暂无投稿';
        return;
      }
      if (foundIndex < 0) foundIndex = 0;
      _upTotal = total > 0 ? total : items.length;
      _upNext = next;
      _upLastAid = lastAid;
      _upHasMore = hasMore;
      _upInitialized = true;
      final startProgressMs = _initialProgressMs;
      currentIndex.value = foundIndex;
      videos.addAll(items);
      for (final item in items) {
        _ensureMetaForItem(item);
      }
      unawaited(_prefetchMetaAround(foundIndex));
      unawaited(_startUpVideo(foundIndex, startProgressMs));
    } catch (e) {
      if (!_disposed) error.value = e.toString();
    } finally {
      if (!_disposed) loading.value = false;
    }
  }

  /// UP 模式首条就是当前正在看的视频。激活后若发现进度没有接上
  /// （例如连续 playIndex 竞争导致初始 seek 未生效），补一次精确 seek。
  Future<void> _startUpVideo(int index, int? progressMs) async {
    await playIndex(index);
    if (_disposed || currentIndex.value != index) return;
    final bvid = index < videos.length ? videos[index].bvid : null;
    if (bvid == null || playerPool.activeBvid.value != bvid) return;
    final target = progressMs ?? 0;
    if (target <= 0) return;
    final actual = playerPool.activePosition.inMilliseconds;
    if (actual + 1000 < target) {
      await playerPool.seek(Duration(milliseconds: target));
    }
  }

  Future<void> _loadUpMore() async {
    final mid = _upMid;
    if (mid == null || !_upHasMore) return;
    loading.value = true;
    error.value = null;
    try {
      final res = await MemberHttp.spaceArchive(
        type: ContributeType.video,
        mid: mid,
        aid: _upLastAid,
        order: ArchiveOrderTypeApp.pubdate,
        next: _upNext,
      );
      if (_disposed) return;
      if (res case Success(:final response)) {
        final pageItems = response.item ?? const <SpaceArchiveItem>[];
        final existing = <String>{
          for (final e in videos)
            if (e.bvid != null) e.bvid!,
        };
        var added = 0;
        for (final e in pageItems) {
          final converted = _convertSpaceItem(e);
          final bvid = converted?.bvid;
          if (converted == null || bvid == null || bvid.isEmpty) continue;
          if (existing.add(bvid)) {
            videos.add(converted);
            _ensureMetaForItem(converted);
            added++;
          }
        }
        _upTotal = response.count ?? _upTotal;
        _upLastAid = pageItems.isNotEmpty ? pageItems.last.param : _upLastAid;
        _upNext = response.next;
        _upHasMore =
            response.hasNext != false && pageItems.isNotEmpty && added > 0;
        if (added > 0) {
          unawaited(_prefetchMetaAround(currentIndex.value));
          _refreshProtectedBvids();
          unawaited(_prepareAround(currentIndex.value, _loadToken));
        }
      } else if (res case Error(:final errMsg)) {
        error.value = errMsg ?? '加载UP主投稿失败';
      }
    } catch (e) {
      if (!_disposed) error.value = e.toString();
    } finally {
      if (!_disposed) loading.value = false;
    }
  }

  /// PageView 翻页入口只做埋点；播放器真正启动延后到滚动结束。
  void onPageChanged(int index) {
    if (_disposed || index < 0 || index >= videos.length) return;
    _pendingPageIndex = index;
    perf.notePageChange(index);
  }

  Future<void> playIndex(int index) async {
    if (_disposed || index < 0 || index >= videos.length) return;
    _pendingPageIndex = null;

    final requestBvid = videos[index].bvid;
    perf.noteSwitchRequest(
      index: index,
      bvid: requestBvid,
      preloaded: requestBvid != null &&
          playerPool.controllerFor(requestBvid) != null,
      buffering: playerPool.isBuffering.value,
    );

    closePanel();
    _swipeHintIndex = -1;

    currentIndex.value = index;
    // 切条立刻清掉旧进度展示，防止串到上一条/详情页
    if (playerPool.activeBvid.value != videos[index].bvid) {
      playerPool.positionSec.value = 0;
      // duration 等 activate 后写入；先置 0 避免显示错误片长
      final cachedTl = _urlCache[videos[index].bvid]?.timeLength;
      if (cachedTl != null && cachedTl > 0) {
        playerPool.durationSec.value = (cachedTl / 1000).round();
      } else {
        playerPool.durationSec.value = 0;
      }
    }
    clearFeedSeekPreview();
    liking.value = false;
    coining.value = false;
    faving.value = false;
    following.value = false;

    final token = ++_loadToken;
    final item = videos[index];
    final bvid = item.bvid;
    final cid = item.cid;
    // 快速切页时取消旧 activate，并保护当前页和下一页不被后台预开淘汰。
    playerPool.cancelPendingActivation();
    _refreshProtectedBvids();
    playerPool.cancelPendingPrepares();
    videoError.value = null;

    // 只有本页已有画面且地址缓存仍在时才保持 ready，避免沿用上一条视频的 ready 状态。
    final hasPrepared = bvid != null &&
        _urlCache.containsKey(bvid) &&
        playerPool.controllerFor(bvid) != null;
    ready.value = hasPrepared;

    // 直接绑定已缓存/预取的元数据，避免先清空再异步填回造成闪烁。
    final meta = _ensureMetaForItem(item);
    _syncCurrentGlobals(meta);
    // 当前视频元数据和下一条的元数据都尽早开始取，切页时直接绑定缓存。
    unawaited(_prefetchMeta(item));
    unawaited(_prefetchMetaAround(index));

    if (bvid == null || cid == null) {
      _failVideo(bvid, '该视频缺少播放信息');
      return;
    }

    try {
      String? videoUrl;
      String? audioUrl;
      int? timeLength;
      int? vw;
      int? vh;

      final cached = _urlCache[bvid];
      if (cached != null) {
        videoUrl = cached.videoUrl;
        audioUrl = cached.audioUrl;
        timeLength = cached.timeLength;
        vw = cached.width;
        vh = cached.height;
      } else {
        final res = await VideoHttp.videoUrl(
          avid: item.aid,
          bvid: bvid,
          cid: cid,
          qn: Pref.defaultVideoQa,
          tryLook: !Accounts.get(AccountType.video).isLogin && Pref.p1080,
          videoType: VideoType.ugc,
        );

        if (_disposed || token != _loadToken) return;

        if (res case Success(:final response)) {
          final dash = response.dash;
          final video =
              dash?.video?.isNotEmpty == true ? dash!.video!.first : null;
          final audio =
              dash?.audio?.isNotEmpty == true ? dash!.audio!.first : null;

          if (video == null) {
            _failVideo(bvid, '该视频没有可用的视频流');
            return;
          }

          videoUrl = VideoUtils.getCdnUrl(video.playUrls);
          audioUrl = audio == null
              ? null
              : VideoUtils.getCdnUrl(audio.playUrls, isAudio: true);
          timeLength = response.timeLength;
          vw = video.width;
          vh = video.height;
          if (videoUrl != null && videoUrl.isNotEmpty) {
            _urlCache[bvid] = (
              videoUrl: videoUrl,
              audioUrl: audioUrl,
              timeLength: timeLength,
              width: vw,
              height: vh,
            );
          }
        } else if (res case Error(:final errMsg)) {
          _failVideo(bvid, errMsg ?? '视频地址获取失败');
          return;
        }
      }

      if (_disposed || token != _loadToken) return;

      if (videoUrl == null || videoUrl.isEmpty) {
        _failVideo(bvid, '视频地址获取失败');
        return;
      }

      // 相邻视频的 URL 提前预取，后续准备播放器时不必再等接口。
      unawaited(_prefetchAround(index));

      // 详情页带入的进度只在第一次切入时使用
      final seekMs = _initialProgressMs;
      _initialProgressMs = null;

      // ===== 方案B：用播放器池 activate，已预开的条目不再 setDataSource =====
      final activateSw = Stopwatch()..start();
      perf.noteActivateStart(
        index,
        bvid,
        state: playerPool.perfSummary,
      );
      final ok = await playerPool.activate(
        bvid,
        videoUrl: videoUrl,
        audioUrl: audioUrl,
        width: vw,
        height: vh,
        durationMs: timeLength,
        seekTo: seekMs != null && seekMs > 0
            ? Duration(milliseconds: seekMs)
            : null,
        muted: muted.value,
        isValid: () => !_disposed && token == _loadToken,
      );
      perf.noteActivateEnd(
        index,
        bvid,
        ok: ok,
        elapsedMs: activateSw.elapsedMilliseconds,
        state: playerPool.perfSummary,
      );

      if (_disposed || token != _loadToken) return;

      if (!ok) {
        _failVideo(bvid, '播放器打开失败');
        return;
      }

      // 详情页/设置里选过的速度要落到竖屏播放池，否则新激活的播放器会回到 1.0×，
      // 长按倍速前的基准速度也会和界面显示不一致。
      final currentSpeed = player.playbackSpeed;
      if (currentSpeed > 0) {
        await playerPool.setSpeed(currentSpeed);
      }
      if (_disposed || token != _loadToken) return;

      // 强制用本片 timelength，避免仍显示上一条 / 详情页时长
      if (timeLength != null && timeLength > 0) {
        playerPool.durationSec.value = (timeLength / 1000).round();
      }
      clearFeedSeekPreview();
      videoError.value = null;
      ready.value = true;
      _syncAudioMedia();
      _syncAudioPlayback();

      perf.notePlaybackStart(
        index: index,
        bvid: bvid,
      );
      unawaited(_watchPlaybackStart(token, bvid));
      // 同步预开相邻，并回收远离的槽
      unawaited(_prepareAround(index, token));
    } catch (e) {
      if (!_disposed && token == _loadToken) {
        _failVideo(bvid, e.toString());
      }
    }
  }

  /// 滚动完全停止（PageView 的 ScrollEndNotification）。
  /// 只有最终停留页进入播放器激活，中间翻过的页不启动解码/播放。
  void onScrollSettled(int index) {
    if (_disposed) return;
    final pending = _pendingPageIndex;
    _pendingPageIndex = null;
    if (pending == null) return;
    final target =
        index >= 0 && index < videos.length ? index : pending;
    if (target < 0 || target >= videos.length) return;
    final bvid = videos[target].bvid;
    if (currentIndex.value == target &&
        bvid != null &&
        playerPool.activeBvid.value == bvid) {
      return;
    }
    unawaited(playIndex(target));
  }

  Future<void> _watchPlaybackStart(int token, String bvid) async {
    await Future<void>.delayed(const Duration(seconds: 10));
    if (_disposed || token != _loadToken || currentItem?.bvid != bvid) return;
    final pool = playerPool;
    if (pool.activeBvid.value != bvid) return;
    if (videoError.value != null || !ready.value) return;
    if (pool.activePosition > Duration.zero || pool.positionSec.value > 0) {
      return;
    }
    // 用户主动暂停在开头时不误报。
    if (!pool.isPlaying.value) return;
    _failVideo(bvid, '视频长时间未开始播放，请重试');
  }

  /// 预开相邻视频的解码器（真正的缓冲，不只是 URL）
  ///
  /// 池只有 maxSlots 路，预开目标多了会互相踢掉刚 open 好的槽，
  /// 切条时又得重新 open + 重建纹理，所以按池容量来选邻居。
  Future<void> _prepareAround(int index, int token) async {
    // 低配设备单路播放，不预开相邻视频（每多一路就会多一个解码器）
    if (playerPool.effectiveMaxSlots <= 1) return;
    if (!prefetchPolicy.allowPreload) return;
    bool stale() =>
        _disposed || token != _loadToken || currentIndex.value != index;
    if (stale()) return;
    final current = videos[index].bvid;
    final keep = <String>{
      if (current != null && current.isNotEmpty) current,
    };

    // 当前页左右相邻各预开一路；N±2 只做元数据预取。
    final targets = <int>[
      if (index + 1 < videos.length) index + 1,
      if (index - 1 >= 0) index - 1,
    ];
    final prevIndex = index - 1;
    if (prevIndex >= 0) {
      final prevBvid = videos[prevIndex].bvid;
      if (prevBvid != null && prevBvid.isNotEmpty) {
        keep.add(prevBvid);
      }
    }

    // 先把所有要保留的 bvid 放进 keep，避免准备第一条时把下一条误淘汰。
    final items = <RcmdVideoItemAppModel>[];
    for (final i in targets) {
      if (i < 0 || i >= videos.length) continue;
      final item = videos[i];
      final bvid = item.bvid;
      if (bvid == null || bvid.isEmpty) continue;
      keep.add(bvid);
      items.add(item);
    }

    final pending = <Future<void>>[];
    for (final item in items) {
      if (stale()) return;
      final bvid = item.bvid;
      if (bvid == null || bvid.isEmpty) continue;
      // 先确保 URL 在缓存
      await _prefetchItem(item);
      if (stale()) return;
      final cached = _urlCache[bvid];
      if (cached == null) continue;
      pending.add(playerPool.prepare(
        bvid: bvid,
        videoUrl: cached.videoUrl,
        audioUrl: cached.audioUrl,
        width: cached.width,
        height: cached.height,
        durationMs: cached.timeLength,
        keep: keep,
      ));
    }
    if (pending.isNotEmpty) {
      await Future.wait(pending);
    }
    if (!stale()) {
      await playerPool.evictExcept(keep);
    }
  }

  /// 视图在滚动超过当前页约 20% 时调用：提前准备目标页。
  /// 不再静音预播，避免当前视频播放时同时解码下一条，造成切页抖动。
  void onPageScrollHint(int index) {
    if (_disposed || index < 0 || index >= videos.length) return;
    if (index != currentIndex.value) {
      final hintItem = videos[index];
      if (hintItem.bvid?.isNotEmpty == true) {
        unawaited(_prefetchMeta(hintItem));
      }
    }
    if (playerPool.effectiveMaxSlots <= 1) return;
    if (!prefetchPolicy.allowPreload) return;
    if (index == currentIndex.value) {
      cancelScrollHint();
      return;
    }
    if ((index - currentIndex.value).abs() > 1) return;
    if (_swipeHintIndex == index) return;
    _swipeHintIndex = index;
    final item = videos[index];
    final bvid = item.bvid;
    if (bvid == null || bvid.isEmpty) return;

    final slot = playerPool.slotFor(bvid);
    if (slot != null && slot.isReady) {
      return;
    }
    unawaited(_prepareHint(index));
  }

  Future<void> _prepareHint(int index) async {
    if (_disposed || index < 0 || index >= videos.length) return;
    final item = videos[index];
    final bvid = item.bvid;
    if (bvid == null || bvid.isEmpty) return;
    await _prefetchItem(item);
    if (_disposed || _swipeHintIndex != index) return;
    final cached = _urlCache[bvid];
    if (cached == null) return;
    final currentBvid = currentItem?.bvid;
    await playerPool.prepare(
      bvid: bvid,
      videoUrl: cached.videoUrl,
      audioUrl: cached.audioUrl,
      width: cached.width,
      height: cached.height,
      durationMs: cached.timeLength,
      keep: {
        if (currentBvid != null && currentBvid.isNotEmpty) currentBvid,
        bvid,
      },
    );
  }

  /// 滑动取消/回到当前页。
  void cancelScrollHint() {
    _swipeHintIndex = -1;
  }

  Future<void> _ensureRelation(String bvid) {
    final meta = _metaCache[bvid] ?? metaForBvid(bvid);
    if (meta.relationLoaded) return Future.value();
    final existing = _relationFutures[bvid];
    if (existing != null) return existing;
    final future = _fetchRelation(bvid, meta);
    _relationFutures[bvid] = future;
    unawaited(future.whenComplete(() {
      if (identical(_relationFutures[bvid], future)) {
        _relationFutures.remove(bvid);
      }
    }));
    return future;
  }

  Future<void> _fetchRelation(String bvid, FeedVideoMeta meta) async {
    try {
      final res = await VideoHttp.videoRelation(bvid: bvid);
      if (_disposed || !identical(_metaCache[bvid], meta)) return;
      if (res case Success(:final response)) {
        final liked = response.like ?? false;
        final coined = (response.coin ?? 0) > 0;
        final faved = response.favorite ?? false;
        final disliked = response.dislike ?? false;
        final followed = response.attention ?? false;
        final statsChanged = meta.liked != liked ||
            meta.coined != coined ||
            meta.faved != faved ||
            meta.disliked != disliked;
        final followChanged = meta.followed != followed;
        meta.liked = liked;
        meta.coined = coined;
        meta.faved = faved;
        meta.disliked = disliked;
        meta.followed = followed;
        meta.relationLoaded = true;
        if (statsChanged) meta.touchStats();
        if (followChanged) meta.touchFollow();
        _syncCurrentGlobals(meta);
      }
    } catch (_) {}
  }

  Future<void> _ensureIntro(
    String bvid, {
    RcmdVideoItemAppModel? item,
  }) {
    final meta = _metaCache[bvid] ?? metaForBvid(bvid);
    if (meta.introLoaded) return Future.value();
    final existing = _introFutures[bvid];
    if (existing != null) return existing;
    final future = _fetchIntro(bvid, meta, item);
    _introFutures[bvid] = future;
    unawaited(future.whenComplete(() {
      if (identical(_introFutures[bvid], future)) {
        _introFutures.remove(bvid);
      }
    }));
    return future;
  }

  Future<void> _fetchIntro(
    String bvid,
    FeedVideoMeta meta,
    RcmdVideoItemAppModel? item,
  ) async {
    try {
      final res = await VideoHttp.videoIntro(bvid: bvid);
      if (_disposed || !identical(_metaCache[bvid], meta)) return;
      if (res case Success(:final response)) {
        final current = item ?? _itemForBvid(bvid);
        final pic = response.pic;
        if (pic != null &&
            pic.isNotEmpty &&
            current != null &&
            (current.cover == null || current.cover!.isEmpty)) {
          current.cover = pic;
          if (currentItem?.bvid == bvid) {
            _syncAudioMedia();
          }
        }
        var statsChanged = false;
        final s = response.stat;
        if (s != null) {
          final like = (s.like ?? 0).toInt();
          final reply = (s.reply ?? 0).toInt();
          final coin = (s.coin ?? 0).toInt();
          final fav = (s.favorite ?? 0).toInt();
          final share = (s.share ?? 0).toInt();
          if (meta.likeCount != like ||
              meta.replyCount != reply ||
              meta.coinCount != coin ||
              meta.favCount != fav ||
              meta.shareCount != share) {
            statsChanged = true;
          }
          meta.likeCount = like;
          meta.replyCount = reply;
          meta.coinCount = coin;
          meta.favCount = fav;
          meta.shareCount = share;
        }
        var ownerChanged = false;
        final owner = response.owner;
        final name = owner?.name;
        if (name != null && name.isNotEmpty) {
          if (meta.ownerName != name) {
            meta.ownerName = name;
            ownerChanged = true;
          }
          if (current != null) {
            current.owner.name = name;
          }
        }
        final mid = owner?.mid;
        if (mid != null && mid > 0) {
          if (meta.ownerMid != mid) {
            meta.ownerMid = mid;
            ownerChanged = true;
          }
          if (current != null) {
            current.owner.mid = mid;
          }
        }
        meta.introLoaded = true;
        if (statsChanged) meta.touchStats();
        if (ownerChanged) meta.touchOwner();
        _syncCurrentGlobals(meta);
        if (currentItem?.bvid == bvid) {
          _syncAudioMedia();
        }
        final ownerId = mid ?? meta.ownerMid;
        if (ownerId > 0) {
          unawaited(_ensureOwnerInfo(ownerId));
        }
      }
    } catch (_) {}
  }

  /// 刚进入竖屏时 UP 主信息可能还没回来（首页竖屏卡片、详情页跳转等场景），
  /// 左滑前兜底补拉一次视频简介，避免直接提示“无法获取UP主信息”。
  Future<int> resolveOwnerMid() async {
    final item = currentItem;
    final bvid = item?.bvid;
    if (item == null || bvid == null || bvid.isEmpty) return 0;
    final meta = _ensureMetaForItem(item);
    if (meta.ownerMid > 0) return meta.ownerMid;
    await _ensureIntro(bvid, item: item);
    return meta.ownerMid;
  }

  Future<void> _ensureOwnerInfo(int? mid) {
    final id = mid ?? 0;
    if (id <= 0) return Future.value();
    final cached = _ownerCache[id];
    if (cached != null) {
      _applyOwnerToMetas(id, cached.face, cached.fans, cached.name);
      return Future.value();
    }
    final existing = _ownerFutures[id];
    if (existing != null) return existing;
    final future = _fetchOwnerInfo(id);
    _ownerFutures[id] = future;
    unawaited(future.whenComplete(() {
      if (identical(_ownerFutures[id], future)) {
        _ownerFutures.remove(id);
      }
    }));
    return future;
  }

  Future<void> _fetchOwnerInfo(int mid) async {
    try {
      final res = await MemberHttp.memberCardInfo(mid: mid);
      if (_disposed) return;
      if (res case Success(:final response)) {
        final face = response.card?.face ?? '';
        final fans = response.follower ?? 0;
        final name = response.card?.name ?? '';
        _ownerCache[mid] = (face: face, fans: fans, name: name);
        _applyOwnerToMetas(mid, face, fans, name);
      }
    } catch (_) {}
  }

  void _applyOwnerToMetas(int mid, String face, int fans, String name) {
    for (final meta in _metaCache.values) {
      if (meta.ownerMid != mid) continue;
      meta.applyOwnerCard(face: face, fans: fans, name: name);
      _syncCurrentGlobals(meta);
    }
  }

  Future<void> toggleFollow() async {
    if (following.value) return;
    if (!isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }
    final item = currentItem;
    if (item == null) return;
    final meta = _ensureMetaForItem(item);
    final mid = meta.ownerMid;
    if (mid <= 0) return;
    following.value = true;
    try {
      final isFollow = meta.followed;
      final res = await VideoHttp.relationMod(
        mid: mid,
        act: isFollow ? 2 : 1,
        reSrc: 11,
      );
      if (_disposed) return;
      if (res case Success()) {
        meta.followed = !isFollow;
        meta.touchFollow();
        _syncCurrentGlobals(meta);
        SmartDialog.showToast(isFollow ? '已取消关注' : '关注成功');
      } else if (res case Error(:final errMsg)) {
        SmartDialog.showToast(errMsg ?? '操作失败');
      }
    } catch (e) {
      SmartDialog.showToast(e.toString());
    } finally {
      if (!_disposed) following.value = false;
    }
  }

  Future<void> toggleDislike() async {
    if (!isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }
    final item = currentItem;
    final bvid = item?.bvid;
    if (item == null || bvid == null || bvid.isEmpty) return;
    final meta = _ensureMetaForItem(item);
    try {
      final newVal = !meta.disliked;
      final res = await VideoHttp.dislikeVideo(bvid: bvid, type: newVal);
      if (_disposed) return;
      if (res case Success()) {
        meta.disliked = newVal;
        if (newVal && meta.liked) {
          meta.liked = false;
          if (meta.likeCount > 0) meta.likeCount -= 1;
        }
        meta.touchStats();
        _syncCurrentGlobals(meta);
        SmartDialog.showToast(newVal ? '点踩成功' : '取消点踩');
      } else if (res case Error(:final errMsg)) {
        SmartDialog.showToast(errMsg ?? '操作失败');
      }
    } catch (e) {
      SmartDialog.showToast(e.toString());
    }
  }

  Future<void> _prefetchAround(int index) async {
    if (!prefetchPolicy.allowPreload ||
        playerPool.effectiveMaxSlots <= 1) {
      return;
    }
    final targets = <int>{
      for (final i in [index - 1, index + 1])
        if (i >= 0 && i < videos.length) i,
    };
    for (final i in targets) {
      unawaited(_prefetchItem(videos[i]));
    }
  }

  /// 并行预取相邻视频的元数据与作者信息，避免某一条的作者卡请求
  /// 阻塞后续条目，保证连续切页前都有数据。
  Future<void> _prefetchMetaAround(int index) async {
    final targets = <int>[
      if (index + 1 < videos.length) index + 1,
      if (index + 2 < videos.length) index + 2,
      if (index - 1 >= 0) index - 1,
      if (index - 2 >= 0) index - 2,
    ];
    if (targets.isEmpty) return;
    await Future.wait([
      for (final i in targets) _prefetchMeta(videos[i]),
    ]);
  }

  Future<void> _prefetchMeta(RcmdVideoItemAppModel item) async {
    if (_disposed) return;
    final bvid = item.bvid;
    if (bvid == null || bvid.isEmpty) return;
    final meta = _ensureMetaForItem(item);
    final mid = meta.ownerMid;
    await Future.wait([
      _ensureIntro(bvid, item: item),
      _ensureRelation(bvid),
      if (mid > 0) _ensureOwnerInfo(mid),
    ]);
    final ownerId = meta.ownerMid;
    if (ownerId > 0) {
      await _ensureOwnerInfo(ownerId);
    }
  }

  Future<void> _prefetchItem(RcmdVideoItemAppModel item) {
    final bvid = item.bvid;
    final cid = item.cid;
    if (bvid == null || cid == null) return Future.value();
    if (_urlCache.containsKey(bvid)) return Future.value();
    final existing = _urlFutures[bvid];
    if (existing != null) return existing;
    final future = _fetchItemUrl(item, bvid, cid);
    _urlFutures[bvid] = future;
    unawaited(future.whenComplete(() {
      if (identical(_urlFutures[bvid], future)) {
        _urlFutures.remove(bvid);
      }
    }));
    return future;
  }

  Future<void> _fetchItemUrl(
    RcmdVideoItemAppModel item,
    String bvid,
    int cid,
  ) async {
    try {
      final res = await VideoHttp.videoUrl(
        avid: item.aid,
        bvid: bvid,
        cid: cid,
        qn: Pref.defaultVideoQa,
        tryLook: !Accounts.get(AccountType.video).isLogin && Pref.p1080,
        videoType: VideoType.ugc,
      );
      if (res case Success(:final response)) {
        final dash = response.dash;
        final video =
            dash?.video?.isNotEmpty == true ? dash!.video!.first : null;
        final audio =
            dash?.audio?.isNotEmpty == true ? dash!.audio!.first : null;
        if (video == null) return;
        final videoUrl = VideoUtils.getCdnUrl(video.playUrls);
        if (videoUrl == null || videoUrl.isEmpty) return;
        final audioUrl = audio == null
            ? null
            : VideoUtils.getCdnUrl(audio.playUrls, isAudio: true);
        _urlCache[bvid] = (
          videoUrl: videoUrl,
          audioUrl: audioUrl,
          timeLength: response.timeLength,
          width: video.width,
          height: video.height,
        );
      }
    } catch (_) {}
  }

  Future<void> toggleLike() async {
    if (liking.value) return;
    if (!isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }
    final item = currentItem;
    final bvid = item?.bvid;
    if (item == null || bvid == null || bvid.isEmpty) {
      SmartDialog.showToast('无法获取视频信息');
      return;
    }
    final meta = _ensureMetaForItem(item);

    liking.value = true;
    try {
      final newVal = !meta.liked;
      final res = await VideoHttp.likeVideo(bvid: bvid, type: newVal);
      if (_disposed) return;
      if (res case Success(:final response)) {
        meta.liked = newVal;
        meta.likeCount += newVal ? 1 : -1;
        if (meta.likeCount < 0) meta.likeCount = 0;
        meta.touchStats();
        _syncCurrentGlobals(meta);
        SmartDialog.showToast(
          newVal ? (response.isNotEmpty ? response : '点赞成功') : '取消赞',
        );
      } else if (res case Error(:final errMsg)) {
        SmartDialog.showToast(errMsg ?? '操作失败');
      }
    } catch (e) {
      SmartDialog.showToast(e.toString());
    } finally {
      if (!_disposed) liking.value = false;
    }
  }

  Future<void> coin(int multiply, {bool alsoLike = false}) async {
    if (coining.value) return;
    if (!isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }
    final item = currentItem;
    final bvid = item?.bvid;
    if (item == null || bvid == null || bvid.isEmpty) {
      SmartDialog.showToast('无法获取视频信息');
      return;
    }
    final meta = _ensureMetaForItem(item);
    if (meta.coined) {
      SmartDialog.showToast('已经投过币了');
      return;
    }

    coining.value = true;
    try {
      final res = await VideoHttp.coinVideo(
        bvid: bvid,
        multiply: multiply,
        selectLike: alsoLike ? 1 : 0,
      );
      if (_disposed) return;
      if (res case Success()) {
        meta.coined = true;
        meta.coinCount += multiply;
        if (alsoLike && !meta.liked) {
          meta.liked = true;
          meta.likeCount += 1;
        }
        meta.touchStats();
        _syncCurrentGlobals(meta);
        SmartDialog.showToast('投币成功');
      } else if (res case Error(:final errMsg)) {
        SmartDialog.showToast(errMsg ?? '投币失败');
      }
    } catch (e) {
      SmartDialog.showToast(e.toString());
    } finally {
      if (!_disposed) coining.value = false;
    }
  }

  Future<void> toggleFav() async {
    if (faving.value) return;
    if (!isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }
    final item = currentItem;
    final aid = item?.aid;
    if (item == null || aid == null) {
      SmartDialog.showToast('无法获取视频信息');
      return;
    }
    final meta = _ensureMetaForItem(item);

    faving.value = true;
    SmartDialog.showLoading(msg: '请求中');
    try {
      final hasFav = meta.faved;
      if (hasFav) {
        final res = await FavHttp.unfavAll(rid: aid, type: 2);
        SmartDialog.dismiss();
        if (res case Success()) {
          meta.faved = false;
          if (meta.favCount > 0) meta.favCount -= 1;
          meta.touchStats();
          _syncCurrentGlobals(meta);
          SmartDialog.showToast('取消收藏成功');
        } else if (res case Error(:final errMsg)) {
          SmartDialog.showToast(errMsg ?? '取消收藏失败');
        }
      } else {
        final folderId = await _ensureDefaultFavFolder();
        if (folderId == null) {
          SmartDialog.dismiss();
          SmartDialog.showToast('获取收藏夹失败');
          return;
        }
        final res = await FavHttp.favVideo(
          resources: '$aid:2',
          addIds: folderId.toString(),
        );
        SmartDialog.dismiss();
        if (res case Success()) {
          meta.faved = true;
          meta.favCount += 1;
          meta.touchStats();
          _syncCurrentGlobals(meta);
          SmartDialog.showToast('收藏成功');
        } else if (res case Error(:final errMsg)) {
          SmartDialog.showToast(errMsg ?? '收藏失败');
        }
      }
    } catch (e) {
      SmartDialog.dismiss();
      SmartDialog.showToast(e.toString());
    } finally {
      if (!_disposed) faving.value = false;
    }
  }

  Future<int?> _ensureDefaultFavFolder() async {
    if (_defaultFavFolderId != null) return _defaultFavFolderId;
    final mid = Accounts.main.mid;
    if (mid == 0) return null;
    final res = await FavHttp.userfavFolder(pn: 1, ps: 10, mid: mid);
    if (res case Success(:final response)) {
      final list = response.list;
      if (list != null && list.isNotEmpty) {
        _defaultFavFolderId = list.first.id;
        return _defaultFavFolderId;
      }
    }
    return null;
  }

  Future<void> toggleMute() async {
    muted.toggle();
    await playerPool.setMuted(muted.value);
  }


  /// 当前视频时长（秒）：只用池、当前竖屏条目和 URL 缓存，
  /// 绝不用详情页单例 duration。
  int currentDurationSec() {
    final poolD = playerPool.durationSec.value;
    if (poolD > 0) return poolD;
    final bvid = currentItem?.bvid;
    if (bvid != null) {
      final cached = _urlCache[bvid];
      final tl = cached?.timeLength;
      if (tl != null && tl > 0) {
        return (tl / 1000).round();
      }
    }
    final slotD = playerPool.activeSlot?.durationMs;
    if (slotD != null && slotD > 0) {
      return (slotD / 1000).round();
    }
    // 播放地址响应偶尔没有 timelength；竖屏条目自带 duration（秒），
    // 用它兜底可避免片长未知时被 loading 条件误判成还在加载。
    final itemD = currentItem?.duration;
    if (itemD != null && itemD > 0) return itemD;
    return 0;
  }

  int currentPositionSec() => playerPool.positionSec.value;

  void clearFeedSeekPreview() {
    feedVideoShot = null;
    feedVideoShotBvid = null;
    feedShowSeekPreview.value = false;
    feedSeekPreviewSec.value = 0;
  }

  Future<void> loadFeedVideoShot() async {
    final item = currentItem;
    final bvid = item?.bvid;
    final cid = item?.cid;
    if (bvid == null || bvid.isEmpty || cid == null || cid <= 0) return;
    if (feedVideoShotBvid == bvid && feedVideoShot is Success<VideoShotData>) {
      return;
    }
    feedVideoShotBvid = bvid;
    feedVideoShot = LoadingState.loading();
    try {
      final shot = await VideoHttp.videoshot(bvid: bvid, cid: cid);
      if (currentItem?.bvid != bvid) return;
      feedVideoShot = shot;
    } catch (_) {
      if (currentItem?.bvid == bvid) {
        feedVideoShot = null;
        feedVideoShotBvid = null;
      }
    }
  }

  void updateFeedPreviewIndex(int seconds) {
    feedSeekPreviewSec.value = seconds;
    feedShowSeekPreview.value = true;
  }

  Future<void> togglePlayPause() async {
    if (playerPool.activePlayer == null) return;
    if (playerPool.isPlaying.value) {
      await playerPool.pause();
    } else {
      await playerPool.play();
    }
  }

  Future<void> seekTo(Duration d) async {
    await playerPool.seek(d);
  }

  Future<void> setPlaybackSpeed(double speed) {
    // 长按开始/结束可能在同一帧内连续切换速度，串行执行避免旧的倍速
    // 任务晚到把已经恢复的速度又覆盖回去。
    final task = _speedQueue.then((_) async {
      if (_disposed) return;
      try {
        await player.setPlaybackSpeed(speed);
        await playerPool.setSpeed(speed);
      } catch (_) {}
    });
    _speedQueue = task;
    return task;
  }

  void disposePlayer() {
    if (_disposed) return;
    _disposed = true;
    _pendingPageIndex = null;
    _audioPlayWorker?.dispose();
    _audioBufferWorker?.dispose();
    _perfBufferWorker?.dispose();
    final handler = videoPlayerServiceHandler;
    final ownsVertical = handler?.verticalOwner == this;
    detachAudioService();
    if (ownsVertical) {
      handler?.onVerticalFeedDispose();
    }
    playerPool.onCompleted = null;
    prefetchPolicy.dispose();
    perf.dispose();
    unawaited(playerPool.dispose().whenComplete(perf.logSummary));
    // 竖屏退出时顺带停掉单例，避免回详情页串音
    try {
      player.removeStatusLister(_onPlayerStatus);
    } catch (_) {}
    try {
      player.pause(notify: false, isInterrupt: true);
    } catch (_) {}
  }

  @override
  void onClose() {
    WidgetsBinding.instance.removeObserver(this);
    disposePlayer();
    scrollController.dispose();
    super.onClose();
  }

  @override
  void didHaveMemoryPressure() {
    if (_disposed) return;
    // Android 在 App 切到后台时会发 TRIM_MEMORY_UI_HIDDEN；Flutter 的 Android
    // embedding 对 level >= TRIM_MEMORY_RUNNING_LOW 都会回调内存压力，因此切
    // 后台也会走到这里。低内存模式是粘性的（本页内有效），不能把这种非前台
    // 的前台资源回调当成真实的内存不足，否则每次切回 App 都会永久只剩 1 路。
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      perf.noteMemoryPressureIgnored('lifecycle=${lifecycle.name}');
      return;
    }
    if (playerPool.isLowMemoryMode) return;
    perf.noteLowMemory();
    unawaited(playerPool.enterLowMemoryMode());
    _refreshProtectedBvids();
  }

  /// 竖屏成为当前页面时接管系统媒体通知
  void attachAudioService() {
    final handler = videoPlayerServiceHandler;
    if (handler == null) return;
    if (!_audioServiceAttached) {
      // 只有当前没有其它竖屏控制器持有音频服务时才记录接管前的回调。
      // 从 UP 主投稿页返回时，普通竖屏页此前已经保存了进入前的回调，
      // 不能把正在退场的 UP 页回调当成恢复目标。
      if (handler.verticalOwner == null) {
        _savedOnPlay = handler.onPlay;
        _savedOnPause = handler.onPause;
        _savedOnSeek = handler.onSeek;
        _savedOnSkipToNext = handler.onSkipToNext;
        _savedOnSkipToPrevious = handler.onSkipToPrevious;
        _savedIsPlaying = handler.isPlaying;
      }
      _audioServiceAttached = true;
    }
    handler.verticalOwner = this;
    handler.setVerticalFeedActive(true);
    handler.onPlay = () async {
      await playerPool.play();
      _syncAudioPlayback();
    };
    handler.onPause = () async {
      await playerPool.pause();
      _syncAudioPlayback();
    };
    handler.onSeek = (position) async {
      await playerPool.seek(position);
      _syncAudioPlayback();
    };
    handler.onSkipToNext = _skipToNext;
    handler.onSkipToPrevious = _skipToPrevious;
    handler.isPlaying = () => playerPool.isPlaying.value;
    final audioSession = audioSessionHandler;
    if (audioSession != null) {
      audioSession.verticalPlaying = () => playerPool.isPlaying.value;
      audioSession.pauseVertical =
          () => playerPool.pause(releaseAudioFocus: false);
      audioSession.playVertical = () => playerPool.play();
    }
    _syncAudioMedia();
    _syncAudioPlayback();
  }

  /// 竖屏上方打开了子页面时把通知控制权交还给子页面/全局逻辑
  void detachAudioService() {
    final handler = videoPlayerServiceHandler;
    if (handler == null) return;
    if (handler.verticalOwner != this) {
      _audioServiceAttached = false;
      return;
    }
    if (_audioServiceAttached) {
      handler.onPlay = _savedOnPlay;
      handler.onPause = _savedOnPause;
      handler.onSeek = _savedOnSeek;
      handler.onSkipToNext = _savedOnSkipToNext;
      handler.onSkipToPrevious = _savedOnSkipToPrevious;
      handler.isPlaying = _savedIsPlaying;
      _audioServiceAttached = false;
    }
    handler.verticalOwner = null;
    handler.setVerticalFeedActive(false);
    audioSessionHandler?.clearVertical();
  }

  void _skipToNext() {
    final next = currentIndex.value + 1;
    if (next < videos.length) {
      if (onCompleted != null) {
        onCompleted!(next);
      } else {
        unawaited(playIndex(next));
      }
    }
  }

  void _skipToPrevious() {
    final previous = currentIndex.value - 1;
    if (previous >= 0) {
      if (onCompleted != null) {
        onCompleted!(previous);
      } else {
        unawaited(playIndex(previous));
      }
    }
  }

  void _syncAudioMedia() {
    if (!_audioServiceAttached) return;
    final handler = videoPlayerServiceHandler;
    final item = currentItem;
    if (handler == null ||
        handler.verticalOwner != this ||
        item == null) {
      return;
    }
    final bvid = item.bvid;
    if (bvid == null || bvid.isEmpty) return;
    final owner = item.owner.name;
    final slotDuration = playerPool.activeSlot?.durationMs;
    final durationMs = slotDuration ??
        (item.duration > 0 ? item.duration * 1000 : null);
    handler.onVerticalFeedChange(
      bvid: bvid,
      title: item.title,
      artist: owner != null && owner.isNotEmpty ? owner : ownerName.value,
      cover: item.cover,
      durationMs: durationMs,
    );
  }

  void _syncAudioPlayback() {
    if (!_audioServiceAttached) return;
    final handler = videoPlayerServiceHandler;
    if (handler == null || handler.verticalOwner != this) return;
    handler.onVerticalFeedPlayback(
      playing: playerPool.isPlaying.value,
      buffering: playerPool.isBuffering.value,
      position: playerPool.activePosition,
      speed: 1.0,
    );
  }

  /// 进入后台继续播放时确保音频焦点与通知状态仍为播放中
  void ensureBackgroundAudio() {
    if (_disposed) return;
    audioSessionHandler?.setActive(true);
    _syncAudioPlayback();
  }

  /// 后台播放已开启但系统在进入后台时抢先暂停了竖屏池，
  /// 确认不是用户主动暂停、音频被打断或页面已退出后恢复一次。
  Future<void> resumeAfterBackgroundPause() async {
    if (_disposed || !_audioServiceAttached) return;
    if (audioSessionHandler?.verticalInterrupted ?? false) return;
    final pool = playerPool;
    if (pool.activePlayer == null) return;
    if (pool.isPlaying.value) {
      ensureBackgroundAudio();
      return;
    }
    audioSessionHandler?.setActive(true);
    await pool.play();
    _syncAudioPlayback();
  }
}
