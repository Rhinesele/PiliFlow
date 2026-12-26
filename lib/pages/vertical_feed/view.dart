import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:PiliPlus/common/widgets/image/network_img_layer.dart';
import 'package:PiliPlus/common/widgets/icon/custom_icons.dart';
import 'package:PiliPlus/common/widgets/flutter/refresh_indicator.dart';
import 'package:PiliPlus/common/widgets/scaffold/mini_scaffold.dart';
import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart'
    show Mode, ReplyInfo;
import 'package:PiliPlus/grpc/reply.dart';
import 'package:PiliPlus/common/widgets/progress_bar/audio_video_progress_bar.dart';
import 'package:PiliPlus/common/widgets/route_aware_mixin.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/models_new/video/video_shot/data.dart';
import 'package:PiliPlus/models/common/image_type.dart';
import 'package:PiliPlus/models/home/rcmd/result.dart';
import 'package:PiliPlus/pages/danmaku/view.dart';
import 'package:PiliPlus/pages/vertical_feed/controller.dart';
import 'package:PiliPlus/pages/vertical_feed/feed_meta.dart';
import 'package:PiliPlus/pages/video/reply/widgets/reply_item_grpc.dart';
import 'package:PiliPlus/pages/video/reply_reply/view.dart';
import 'package:PiliPlus/utils/share_utils.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';
import 'package:PiliPlus/pages/video/reply_new/view.dart';
import 'package:PiliPlus/pages/common/publish/publish_route.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/pages/video/send_danmaku/view.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/view/view.dart'
    show buildSeekPreviewWidget;
import 'package:fixnum/fixnum.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

/// 评论区与 UP 主投稿面板共用同一高度，避免两套面板高度不一致。
const double _commentPanelHeightFactor = 0.62;

/// 进度条三态（普通 Slider / 沉浸 ProgressBar / 加载脉冲）的统一高度。
/// 当前 SliderTheme 的 overlayRadius 为 10，普通 Slider 的实际高度是 20；
/// 加载脉冲与沉浸 ProgressBar 保持同高，避免切换时进度线上下跳动。
const double _feedProgressBarHeight = 20;

/// 底部常驻弹幕栏的高度与它和进度条之间的间距。
const double _persistentDanmakuBarHeight = 40;
const double _persistentDanmakuBarGap = 6;

class VerticalFeedPage extends StatefulWidget {
  const VerticalFeedPage({super.key});

  @override
  State<VerticalFeedPage> createState() => _VerticalFeedPageState();
}

class _VerticalFeedPageState extends State<VerticalFeedPage>
    with
        AutomaticKeepAliveClientMixin,
        RouteAware,
        RouteAwareMixin,
        WidgetsBindingObserver {
  late final String _controllerTag;
  late final VerticalFeedController controller;

  PageController? _pageController;

  double? _lastScrollPage;

  // 二级回复面板打开时，允许路由先处理 MiniScaffold 的 LocalHistoryEntry。
  final RxBool _replyPanelOpen = false.obs;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    // 每次进入竖屏都使用独立的控制器，避免从详情页再次进入时复用旧进度、
    // 旧列表和旧播放器池。
    _controllerTag = 'vertical_feed_${identityHashCode(this)}';
    controller = Get.put(VerticalFeedController(), tag: _controllerTag);
    WidgetsBinding.instance.addObserver(this);
    controller.onCompleted = (index) {
      final pageController = _pageController;
      if (pageController != null && pageController.hasClients) {
        pageController.animateToPage(
          index,
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOut,
        );
      } else {
        unawaited(controller.playIndex(index));
      }
    };
  }

  PageController _ensurePageController() {
    final existing = _pageController;
    if (existing != null) return existing;
    final pageController =
        PageController(initialPage: controller.currentIndex.value);
    _pageController = pageController;
    pageController.addListener(_onPageScroll);
    return pageController;
  }

  void _onPageScroll() {
    final pageController = _pageController;
    if (pageController == null || !pageController.hasClients) return;
    final page = pageController.page;
    if (page == null) return;
    final last = _lastScrollPage;
    _lastScrollPage = page;
    final current = controller.currentIndex.value;
    final offset = page - current;
    if (last != null) {
      final delta = page - last;
      // 朝相邻页滚过约 20% 就提前准备目标页（只预加载，不播放）
      if (delta > 0 && offset > 0.2) {
        controller.onPageScrollHint(current + 1);
      } else if (delta < 0 && offset < -0.2) {
        controller.onPageScrollHint(current - 1);
      }
    }
    if (offset.abs() < 0.05) {
      controller.cancelScrollHint();
    }
  }

  Future<void> _showUpVideosSheet() async {
    if (!controller.isUpMode) return;
    // 面板与视频上台联动：先收起其它面板，再让视频缩进上方可见区域。
    controller.closePanel();
    controller.upSheetOpen.value = true;
    int? selected;
    try {
      selected = await showModalBottomSheet<int>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        barrierColor: Colors.transparent,
        builder: (context) => _UpVideosSheet(controller: controller),
      );
    } finally {
      controller.upSheetOpen.value = false;
    }
    if (!mounted || selected == null) return;
    if (selected == -1) {
      final mid = controller.ownerMid.value;
      if (mid > 0) Get.toNamed('/member?mid=$mid');
      return;
    }
    final pageController = _pageController;
    if (pageController != null && pageController.hasClients) {
      pageController.jumpToPage(selected);
    } else {
      unawaited(controller.playIndex(selected));
    }
  }

  void _openVideoDetail() {
    final item = controller.currentItem;
    final bvid = item?.bvid;
    final cid = item?.cid;
    if (bvid == null || bvid.isEmpty || cid == null) {
      SmartDialog.showToast('无法打开视频详情');
      return;
    }
    final pool = controller.playerPool;
    // 必须先停池，否则详情页单例再播 = 双声道
    final wasPlaying = pool.isPlaying.value;
    final progressMs = pool.activePosition.inMilliseconds;
    unawaited(pool.pause());
    unawaited(pool.setMuted(true));

    // 详情页期间由详情页接管通知栏
    controller.detachAudioService();
    controller.skipNextRoutePause = true;
    final nav = PageUtils.toVideoPage(
      aid: item?.aid,
      bvid: bvid,
      cid: cid,
      title: item?.title,
      cover: item?.cover,
      progress: progressMs,
    );
    if (nav != null) {
      nav.then((_) async {
        controller.skipNextRoutePause = false;
        if (!mounted) return;
        // 详情页回来后，把详情页的最新进度带回竖屏池。
        final detailMs = controller.player.positionInMilliseconds;
        // 回到竖屏：只恢复池，不要动详情页单例
        await pool.setMuted(controller.muted.value);
        if (detailMs > 0) {
          await pool.seek(Duration(milliseconds: detailMs));
        }
        if (wasPlaying) {
          await pool.play();
        }
        controller.attachAudioService();
      });
    } else {
      controller.skipNextRoutePause = false;
      controller.attachAudioService();
    }
  }

  void _openSendDanmaku() {
    final item = controller.currentItem;
    final bvid = item?.bvid;
    final cid = item?.cid;
    if (bvid == null || bvid.isEmpty || cid == null) {
      SmartDialog.showToast('无法发送弹幕');
      return;
    }
    if (!controller.isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }

    Get.key.currentState?.push(
      PublishRoute(
        pageBuilder: (context, animation, secondaryAnimation) {
          return SendDanmakuPanel(
            cid: cid,
            bvid: bvid,
            progress: controller.playerPool.activePosition.inMilliseconds,
            onSuccess: (danmakuModel) {
              // 复用播放器弹幕控制器：自己发的弹幕会带边框高亮
              controller.player.danmakuController?.addDanmaku(danmakuModel);
            },
          );
        },
      ),
    );
  }

  // 离开竖屏页去子页面时是否正在播放；回来时只恢复原本就在播放的视频。
  bool _resumeAfterRoute = false;
  bool _pausedByBackground = false;
  // 进入后台（inactive）时是否正在播放；用于系统抢先暂停后自愈恢复。
  bool _playingBeforeBackground = false;
  int _routeEpoch = 0;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 与详情页播放器一致：关闭「后台播放」时进入后台暂停，回前台恢复。
    if (state == AppLifecycleState.resumed) {
      _playingBeforeBackground = false;
      if (_pausedByBackground) {
        _pausedByBackground = false;
        unawaited(controller.playerPool.play());
      }
      return;
    }
    // 进入后台的最早信号（Android onPause）：提前锁定前台服务/播放状态，
    // 赶在 media_kit 被系统暂停之前，避免前台服务因状态未置 playing 而停止。
    if (state == AppLifecycleState.inactive) {
      _playingBeforeBackground =
          controller.player.continuePlayInBackground.value &&
          controller.playerPool.isPlaying.value;
      if (_playingBeforeBackground) {
        controller.ensureBackgroundAudio();
      }
      return;
    }
    if (!const [AppLifecycleState.paused, AppLifecycleState.detached]
        .contains(state)) {
      return;
    }
    // detached 说明应用正在被销毁或页面已脱离，不能在这里恢复播放。
    if (state == AppLifecycleState.detached) {
      _playingBeforeBackground = false;
      if (!controller.player.continuePlayInBackground.value &&
          controller.playerPool.isPlaying.value) {
        _pausedByBackground = true;
        unawaited(controller.playerPool.pause());
      }
      return;
    }
    // 与详情页播放器使用同一个开关，避免“当前生效”的临时设置不同步。
    if (controller.player.continuePlayInBackground.value) {
      final wasPlaying = _playingBeforeBackground;
      _playingBeforeBackground = false;
      if (controller.playerPool.isPlaying.value) {
        controller.ensureBackgroundAudio();
      } else if (wasPlaying) {
        // 系统已在进入后台时抢先暂停了竖屏播放器，此处自愈恢复。
        unawaited(controller.resumeAfterBackgroundPause());
      }
      return;
    }
    if (controller.playerPool.isPlaying.value) {
      _pausedByBackground = true;
      unawaited(controller.playerPool.pause());
    }
  }

  @override
  void didPop() {
    super.didPop();
    // 竖屏页退出时释放音频焦点；若返回到详情页，详情页随后会重新申请。
    unawaited(controller.playerPool.pause());
  }

  @override
  void didPushNext() {
    super.didPushNext();
    _routeEpoch++;
    controller.detachAudioService();
    if (controller.skipNextRoutePause) {
      controller.skipNextRoutePause = false;
      _resumeAfterRoute = false;
      unawaited(controller.playerPool.pause());
      return;
    }
    // 进入作者主页、评论区用户主页等子页面时暂停，避免后台继续播放。
    final wasPlaying = controller.playerPool.isPlaying.value;
    _resumeAfterRoute = wasPlaying;
    if (wasPlaying) {
      unawaited(controller.playerPool.pause());
    }
  }

  @override
  void didPopNext() {
    super.didPopNext();
    controller.attachAudioService();
    final resume = _resumeAfterRoute;
    _resumeAfterRoute = false;
    final pendingUp = controller.pendingUpChildReturn;
    final resumePositionMs =
        pendingUp ? controller.upReturnPositionMs : null;
    controller.pendingUpChildReturn = false;
    controller.upReturnPositionMs = null;
    if (resumePositionMs != null && resumePositionMs > 0) {
      unawaited(
        controller.playerPool.seek(
          Duration(milliseconds: resumePositionMs),
        ),
      );
    }
    if (resume) {
      if (pendingUp) {
        // UP 主投稿页还在退场动画中时，它的播放器池仍在出声。
        // 等它释放后再恢复旧页，避免两个池短暂同时播放。
        final epoch = _routeEpoch;
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 400), () {
            if (!mounted || _routeEpoch != epoch) return;
            unawaited(controller.playerPool.play());
          }),
        );
      } else {
        unawaited(controller.playerPool.play());
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    controller.onCompleted = null;
    _pageController?.removeListener(_onPageScroll);
    _pageController?.dispose();
    if (Get.isRegistered<VerticalFeedController>(tag: _controllerTag)) {
      Get.delete<VerticalFeedController>(tag: _controllerTag);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Obx(() {
      final panelOpen = controller.panelOpen.value;
      final bottomInset = MediaQuery.paddingOf(context).bottom;
      final progressBottom = bottomInset > 0 ? bottomInset + 10 : 20.0;
      final pageController = controller.videos.isEmpty
          ? null
          : _ensurePageController();
      return PopScope(
        canPop: !panelOpen || _replyPanelOpen.value,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop && controller.isUpMode) {
            unawaited(controller.playerPool.pause());
          }
          if (!didPop &&
              controller.panelOpen.value &&
              !_replyPanelOpen.value) {
            controller.panelOpen.value = false;
          }
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: controller.videos.isEmpty
              ? _loadingOrError()
              : Stack(
                  fit: StackFit.expand,
                  children: [
                    NotificationListener<ScrollNotification>(
                      onNotification: (notification) {
                        if (notification.depth == 0) {
                          if (notification is ScrollStartNotification &&
                              notification.dragDetails != null) {
                            controller.perf.noteSwipeStart();
                          } else if (notification is ScrollEndNotification) {
                            final settledIndex =
                                pageController.page?.round() ??
                                    controller.currentIndex.value;
                            final settledBvid =
                                settledIndex >= 0 &&
                                        settledIndex <
                                            controller.videos.length
                                    ? controller.videos[settledIndex].bvid
                                    : controller.currentItem?.bvid;
                            controller.perf.noteSwipeSettled(
                              index: settledIndex,
                              bvid: settledBvid,
                            );
                            controller.onScrollSettled(settledIndex);
                          }
                        }
                        return false;
                      },
                      child: PageView.builder(
                        controller: pageController!,
                        scrollDirection: Axis.vertical,
                        allowImplicitScrolling: true,
                        physics: panelOpen
                            ? const NeverScrollableScrollPhysics()
                            : const PageScrollPhysics(),
                        itemCount: controller.videos.length,
                        onPageChanged: (index) {
                          controller.closePanel();
                          controller.onPageChanged(index);
                          if (index >= controller.videos.length - 3) {
                            unawaited(controller.loadMore());
                          }
                        },
                        itemBuilder: (context, index) {
                          final item = controller.videos[index];
                          return _VideoPage(
                            key: ValueKey(item.bvid ?? item.aid),
                            controller: controller,
                            index: index,
                            title: item.title ?? '',
                            replyPanelOpen: _replyPanelOpen,
                          );
                        },
                      ),
                    ),
                    // 顶部按钮固定在 PageView 外层，滑动切页时不跟着页面走
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: SafeArea(
                        child: Row(
                          children: [
                            IconButton(
                              tooltip: '返回',
                              onPressed: () {
                                if (controller.panelOpen.value) {
                                  controller.panelOpen.value = false;
                                  return;
                                }
                                if (Navigator.of(context).canPop()) {
                                  Navigator.of(context).pop();
                                } else {
                                  Get.back();
                                }
                              },
                              icon: const Icon(
                                Icons.arrow_back_ios_new_rounded,
                                color: Colors.white,
                                size: 22,
                              ),
                            ),
                            if (controller.isUpMode)
                              Expanded(
                                child: Center(
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () =>
                                        unawaited(_showUpVideosSheet()),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 14,
                                        vertical: 7,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.black.withValues(
                                          alpha: 0.55,
                                        ),
                                        borderRadius: BorderRadius.circular(20),
                                      ),
                                      child: Obx(
                                        () => Text(
                                          '${controller.upDisplayName}的更多投稿 '
                                          '(${controller.currentIndex.value + 1}/${controller.upTotalCount})',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              )
                            else
                              const Spacer(),
                            IconButton(
                              tooltip: '播放设置',
                              onPressed: controller.openSettingsMenu,
                              icon: const Icon(
                                Icons.more_vert,
                                color: Colors.white,
                                size: 26,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    _buildVideoErrorOverlay(),
                    // 底部发弹幕栏放在 PageView 外层，切页时不卸载/重建。
                    _buildPersistentDanmakuBar(progressBottom),
                  ],
                ),
        ),
      );
    });
  }

  Widget _buildVideoErrorOverlay() {
    return Positioned.fill(
      child: Obx(() {
        if (controller.videos.isEmpty ||
            controller.panelOpen.value ||
            controller.upSheetOpen.value ||
            _replyPanelOpen.value) {
          return const SizedBox.shrink();
        }
        final error = controller.videoError.value;
        if (error == null) {
          return const SizedBox.shrink();
        }
        return Center(
          child: Material(
            color: Colors.black.withValues(alpha: 0.82),
            borderRadius: BorderRadius.circular(14),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.error_outline,
                    color: Colors.white,
                    size: 34,
                  ),
                  const SizedBox(height: 10),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 260),
                    child: Text(
                      error,
                      textAlign: TextAlign.center,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  FilledButton(
                    onPressed: controller.retryCurrentVideo,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          ),
        );
      }),
    );
  }

  Widget _buildPersistentDanmakuBar(double progressBottom) {
    return Positioned(
      left: 12,
      right: 12,
      bottom: progressBottom,
      child: Obx(() {
        if (controller.immersive.value ||
            controller.panelOpen.value ||
            controller.upSheetOpen.value ||
            _replyPanelOpen.value) {
          return const SizedBox.shrink();
        }
        final danmakuOn = controller.player.enableShowDanmaku.value;
        return SizedBox(
          height: _persistentDanmakuBarHeight,
          child: Row(
            children: [
              Expanded(
                child: Material(
                  color: Colors.white.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(20),
                  child: InkWell(
                    onTap: _openSendDanmaku,
                    borderRadius: BorderRadius.circular(20),
                    child: const Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      child: Text(
                        '发个友善的弹幕见证当下',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Material(
                color: Colors.white.withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(20),
                child: InkWell(
                  onTap: () {
                    final value = !danmakuOn;
                    controller.player.enableShowDanmaku.value = value;
                    GStorage.setting.put(
                      SettingBoxKey.enableShowDanmaku,
                      value,
                    );
                  },
                  borderRadius: BorderRadius.circular(20),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    child: Icon(
                      danmakuOn ? CustomIcons.dm_on : CustomIcons.dm_off,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: _openVideoDetail,
                  borderRadius: BorderRadius.circular(8),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 8,
                    ),
                    child: Text(
                      '详情页',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      }),
    );
  }

  Widget _loadingOrError() {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Obx(() {
        if (controller.error.value != null) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, color: scheme.onSurface, size: 42),
              const SizedBox(height: 12),
              Text(
                controller.error.value!,
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.onSurface),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: controller.loadMore,
                child: const Text('重试'),
              ),
            ],
          );
        }
        return CircularProgressIndicator(color: scheme.primary);
      }),
    );
  }
}

class _VideoPage extends StatefulWidget {
  const _VideoPage({
    super.key,
    required this.controller,
    required this.index,
    required this.title,
    required this.replyPanelOpen,
  });

  final VerticalFeedController controller;
  final int index;
  final String title;
  final RxBool replyPanelOpen;

  @override
  State<_VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<_VideoPage> {
  late final FeedVideoMeta _meta;
  late final int? _cid;

  Worker? _panelWorker;
  Worker? _indexWorker;
  Worker? _settingsWorker;
  Worker? _upSheetWorker;

  double? _previousSpeed;
  double _boostSpeed = 3.0;
  bool _speedBoostActive = false;

  bool _immersive = false;
  double _lastTapGlobalY = -1;
  double _horizontalDragDistance = 0;
  bool _horizontalDragAllowed = true;
  bool _enteringUpMode = false;
  bool _seeking = false;
  Future<void>? _seekPreviewLoadFuture;
  int _lastSeekPreviewSecond = 0;
  double _pageHeight = 0;

  int _panel = 0;
  bool _coinAlsoLike = true;

  final GlobalKey<_CommentSheetState> _commentKey =
      GlobalKey<_CommentSheetState>();

  final GlobalKey<MiniScaffoldState> _replyMiniScaffoldKey =
      GlobalKey<MiniScaffoldState>();
  dynamic _replyReplySheet;

  VerticalFeedController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    final item = controller.videos[widget.index];
    _meta = controller.metaForBvid(item.bvid);
    _cid = item.cid;

    _panelWorker = ever(controller.panelOpen, (open) {
      if (!open) {
        _closeReplyReplyPanel();
        if (_panel != 0 && mounted) {
          setState(() => _panel = 0);
        }
      }
    });

    _settingsWorker = ever(controller.settingsMenuRequest, (_) {
      if (mounted && controller.currentIndex.value == widget.index) {
        _showSettingsMenu();
      }
    });

    _upSheetWorker = ever(controller.upSheetOpen, (_) {
      if (mounted) setState(() {});
    });

    _indexWorker = ever(controller.currentIndex, (index) {
      if (index != widget.index) {
        if (_speedBoostActive) unawaited(_stopFastPlayback());
        _closeReplyReplyPanel();
        if (mounted) {
          setState(() {
            _panel = 0;
            _immersive = false;
            _seeking = false;
          });
          controller.immersive.value = false;
          // 切视频时结束正在进行的拖动，并清除原播放器的预览状态。
          try {
            controller.player.isSeeking.value = false;
            controller.player.showPreview.value = false;
          } catch (_) {}
          controller.clearFeedSeekPreview();
          controller.player.videoShot = null;
        }
      }
    });
  }

  Future<void> _startFastPlayback() async {
    if (_speedBoostActive || _panel != 0 || controller.upSheetOpen.value) {
      return;
    }
    final pool = controller.playerPool;
    if (pool.activePlayer == null) return;

    final baseSpeed = pool.activeRate;
    final boostSpeed = controller.player.enableAutoLongPressSpeed
        ? baseSpeed * 2
        : controller.player.longPressSpeed;
    _previousSpeed = baseSpeed;
    _boostSpeed = boostSpeed;
    _speedBoostActive = true;

    if (mounted) setState(() {});

    await controller.setPlaybackSpeed(boostSpeed);
  }

  Future<void> _stopFastPlayback() async {
    if (!_speedBoostActive) return;

    final speed = _previousSpeed ?? 1.0;

    _speedBoostActive = false;
    _previousSpeed = null;

    if (mounted) setState(() {});

    await controller.setPlaybackSpeed(speed);
  }

  Future<void> _handleDoubleTap() async {
    await controller.togglePlayPause();
  }

  Future<void> _shareVideo() async {
    final item = controller.currentItem;
    final bvid = item?.bvid;

    if (bvid == null || bvid.isEmpty) {
      SmartDialog.showToast('无法获取视频链接');
      return;
    }

    await ShareUtils.shareText(
      '${item?.title ?? '哔哩哔哩视频'}\nhttps://www.bilibili.com/video/$bvid',
    );
  }

  void _setPanel(int v) {
    setState(() => _panel = v);
    controller.panelOpen.value = v != 0;
  }

  void _showSettingsMenu() => _setPanel(1);

  void _showCoinSheet() {
    _coinAlsoLike = true;
    _setPanel(2);
  }

  void _showComments() {
    if (controller.currentItem?.aid == null) {
      SmartDialog.showToast('无法获取视频信息');
      return;
    }
    _setPanel(3);
  }

  void _closePanel() {
    if (_panel != 0) {
      _setPanel(0);
    }
  }

  void _openReplyEditor({
    ReplyInfo? replyItem,
    void Function(ReplyInfo info)? onPosted,
  }) {
    final aid = controller.currentItem?.aid;

    if (aid == null) {
      SmartDialog.showToast('无法获取视频信息');
      return;
    }

    if (!controller.isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }

    Get.key.currentState
        ?.push(
      PublishRoute(
        pageBuilder: (context, animation, secondaryAnimation) {
          return ReplyPage(
            oid: aid,
            root: replyItem?.id.toInt() ?? 0,
            parent: replyItem?.id.toInt() ?? 0,
            replyType: 1,
            replyItem: replyItem,
          );
        },
      ),
    )
        .then((result) {
      if (result is ReplyInfo) {
        onPosted?.call(result);
      }
    });
  }

  // 在当前竖屏视频页上方打开原版二级回复面板。
  // 一级评论仍留在原位置，视频不会因打开回复面板而暂停。
  void _openReplyReply(ReplyInfo item, int? id) {
    if (widget.replyPanelOpen.value) return;

    final miniScaffold = _replyMiniScaffoldKey.currentState;
    if (miniScaffold == null) {
      SmartDialog.showToast('回复面板尚未准备好');
      return;
    }

    late final dynamic sheet;
    try {
      sheet = miniScaffold.showBottomSheet(
        (context) {
          final baseTheme = Theme.of(context);
          final isDark = baseTheme.brightness == Brightness.dark;
          final replyBackground =
              isDark ? const Color(0xFF1A1B20) : baseTheme.colorScheme.surface;
          final replyColorScheme = baseTheme.colorScheme.copyWith(
            surface: replyBackground,
            onSurface:
                isDark ? Colors.white : baseTheme.colorScheme.onSurface,
            onSurfaceVariant: isDark
                ? const Color(0xFFCACAD0)
                : baseTheme.colorScheme.onSurfaceVariant,
            outline: isDark
                ? const Color(0xFF9A9AA0)
                : baseTheme.colorScheme.outline,
            outlineVariant: isDark
                ? const Color(0xFF29292D)
                : baseTheme.colorScheme.outlineVariant,
          );
          final replyTextTheme = baseTheme.textTheme.apply(
            bodyColor: replyColorScheme.onSurface,
            displayColor: replyColorScheme.onSurface,
          );

          // 二级回复跟随当前浅色/深色主题。
          return Theme(
            data: baseTheme.copyWith(
              colorScheme: replyColorScheme,
              canvasColor: replyBackground,
              scaffoldBackgroundColor: replyBackground,
              textTheme: replyTextTheme,
              primaryTextTheme: baseTheme.primaryTextTheme.apply(
                bodyColor: replyColorScheme.onSurface,
                displayColor: replyColorScheme.onSurface,
              ),
              dividerColor: replyColorScheme.outlineVariant,
            ),
            child: VideoReplyReplyPanel(
              enableSlide: false,
              oid: item.oid.toInt(),
              rpid: item.id.toInt(),
              id: id,
              firstFloor: item,
              replyType: 1,
              isVideoDetail: true,
              isNested: true,
              upMid: Int64(controller.ownerMid.value),
            ),
          );
        },
        constraints: BoxConstraints(
          // 与评论区使用同一页面高度基数和比例，保证评论区与回复详情等高。
          maxHeight: (_pageHeight > 0
                  ? _pageHeight
                  : MediaQuery.sizeOf(context).height) *
              _commentPanelHeightFactor,
        ),
        enableDrag: true,
      );
    } catch (e) {
      SmartDialog.showToast('无法打开回复面板：$e');
      return;
    }

    _replyReplySheet = sheet;
    widget.replyPanelOpen.value = true;

    sheet.completer.future.whenComplete(() {
      if (identical(_replyReplySheet, sheet)) {
        _replyReplySheet = null;
        widget.replyPanelOpen.value = false;
      }
    });
  }

  void _closeReplyReplyPanel() {
    final sheet = _replyReplySheet;
    if (sheet != null) {
      sheet.close();
    } else if (widget.replyPanelOpen.value) {
      widget.replyPanelOpen.value = false;
    }
  }

  Widget _buildSettingsPanel(ColorScheme scheme) {
    final isDark = scheme.brightness == Brightness.dark;
    final panelBg = isDark ? const Color(0xFF1C1C1E) : scheme.surface;
    final onPanel = isDark ? Colors.white : scheme.onSurface;
    final chipBg = isDark
        ? const Color(0xFF3A3A3C)
        : scheme.surfaceContainerHighest;
    final handleColor = onPanel.withValues(alpha: 0.24);

    return Material(
      color: panelBg,
      elevation: 8,
      shadowColor: Colors.black54,
      borderRadius: const BorderRadius.vertical(
        top: Radius.circular(16),
      ),
      child: SafeArea(
        top: false,
        child: Obx(() {
          final speed = controller.player.playbackSpeed;
          final mode = controller.playMode.value;

          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GestureDetector(
                  onTap: _closePanel,
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: handleColor,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                ),
                Text(
                  '播放设置',
                  style: TextStyle(
                    color: onPanel,
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 16),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '倍速',
                    style: TextStyle(
                      color: onPanel,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [0.5, 0.75, 1.0, 1.25, 1.5, 2.0].map((s) {
                    final selected = (speed - s).abs() < 0.01;
                    final label = s == 1.0 ? '1.0x' : '${s}x';

                    return Material(
                      color: selected ? scheme.primary : chipBg,
                      borderRadius: BorderRadius.circular(20),
                      child: InkWell(
                        onTap: () => controller.setPlaybackSpeed(s),
                        borderRadius: BorderRadius.circular(20),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          child: Text(
                            label,
                            style: TextStyle(
                              color: selected ? scheme.onPrimary : onPanel,
                              fontSize: 14,
                              fontWeight: selected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 16),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '播放模式',
                    style: TextStyle(
                      color: onPanel,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    (VerticalFeedPlayMode.autoNext, '自动连播'),
                    (VerticalFeedPlayMode.loopCurrent, '循环当前'),
                    (VerticalFeedPlayMode.stop, '播完暂停'),
                  ].map((e) {
                    final selected = mode == e.$1;

                    return Material(
                      color: selected ? scheme.primary : chipBg,
                      borderRadius: BorderRadius.circular(20),
                      child: InkWell(
                        onTap: () => controller.setPlayMode(e.$1),
                        borderRadius: BorderRadius.circular(20),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          child: Text(
                            e.$2,
                            style: TextStyle(
                              color: selected ? scheme.onPrimary : onPanel,
                              fontSize: 14,
                              fontWeight: selected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),

              ],
            ),
          );
        }),
      ),
    );
  }

  Widget _buildCoinPanel(ColorScheme scheme) {
    final isDark = scheme.brightness == Brightness.dark;
    final panelBg = isDark ? const Color(0xFF1C1C1E) : scheme.surface;
    final onPanel = isDark ? Colors.white : scheme.onSurface;
    final handleColor = onPanel.withValues(alpha: 0.24);

    return Material(
      color: panelBg,
      borderRadius: const BorderRadius.vertical(
        top: Radius.circular(16),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                onTap: _closePanel,
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(
                    color: handleColor,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              Text(
                '投币',
                style: TextStyle(
                  color: onPanel,
                  fontSize: 17,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: _CoinChoice(
                      label: '1 硬币',
                      scheme: scheme,
                      onTap: () {
                        final also = _coinAlsoLike;
                        _closePanel();
                        controller.coin(1, alsoLike: also);
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _CoinChoice(
                      label: '2 硬币',
                      scheme: scheme,
                      onTap: () {
                        final also = _coinAlsoLike;
                        _closePanel();
                        controller.coin(2, alsoLike: also);
                      },
                    ),
                  ),
                ],
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _coinAlsoLike,
                activeColor: scheme.primary,
                title: Text(
                  '同时点赞',
                  style: TextStyle(color: onPanel),
                ),
                onChanged: (v) {
                  setState(() => _coinAlsoLike = v ?? true);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatDuration(int seconds) {
    final duration = Duration(seconds: seconds);
    return '${duration.inMinutes}:'
        '${(duration.inSeconds % 60).toString().padLeft(2, '0')}';
  }

  String _formatPauseTime(int seconds) {
    final d = Duration(seconds: seconds < 0 ? 0 : seconds);
    return '${d.inMinutes.toString().padLeft(2, '0')}:'
        '${(d.inSeconds % 60).toString().padLeft(2, '0')}';
  }

  String _formatFans(int n) {
    if (n >= 10000) {
      final v = n / 10000;
      return '${v.toStringAsFixed(v >= 10 ? 0 : 1)}万粉丝';
    }
    return '$n粉丝';
  }

  void _toggleImmersive() {
    if (_panel != 0) {
      _closePanel();
      return;
    }
    final value = !_immersive;
    setState(() => _immersive = value);
    controller.immersive.value = value;
  }

  void _requestNativeSeekPreview(int seconds) {
    if (!controller.player.showSeekPreview) return;

    _lastSeekPreviewSecond = seconds;
    controller.updateFeedPreviewIndex(seconds);

    final shot = controller.feedVideoShot;
    final bvid = controller.currentItem?.bvid;
    if (shot is Success<VideoShotData> &&
        controller.feedVideoShotBvid == bvid) {
      return;
    }

    if (_seekPreviewLoadFuture != null) return;
    _seekPreviewLoadFuture = _loadNativeSeekPreview(bvid);
  }

  Future<void> _loadNativeSeekPreview(String? requestBvid) async {
    try {
      await controller.loadFeedVideoShot();
      if (!mounted || controller.currentItem?.bvid != requestBvid) {
        return;
      }
      if (controller.feedVideoShot is Success<VideoShotData>) {
        // 复用原版 buildSeekPreviewWidget：把本片 shot 写回单例字段（仅预览用）
        controller.player.videoShot = controller.feedVideoShot;
        controller.player.updatePreviewIndex(_lastSeekPreviewSecond);
        controller.updateFeedPreviewIndex(_lastSeekPreviewSecond);
      }
    } catch (_) {
      if (controller.currentItem?.bvid == requestBvid) {
        controller.clearFeedSeekPreview();
        controller.player.videoShot = null;
      }
    } finally {
      _seekPreviewLoadFuture = null;
    }
  }

  void _onSeekStart(double value) {
    final player = controller.player;
    final maxSec = controller.currentDurationSec();
    final seconds = value.round().clamp(0, maxSec > 0 ? maxSec : 1 << 30).toInt();
    // 仅用于竖屏本地 seeking 状态，不污染详情页单例
    player.isSeeking.value = true;
    controller.feedSeekPreviewSec.value = seconds;
    if (mounted) {
      setState(() => _seeking = true);
    }
    _requestNativeSeekPreview(seconds);
  }

  void _onSeekUpdate(double value) {
    final maxSec = controller.currentDurationSec();
    final seconds = value.clamp(0, (maxSec > 0 ? maxSec : 1 << 30).toDouble()).toInt();
    controller.feedSeekPreviewSec.value = seconds;
    _requestNativeSeekPreview(seconds);
  }

  void _commitSeek(Duration target) {
    final player = controller.player;
    try {
      player.isSeeking.value = false;
      player.showPreview.value = false;
    } catch (_) {}
    controller.feedShowSeekPreview.value = false;
    // 真正 seek 走播放器池
    unawaited(controller.seekTo(target));

    if (mounted && _seeking) {
      setState(() => _seeking = false);
    }
  }

  void _onSeekEnd(double value) {
    final maxSec = controller.currentDurationSec();
    final seconds = value.clamp(0, (maxSec > 0 ? maxSec : 1 << 30).toDouble()).toInt();
    controller.feedSeekPreviewSec.value = seconds;
    _commitSeek(Duration(seconds: seconds));
  }

  void _onProgressDragStart(ThumbDragDetails details) {
    if (mounted) {
      setState(() => _seeking = true);
    }
    controller.feedSeekPreviewSec.value = details.seconds;
    _requestNativeSeekPreview(details.seconds);
  }

  void _onProgressDragUpdate(ThumbDragDetails details) {
    final maxSec = controller.currentDurationSec();
    final seconds = details.seconds
        .clamp(0, maxSec > 0 ? maxSec : 1 << 30)
        .toInt();
    controller.feedSeekPreviewSec.value = seconds;
    _requestNativeSeekPreview(seconds);
  }

  void _onProgressDragEnd() {
    // ProgressBar 的回调顺序是先 onDragEnd、再 onSeek。
  }

  void _onProgressSeek(int milliseconds) {
    final maxSec = controller.currentDurationSec();
    final targetMs = milliseconds
        .clamp(0, (maxSec > 0 ? maxSec : 1 << 30) * 1000)
        .toInt();
    _commitSeek(Duration(milliseconds: targetMs));
  }

  @override
  void dispose() {
    _panelWorker?.dispose();
    _indexWorker?.dispose();
    _settingsWorker?.dispose();
    _upSheetWorker?.dispose();

    if (_speedBoostActive) {
      controller.player.setPlaybackSpeed(_previousSpeed ?? 1.0);
    }

    final replySheet = _replyReplySheet;
    if (replySheet != null) {
      replySheet.close();
      _replyReplySheet = null;
      widget.replyPanelOpen.value = false;
    }

    if (controller.panelOpen.value) {
      controller.panelOpen.value = false;
    }

    super.dispose();
  }

  Future<void> _enterUpMode() async {
    if (_enteringUpMode || controller.isUpMode || _panel != 0) return;
    if (controller.currentIndex.value != widget.index) return;
    final item = controller.videos[widget.index];
    _enteringUpMode = true;
    try {
      var mid = item.owner?.mid ?? 0;
      if (mid <= 0) mid = controller.ownerMid.value;
      if (mid <= 0) mid = await controller.resolveOwnerMid();
      if (!mounted || controller.currentIndex.value != widget.index) return;
      if (mid <= 0) {
        SmartDialog.showToast('无法获取UP主信息');
        return;
      }
      final name = controller.ownerName.value.isNotEmpty
          ? controller.ownerName.value
          : (item.owner?.name ?? '');
      item.owner.mid = mid;
      if (name.isNotEmpty) item.owner.name = name;
      final positionMs = controller.playerPool.activePosition.inMilliseconds;
      controller.pendingUpChildReturn = true;
      controller.upReturnPositionMs = positionMs;
      final nav = Get.toNamed(
        '/verticalFeed',
        preventDuplicates: false,
        arguments: {
          'upMid': mid,
          'upName': name,
          'upStartItem': item,
          'upOwnerFace': controller.ownerFace.value,
          'upOwnerFans': controller.ownerFans.value,
          'upProgress': positionMs,
        },
      );
      if (nav == null) {
        controller.pendingUpChildReturn = false;
        controller.upReturnPositionMs = null;
      }
      nav?.whenComplete(() {
        if (mounted) _enteringUpMode = false;
      });
    } catch (_) {
      controller.pendingUpChildReturn = false;
      controller.upReturnPositionMs = null;
      rethrow;
    } finally {
      if (!controller.pendingUpChildReturn) {
        _enteringUpMode = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final primary = scheme.primary;

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = constraints.maxHeight;
        _pageHeight = height;
        final landscape = width > height;
        final compact = height < 680 || landscape;

        final bottomInset = MediaQuery.paddingOf(context).bottom;
        final topInset = MediaQuery.paddingOf(context).top;

        final progressBottom =
            bottomInset > 0 ? bottomInset + 10 : 20.0;
        final progressSliderBottom = progressBottom +
            (_immersive
                ? 0
                : _persistentDanmakuBarHeight + _persistentDanmakuBarGap);

        final danmakuTop = topInset + 48.0;
        final commentOpen = _panel == 3;
        final upSheetOpen = controller.upSheetOpen.value;
        final lifted = commentOpen || upSheetOpen;
        final commentPanelHeight =
            commentOpen ? height * _commentPanelHeightFactor : 0.0;
        final liftedHeight =
            lifted ? height * _commentPanelHeightFactor : 0.0;
        final videoAreaHeight = height - liftedHeight;

        return MiniScaffold(
          key: _replyMiniScaffoldKey,
          body: Stack(
            fit: StackFit.expand,
            children: [
              const Positioned.fill(
                child: ColoredBox(color: Colors.black),
              ),
              Positioned.fill(
                child: RawGestureDetector(
                  gestures: <Type, GestureRecognizerFactory>{
                    if (_panel == 0)
                      LongPressGestureRecognizer:
                          GestureRecognizerFactoryWithHandlers<
                              LongPressGestureRecognizer>(
                        () => LongPressGestureRecognizer(
                          duration: controller.player.enableTapDm
                              ? const Duration(milliseconds: 300)
                              : null,
                        ),
                        (instance) {
                          instance
                            ..onLongPressStart =
                                ((_) => _startFastPlayback())
                            ..onLongPressEnd =
                                ((_) => _stopFastPlayback())
                            ..onLongPressCancel =
                                (() => _stopFastPlayback());
                        },
                      ),
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                  onTapDown: (details) {
                    _lastTapGlobalY = details.globalPosition.dy;
                  },
                  onTap: () {
                    // 底部进度条区域不切换沉浸模式，避免点击进度条时
                    // 触发整屏手势并重建正在交互的原生 ProgressBar。
                    final screenHeight = MediaQuery.sizeOf(context).height;
                    final bottomInset = MediaQuery.paddingOf(context).bottom;
                    final progressBottom =
                        bottomInset > 0 ? bottomInset + 10 : 20.0;
                    if (_lastTapGlobalY >=
                        screenHeight - progressBottom - 56) {
                      return;
                    }
                    _toggleImmersive();
                  },
                  onDoubleTap: _handleDoubleTap,
                  onHorizontalDragStart: (details) {
                    _horizontalDragDistance = 0;
                    final screenHeight = MediaQuery.sizeOf(context).height;
                    final bottomInset = MediaQuery.paddingOf(context).bottom;
                    final progressBottom =
                        bottomInset > 0 ? bottomInset + 10 : 20.0;
                    _horizontalDragAllowed = details.globalPosition.dy <
                        screenHeight - progressBottom - 56;
                  },
                  onHorizontalDragUpdate: (details) {
                    _horizontalDragDistance += details.primaryDelta ?? 0;
                  },
                  onHorizontalDragEnd: (details) {
                    final velocity = details.primaryVelocity ?? 0;
                    if (_horizontalDragAllowed &&
                        (_horizontalDragDistance < -72 || velocity < -700)) {
                      unawaited(_enterUpMode());
                    }
                    _horizontalDragDistance = 0;
                  },
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Obx(() {
                        // 相邻的预加载页也挂 Video，提前把纹理/首帧准备好；
                        // 没有预开槽位的页面 controllerFor 为 null，仍保持纯色占位。
                        final bvid = _meta.bvid;
                        final _ =
                            controller.playerPool.revisionFor(bvid).value;
                        final videoController =
                            controller.playerPool.controllerFor(bvid);

                        if (videoController == null) {
                          return const SizedBox.shrink();
                        }

                        final dims = controller.playerPool.dimsFor(bvid);
                        final vw = dims.$1 ??
                            controller.playerPool.activeWidth ??
                            controller.player.width ??
                            0;
                        final vh = dims.$2 ??
                            controller.playerPool.activeHeight ??
                            controller.player.height ??
                            0;
                        final videoLandscape = vw > 0 && vh > 0 && vw > vh;

                        final Widget fittedVideo;
                        if (lifted && vw > 0 && vh > 0) {
                          // 面板打开时把完整画面缩进上方区域，
                          // 横屏/竖屏/方屏都按真实比例居中显示。
                          fittedVideo = Center(
                            child: AspectRatio(
                              aspectRatio: vw / vh,
                              child: Video(
                                controller: videoController,
                                controls: NoVideoControls,
                                fit: BoxFit.contain,
                                pauseUponEnteringBackgroundMode: false,
                              ),
                            ),
                          );
                        } else {
                          final video = Video(
                            controller: videoController,
                            controls: NoVideoControls,
                            fit: videoLandscape
                                ? BoxFit.contain
                                : BoxFit.cover,
                            pauseUponEnteringBackgroundMode: false,
                          );

                          // 横屏视频用 AspectRatio 只占自己的画面带，
                          // 不再让 Video 在全屏里 contain 出黑色上下边。
                          final videoChild = videoLandscape
                              ? Center(
                                  child: Transform.translate(
                                    offset: Offset(0, -height * 0.08),
                                    child: AspectRatio(
                                      aspectRatio: vw / vh,
                                      child: video,
                                    ),
                                  ),
                                )
                              : video;

                          fittedVideo = Stack(
                            fit: StackFit.expand,
                            children: [
                              if (videoLandscape)
                                const ColoredBox(color: Colors.black),
                              videoChild,
                            ],
                          );
                        }

                        return IgnorePointer(
                          child: Align(
                            alignment: Alignment.topCenter,
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 280),
                              curve: Curves.easeOutCubic,
                              width: width,
                              height: videoAreaHeight,
                              child: fittedVideo,
                            ),
                          ),
                        );
                      }),
                      Obx(() {
                        if (controller.currentIndex.value != widget.index ||
                            !controller.ready.value ||
                            controller.videoController == null) {
                          return const SizedBox.shrink();
                        }

                        final cid = _cid;

                        if (cid == null || cid <= 0) {
                          return const SizedBox.shrink();
                        }

                        final danmakuHeight = videoAreaHeight - danmakuTop;
                        if (danmakuHeight <= 0) {
                          return const SizedBox.shrink();
                        }

                        return AnimatedPositioned(
                          duration: const Duration(milliseconds: 280),
                          curve: Curves.easeOutCubic,
                          left: 0,
                          right: 0,
                          top: danmakuTop,
                          bottom: liftedHeight,
                          child: IgnorePointer(
                            child: Obx(
                              () => AnimatedOpacity(
                                opacity: controller.player
                                            .enableShowDanmaku
                                            .value
                                        ? controller.player.danmakuOpacity.value
                                        : 0,
                                duration: const Duration(milliseconds: 100),
                                child: PlDanmaku(
                                  cid: cid,
                                  playerController: controller.player,
                                  isPipMode: false,
                                  isFullScreen: false,
                                  isFileSource: false,
                                  positionStream:
                                      controller.playerPool.positionStream,
                                  playingStream:
                                      controller.playerPool.playingStream,
                                  currentPosition: () =>
                                      controller.playerPool.activePosition,
                                  currentPlaying: () =>
                                      controller.playerPool.isPlaying.value,
                                ),
                              ),
                            ),
                          ),
                        );
                      }),
                      // 视频抬到上方看评论区/UP 投稿时不再叠半透明黑渐变，
                      // 让画面保持正常亮度。
                      if (!_immersive && !lifted)
                        Positioned.fill(
                        child: IgnorePointer(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.black.withValues(alpha: 0.18),
                                  Colors.transparent,
                                  Colors.black.withValues(alpha: 0.65),
                                ],
                                stops: const [0, 0.55, 1],
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (!_immersive && !_seeking)
                      Positioned(
                        left: 16,
                        right: 76,
                        // 作者、头像、关注信息和标题紧贴进度条上方，避免过度上移。
                        bottom: progressBottom + (compact ? 54 : 62),
                        child: Obx(() {
                          final _ = _meta.ownerVersion.value;
                          final face = _meta.ownerFace;
                          final name = _meta.ownerName;
                          final fans = _meta.ownerFans;
                          final ownerMid = _meta.ownerMid;

                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                children: [
                                  GestureDetector(
                                    onTap: () {
                                      if (ownerMid > 0) {
                                        Get.toNamed(
                                          '/member?mid=$ownerMid',
                                        );
                                      }
                                    },
                                    child: ClipOval(
                                      child: face.isNotEmpty
                                          ? NetworkImgLayer(
                                              src: face,
                                              width: 36,
                                              height: 36,
                                              type: ImageType.avatar,
                                            )
                                          : Container(
                                              width: 36,
                                              height: 36,
                                              color: Colors.white24,
                                              child: const Icon(
                                                Icons.person,
                                                color: Colors.white70,
                                                size: 22,
                                              ),
                                            ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Flexible(
                                    child: GestureDetector(
                                      onTap: () {
                                        if (ownerMid > 0) {
                                          Get.toNamed(
                                            '/member?mid=$ownerMid',
                                          );
                                        }
                                      },
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Flexible(
                                                child: Text(
                                                  name.isEmpty ? 'UP主' : name,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    color: Colors.white,
                                                    fontSize:
                                                        compact ? 14 : 16,
                                                    fontWeight:
                                                        FontWeight.w600,
                                                  ),
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Obx(() {
                                                final _ =
                                                    _meta.followVersion.value;
                                                final followed = _meta.followed;
                                                final loading =
                                                    controller.following.value;

                                                return Material(
                                                  color: followed
                                                      ? Colors.white24
                                                      : primary,
                                                  borderRadius:
                                                      BorderRadius.circular(14),
                                                  child: InkWell(
                                                    onTap: loading
                                                        ? null
                                                        : controller
                                                            .toggleFollow,
                                                    borderRadius:
                                                        BorderRadius.circular(14),
                                                    child: Padding(
                                                      padding:
                                                          const EdgeInsets
                                                              .symmetric(
                                                        horizontal: 10,
                                                        vertical: 4,
                                                      ),
                                                      child: loading
                                                          ? const SizedBox(
                                                              width: 12,
                                                              height: 12,
                                                              child:
                                                                  CircularProgressIndicator(
                                                                strokeWidth: 2,
                                                                color:
                                                                    Colors.white,
                                                              ),
                                                            )
                                                          : Text(
                                                              followed
                                                                  ? '已关注'
                                                                  : '关注',
                                                              style:
                                                                  const TextStyle(
                                                                color:
                                                                    Colors.white,
                                                                fontSize: 12,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w600,
                                                              ),
                                                            ),
                                                    ),
                                                  ),
                                                );
                                              }),
                                            ],
                                          ),
                                          if (fans > 0)
                                            Text(
                                              _formatFans(fans),
                                              style: const TextStyle(
                                                color: Colors.white70,
                                                fontSize: 12,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Text(
                                widget.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: compact ? 13 : 15,
                                ),
                              ),
                            ],
                          );
                        }),
                      ),
                      if (!_immersive)
                      Positioned(
                        right: 8,
                        bottom: landscape
                            ? 66
                            : (compact ? 128 : 148),
                        child: Obx(() {
                          final _ = _meta.statsVersion.value;
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _FeedIconButton(
                                icon: _meta.liked
                                    ? FontAwesomeIcons.solidThumbsUp
                                    : FontAwesomeIcons.thumbsUp,
                                active: _meta.liked,
                                loading: controller.liking.value,
                                activeColor: primary,
                                label: controller.formatCount(
                                  _meta.likeCount,
                                ),
                                onTap: controller.toggleLike,
                              ),
                              SizedBox(height: compact ? 10 : 17),
                              _FeedIconButton(
                                icon: Icons.mode_comment_outlined,
                                activeColor: primary,
                                label: controller.formatCount(
                                  _meta.replyCount,
                                ),
                                onTap: _showComments,
                              ),
                              SizedBox(height: compact ? 10 : 17),
                              _FeedIconButton(
                                icon: FontAwesomeIcons.b,
                                active: _meta.coined,
                                loading: controller.coining.value,
                                activeColor: primary,
                                label: controller.formatCount(
                                  _meta.coinCount,
                                ),
                                onTap: _showCoinSheet,
                              ),
                              SizedBox(height: compact ? 10 : 17),
                              _FeedIconButton(
                                icon: _meta.faved
                                    ? FontAwesomeIcons.solidStar
                                    : FontAwesomeIcons.star,
                                active: _meta.faved,
                                loading: controller.faving.value,
                                activeColor: primary,
                                iconOffset: const Offset(-3, 0),
                                label: controller.formatCount(
                                  _meta.favCount,
                                ),
                                onTap: controller.toggleFav,
                              ),
                              SizedBox(height: compact ? 10 : 17),
                              _FeedIconButton(
                                icon: FontAwesomeIcons.shareFromSquare,
                                activeColor: primary,
                                label: controller.formatCount(
                                  _meta.shareCount,
                                ),
                                onTap: _shareVideo,
                              ),
                            ],
                          );
                        }),
                      ),
                      Obx(() {
                        final pool = controller.playerPool;
                        final bvid = _meta.bvid;
                        final paused = controller.currentIndex.value == widget.index &&
                            controller.ready.value &&
                            pool.activeBvid.value == bvid &&
                            !pool.isPlaying.value;
                        if (!paused) return const SizedBox.shrink();
                        return Align(
                          alignment: Alignment.topCenter,
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 280),
                            curve: Curves.easeOutCubic,
                            width: width,
                            height: videoAreaHeight,
                            child: Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Image.asset(
                                    'assets/images/vertical_pause.webp',
                                    width: 96,
                                    height: 98,
                                    filterQuality: FilterQuality.medium,
                                  ),
                                  const SizedBox(height: 8),
                                  Obx(
                                    () => Text(
                                      '${_formatPauseTime(pool.positionSec.value)}/${_formatPauseTime(controller.currentDurationSec())}',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 16,
                                        fontWeight: FontWeight.w600,
                                        shadows: [
                                          Shadow(
                                            color: Colors.black54,
                                            blurRadius: 4,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      }),
                      if (_speedBoostActive)
                        Positioned(
                          top: 80,
                          left: 0,
                          right: 0,
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black54,
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                '${_boostSpeed.toStringAsFixed(1)}倍速中',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 19,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                        ),
                      // 缓冲中改为底部进度条闪烁，不再显示「加载中...」
                      const SizedBox.shrink(),
                      if (_seeking && controller.player.showSeekPreview)
                        Positioned(
                          key: const ValueKey('vertical-feed-seek-preview'),
                          left: 0,
                          right: 0,
                          bottom: progressBottom + 32,
                          height: 128,
                          child: IgnorePointer(
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                buildSeekPreviewWidget(
                                  controller.player,
                                  () => Size(width, height),
                                  () => mounted,
                                ),
                                Positioned(
                                  bottom: 0,
                                  child: Obx(() {
                                    final player = controller.player;
                                    return Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 9,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.black.withValues(
                                          alpha: 0.72,
                                        ),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        '${_formatDuration(controller.feedSeekPreviewSec.value)} / ${_formatDuration(controller.currentDurationSec())}',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    );
                                  }),
                                ),
                              ],
                            ),
                          ),
                        ),
                      Positioned(
                        key: const ValueKey('vertical-feed-progress'),
                        left: 12,
                        right: 12,
                        bottom: progressSliderBottom,
                        child: Obx(() {
                          final player = controller.player;
                          final pool = controller.playerPool;
                          if (controller.currentIndex.value != widget.index) {
                            return const SizedBox(
                              height: _feedProgressBarHeight,
                            );
                          }
                          // 优先用池的进度（方案B真实播放源）
                          final duration = controller.currentDurationSec();
                          final error = controller.videoError.value;
                          final loading = error == null &&
                              (!controller.ready.value ||
                                  pool.isBuffering.value ||
                                  duration <= 0);
                          if (loading) {
                            return const SizedBox(
                              height: _feedProgressBarHeight,
                              child: _FeedProgressLoadingBar(),
                            );
                          }
                          if (error != null || duration <= 0) {
                            return const SizedBox(
                              height: _feedProgressBarHeight,
                            );
                          }
                          final progress = pool.activeBvid.value != null
                              ? pool.positionSec.value
                              : player.progress;
                          final buffered = player.buffered.value;

                          final immersiveProgressBar = SizedBox(
                            // 沉浸模式使用 PiliPlus 原生 ProgressBar。
                            // 保持与普通 Slider 相同高度，使进度线垂直位置一致。
                            height: _feedProgressBarHeight,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 5),
                              child: ProgressBar(
                                key: const ValueKey('vertical-feed-progress-bar'),
                                progress: progress,
                                buffered: buffered,
                                total: duration,
                                progressBarColor: Colors.white,
                                baseBarColor: Colors.white24,
                                bufferedBarColor: Colors.white38,
                                thumbColor: Colors.white,
                                thumbGlowColor: Colors.white.withValues(
                                  alpha: 0.25,
                                ),
                                barHeight: 2,
                                thumbRadius: 5,
                                thumbGlowRadius: 10,
                                onDragStart: _onProgressDragStart,
                                onDragUpdate: _onProgressDragUpdate,
                                onDragEnd: _onProgressDragEnd,
                                onSeek: _onProgressSeek,
                              ),
                            ),
                          );

                          if (_immersive) {
                            return immersiveProgressBar;
                          }

                          return SizedBox(
                            height: _feedProgressBarHeight,
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 2,
                                thumbShape: const RoundSliderThumbShape(
                                  enabledThumbRadius: 5,
                                ),
                                overlayShape: const RoundSliderOverlayShape(
                                  overlayRadius: 10,
                                ),
                                activeTrackColor: Colors.white,
                                inactiveTrackColor: Colors.white24,
                                secondaryActiveTrackColor: Colors.white38,
                                thumbColor: Colors.white,
                              ),
                              child: Slider(
                                min: 0,
                                max: (duration > 0 ? duration : 1).toDouble(),
                                value: (_seeking
                                        ? controller.feedSeekPreviewSec.value
                                        : progress)
                                    .clamp(0, duration)
                                    .toDouble(),
                                secondaryTrackValue: buffered
                                    .clamp(0, duration)
                                    .toDouble(),
                                onChangeStart: _onSeekStart,
                                onChanged: _onSeekUpdate,
                                onChangeEnd: _onSeekEnd,
                              ),
                            ),
                          );
                        }),
                      ),
                    ],
                  ),
                ),
                ),
              ),

              // 评论、投币、播放设置面板。
              // 评论面板仅在打开时创建，关闭后立即从 Widget 树移除。
              Obx(() {
                if (controller.currentIndex.value != widget.index) {
                  return const SizedBox.shrink();
                }

                return Stack(
                  children: [
                    IgnorePointer(
                      ignoring: _panel == 0,
                      child: AnimatedOpacity(
                        opacity: _panel == 0 ? 0 : 1,
                        duration: const Duration(milliseconds: 220),
                        child: GestureDetector(
                          onTap: _closePanel,
                          behavior: HitTestBehavior.opaque,
                          child: Container(
                            // 评论区只保留点击空白关闭，不再用黑色蒙层压暗视频。
                            color: _panel == 3
                                ? Colors.transparent
                                : Colors.black54,
                          ),
                        ),
                      ),
                    ),
                    IgnorePointer(
                      ignoring: _panel != 1,
                      child: AnimatedSlide(
                        offset: _panel == 1
                            ? Offset.zero
                            : const Offset(0, 1),
                        duration: const Duration(milliseconds: 260),
                        curve: Curves.easeOutCubic,
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: _buildSettingsPanel(scheme),
                        ),
                      ),
                    ),
                    IgnorePointer(
                      ignoring: _panel != 2,
                      child: AnimatedSlide(
                        offset: _panel == 2
                            ? Offset.zero
                            : const Offset(0, 1),
                        duration: const Duration(milliseconds: 260),
                        curve: Curves.easeOutCubic,
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: _buildCoinPanel(scheme),
                        ),
                      ),
                    ),

                    if (_panel == 3)
                      TweenAnimationBuilder<Offset>(
                        tween: Tween<Offset>(
                          begin: const Offset(0, 1),
                          end: Offset.zero,
                        ),
                        duration: const Duration(milliseconds: 280),
                        curve: Curves.easeOutCubic,
                        builder: (context, offset, child) {
                          return FractionalTranslation(
                            translation: offset,
                            child: child,
                          );
                        },
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: SizedBox(
                            height: commentPanelHeight,
                            child: _CommentSheet(
                              key: _commentKey,
                              aid: controller.currentItem?.aid ?? 0,
                              scheme: scheme,
                              onClose: _closePanel,
                              onOpenReplyReply: _openReplyReply,
                              upMid: Int64(controller.ownerMid.value),
                              onReply: ([item]) => _openReplyEditor(
                                replyItem: item,
                                onPosted: (info) {
                                  _commentKey.currentState?.insertReply(info);
                                },
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              }),

              ],
            ),
        );
      },
    );
  }
}

class _CoinChoice extends StatelessWidget {
  const _CoinChoice({
    required this.label,
    required this.onTap,
    required this.scheme,
  });

  final String label;
  final VoidCallback onTap;
  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    final isDark = scheme.brightness == Brightness.dark;
    final bg = isDark
        ? const Color(0xFF3A3A3C)
        : scheme.surfaceContainerHighest;
    final fg = isDark ? Colors.white : scheme.onSurface;
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 18),
          child: Column(
            children: [
              Icon(
                Icons.monetization_on,
                color: scheme.primary,
                size: 32,
              ),
              const SizedBox(height: 8),
              Text(
                label,
                style: TextStyle(color: fg),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CommentSheet extends StatefulWidget {
  const _CommentSheet({
    super.key,
    required this.aid,
    required this.scheme,
    required this.onClose,
    required this.onOpenReplyReply,
    required this.upMid,
    this.onReply,
  });

  final int aid;
  final ColorScheme scheme;
  final VoidCallback onClose;
  final void Function(ReplyInfo item, int? id) onOpenReplyReply;
  final Int64 upMid;
  final void Function([ReplyInfo? replyItem])? onReply;

  @override
  State<_CommentSheet> createState() => _CommentSheetState();
}

class _CommentSheetState extends State<_CommentSheet> {
  final List<ReplyInfo> _replies = [];
  final ScrollController _scrollController = ScrollController();
  final ListController _listController = ListController();

  // _loading 只表示分页加载；刷新交给 RefreshIndicator 展示，
  // 不再让列表底部的加载状态跟着刷新一起闪动。
  bool _loading = false;
  bool _refreshing = false;
  bool _initialLoading = false;
  String? _error;

  String? _nextOffset;
  bool _ended = false;

  // 每次请求都有独立编号，旧请求不能覆盖新视频或新排序的数据。
  int _requestGeneration = 0;
  int _activeAid = 0;

  Mode _mode = Mode.MAIN_LIST_HOT;

  @override
  void initState() {
    super.initState();
    _activeAid = widget.aid;
    _scrollController.addListener(_onScroll);

    if (widget.aid > 0) {
      _initialLoading = true;
      _load(refresh: true);
    }
  }

  @override
  void didUpdateWidget(covariant _CommentSheet oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (widget.aid != oldWidget.aid) {
      // 视频改变：令旧请求失效，并清理上一条视频的评论状态。
      _requestGeneration++;
      _activeAid = widget.aid;

      _replies.clear();
      _nextOffset = null;
      _ended = false;
      _error = null;
      _loading = false;
      _refreshing = false;
      _initialLoading = widget.aid > 0;

      if (widget.aid > 0) {
        _load(refresh: true);
      }
    }
  }

  @override
  void dispose() {
    _requestGeneration++;
    _scrollController
      ..removeListener(_onScroll)
      ..dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollController.hasClients ||
        _loading ||
        _refreshing ||
        _initialLoading ||
        _ended ||
        widget.aid <= 0) {
      return;
    }

    if (_scrollController.position.extentAfter < 500) {
      _load();
    }
  }

  Future<void> _load({bool refresh = false}) async {
    final aid = widget.aid;
    if (aid <= 0) return;

    if (!refresh && (_loading || _refreshing || _ended)) return;

    final generation = ++_requestGeneration;
    final requestMode = _mode;
    final requestOffset = refresh ? null : _nextOffset;

    if (refresh) {
      _refreshing = true;

      // 只有首次加载且没有旧数据时才显示整块加载占位。
      // 已有评论时保留原列表，避免刷新过程中内容闪空。
      if (_replies.isEmpty && !_initialLoading) {
        setState(() => _initialLoading = true);
      }
    } else {
      setState(() => _loading = true);
    }

    try {
      final res = await ReplyGrpc.mainList(
        oid: aid,
        type: 1,
        mode: requestMode,
        offset: requestOffset,
      );

      if (!mounted ||
          generation != _requestGeneration ||
          aid != widget.aid ||
          aid != _activeAid) {
        return;
      }

      if (res case Success(:final response)) {
        final incoming = response.replies;

        setState(() {
          _refreshing = false;
          _initialLoading = false;
          _loading = false;

          if (refresh) {
            // 只在新数据成功返回后替换列表，期间始终保留旧评论。
            _replies.clear();
            if (response.hasUpTop()) {
              _replies.add(response.upTop);
            }
            final existingIds = _replies.map((e) => e.id).toSet();
            for (final reply in incoming) {
              if (existingIds.add(reply.id)) {
                _replies.add(reply);
              }
            }
          } else {
            // 分页去重，避免接口返回重复评论。
            final existingIds = _replies.map((e) => e.id).toSet();
            for (final reply in incoming) {
              if (existingIds.add(reply.id)) {
                _replies.add(reply);
              }
            }
          }

          final nextOffset = response.paginationReply.nextOffset;
          _ended = response.cursor.isEnd ||
              nextOffset.isEmpty ||
              nextOffset == requestOffset;
          _nextOffset = nextOffset;
          _error = null;
        });
      } else if (res case Error(:final errMsg)) {
        setState(() {
          _refreshing = false;
          _initialLoading = false;
          _loading = false;
          _error = errMsg ?? '加载失败';
        });
      } else {
        setState(() {
          _refreshing = false;
          _initialLoading = false;
          _loading = false;
        });
      }
    } catch (e) {
      if (!mounted || generation != _requestGeneration) return;

      setState(() {
        _refreshing = false;
        _initialLoading = false;
        _loading = false;
        _error = e.toString();
      });
    }
  }

  void _toggleSort() {
    setState(() {
      _mode = _mode == Mode.MAIN_LIST_HOT
          ? Mode.MAIN_LIST_TIME
          : Mode.MAIN_LIST_HOT;
    });

    // 排序刷新时，旧列表继续显示，直到新排序数据完整返回。
    _load(refresh: true);
  }

  void insertReply(ReplyInfo info) {
    if (!mounted) return;

    setState(() {
      _replies.removeWhere((e) => e.id == info.id);
      _replies.insert(0, info);
    });
  }

  void removeReply(ReplyInfo item, int? subIndex) {
    if (!mounted) return;

    setState(() {
      _replies.removeWhere((e) => e.id == item.id);
    });
  }

  @override
  Widget build(BuildContext context) {
    final baseTheme = Theme.of(context);
    final isDark = baseTheme.brightness == Brightness.dark;
    final panelBackground =
        isDark ? const Color(0xFF1A1B20) : baseTheme.colorScheme.surface;
    final panelSurface = panelBackground;
    final panelDivider = isDark
        ? const Color(0xFF29292D)
        : baseTheme.colorScheme.outlineVariant;

    final panelScheme = baseTheme.colorScheme.copyWith(
      surface: panelBackground,
      onSurface: isDark ? Colors.white : baseTheme.colorScheme.onSurface,
      onSurfaceVariant: isDark
          ? const Color(0xFFCACAD0)
          : baseTheme.colorScheme.onSurfaceVariant,
      outline:
          isDark ? const Color(0xFF9A9AA0) : baseTheme.colorScheme.outline,
      outlineVariant: panelDivider,
    );

    final panelTextTheme = baseTheme.textTheme.apply(
      bodyColor: panelScheme.onSurface,
      displayColor: panelScheme.onSurface,
    );

    final panelTheme = baseTheme.copyWith(
      brightness: isDark ? Brightness.dark : Brightness.light,
      colorScheme: panelScheme,
      scaffoldBackgroundColor: panelBackground,
      canvasColor: panelBackground,
      cardColor: panelSurface,
      dividerColor: panelDivider,
      textTheme: panelTextTheme,
      primaryTextTheme: baseTheme.primaryTextTheme.apply(
        bodyColor: panelScheme.onSurface,
        displayColor: panelScheme.onSurface,
      ),
      iconTheme: baseTheme.iconTheme.copyWith(
        color: panelScheme.onSurfaceVariant,
      ),
      dividerTheme: baseTheme.dividerTheme.copyWith(
        color: panelDivider,
      ),
      bottomSheetTheme: baseTheme.bottomSheetTheme.copyWith(
        backgroundColor: panelSurface,
      ),
      dialogTheme: baseTheme.dialogTheme.copyWith(
        backgroundColor: panelSurface,
        titleTextStyle: panelTextTheme.titleLarge?.copyWith(
          color: panelScheme.onSurface,
        ),
        contentTextStyle: panelTextTheme.bodyMedium?.copyWith(
          color: panelScheme.onSurface,
        ),
      ),
      popupMenuTheme: baseTheme.popupMenuTheme.copyWith(
        color: panelSurface,
        textStyle: panelTextTheme.bodyMedium?.copyWith(
          color: panelScheme.onSurface,
        ),
      ),
    );

    // 直接沿用系统二级回复 BottomSheet 的形状设置；未自定义时，
    // 按 Material 2/3 的默认顶部圆角分别回退，避免两层圆角不一致。
    // 一级评论与二级统一为直角，背景 #1A1B20
    const panelShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.zero,
    );

    // 评论项使用稳定 ID，配合 SuperSliverList 的 ListController，
    // 刷新/排序时尽量复用已有列表元素，减少整屏闪动。
    return Theme(
      data: panelTheme,
      child: Material(
        color: panelBackground,
        shape: panelShape,
        clipBehavior: Clip.antiAlias,
        child: Stack(
          children: [
            Column(
              children: [
                const SizedBox(height: 10),
                Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: panelScheme.onSurface.withValues(alpha: 0.28),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),

                // 使用 Stack 将标题放在整个面板的几何中心，
                // 不再受左右按钮宽度不同的影响。
                SizedBox(
                  height: 44,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          style: TextButton.styleFrom(
                            foregroundColor: panelScheme.primary,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: _toggleSort,
                          child: Text(
                            _mode == Mode.MAIN_LIST_HOT ? '最热' : '最新',
                            style: TextStyle(
                              color: panelScheme.primary,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ),
                      Center(
                        child: IgnorePointer(
                          child: Text(
                            '评论',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: panelScheme.onSurface,
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: IconButton(
                          tooltip: '关闭评论',
                          onPressed: widget.onClose,
                          icon: Icon(
                            Icons.close,
                            color: panelScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Divider(
                  height: 1,
                  color: panelDivider,
                ),
                Expanded(
                  child: widget.aid <= 0
                      ? Center(
                          child: Text(
                            '暂无视频信息',
                            style: TextStyle(
                              color: panelScheme.onSurfaceVariant,
                            ),
                          ),
                        )
                      : _initialLoading && _replies.isEmpty
                          ? Center(
                              child: CircularProgressIndicator(
                                color: panelScheme.primary,
                              ),
                            )
                          : _error != null && _replies.isEmpty
                              ? Center(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        _error!,
                                        style: TextStyle(
                                          color: panelScheme.onSurfaceVariant,
                                        ),
                                        textAlign: TextAlign.center,
                                      ),
                                      TextButton(
                                        onPressed: () =>
                                            _load(refresh: true),
                                        child: const Text('重试'),
                                      ),
                                    ],
                                  ),
                                )
                              : refreshIndicator(
                                  onRefresh: () => _load(refresh: true),
                                  child: CustomScrollView(
                                    controller: _scrollController,
                                    physics:
                                        const AlwaysScrollableScrollPhysics(),
                                    slivers: [
                                      SliverPadding(
                                        padding: const EdgeInsets.only(
                                          bottom: 88,
                                        ),
                                        sliver: SuperSliverList.builder(
                                          listController: _listController,
                                          itemBuilder: (context, index) {
                                            if (index == _replies.length) {
                                              return Padding(
                                                padding: const EdgeInsets.all(16),
                                                child: Center(
                                                  child: _loading
                                                      ? const SizedBox(
                                                          width: 22,
                                                          height: 22,
                                                          child: CircularProgressIndicator(
                                                            strokeWidth: 2,
                                                          ),
                                                        )
                                                      : TextButton(
                                                          onPressed: () => _load(),
                                                          child: const Text(
                                                            '加载更多',
                                                          ),
                                                        ),
                                                ),
                                              );
                                            }

                                            final reply = _replies[index];
                                            return ReplyItemGrpc(
                                              key: ValueKey<int>(
                                                reply.id.toInt(),
                                              ),
                                              replyItem: reply,
                                              replyLevel: 1,
                                              upMid: widget.upMid,
                                              replyReply:
                                                  widget.onOpenReplyReply,
                                              onReply: (item) {
                                                widget.onReply?.call(item);
                                              },
                                              onDelete: (item, subIndex) {
                                                removeReply(item, subIndex);
                                              },
                                              needsDivider: true,
                                            );
                                          },
                                          itemCount: _replies.length +
                                              (!_ended ? 1 : 0),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                ),
              ],
            ),
            Positioned(
              right: 16,
              bottom: 16 + MediaQuery.paddingOf(context).bottom,
              child: FloatingActionButton(
                heroTag: 'vf_reply_fab',
                backgroundColor: panelScheme.primary,
                foregroundColor: panelScheme.onPrimary,
                onPressed: () => widget.onReply?.call(),
                child: const Icon(Icons.reply_rounded),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FeedIconButton extends StatelessWidget {
  const _FeedIconButton({
    required this.icon,
    required this.onTap,
    this.active = false,
    this.loading = false,
    this.label,
    this.activeColor,
    this.iconOffset = Offset.zero,
  });

  final IconData icon;
  final VoidCallback onTap;
  final bool active;
  final bool loading;
  final String? label;
  final Color? activeColor;
  final Offset iconOffset;

  @override
  Widget build(BuildContext context) {
    final color = active
        ? (activeColor ?? Theme.of(context).colorScheme.primary)
        : Colors.white;

    return Material(
      color: Colors.transparent,
      child: InkResponse(
        onTap: loading ? null : onTap,
        radius: 28,
        child: SizedBox(
          width: 52,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 48,
                height: 40,
                child: Center(
                  child: loading
                      ? const SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : Transform.translate(
                          offset: iconOffset,
                          child: Icon(
                            icon,
                            color: color,
                            size: 28,
                            shadows: const [
                              Shadow(
                                color: Colors.black,
                                blurRadius: 5,
                              ),
                            ],
                          ),
                        ),
                ),
              ),
              if (label != null && label!.isNotEmpty)
                Text(
                  label!,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    height: 1.1,
                    shadows: [
                      Shadow(
                        color: Colors.black,
                        blurRadius: 4,
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UpVideosSheet extends StatelessWidget {
  const _UpVideosSheet({required this.controller});

  final VerticalFeedController controller;

  static String _formatDuration(int seconds) {
    if (seconds <= 0) return '';
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    final s = seconds % 60;
    String two(int value) => value.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    final media = MediaQuery.of(context);
    final sheetHeight = media.size.height * _commentPanelHeightFactor;
    final bottomInset = media.padding.bottom;
    return Container(
      height: sheetHeight,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1C1C1E) : scheme.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
      ),
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: scheme.onSurface.withValues(alpha: 0.25),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Expanded(
              child: Obx(() {
                final items = controller.videos;
                final currentIndex = controller.currentIndex.value;
                return Column(
                  children: [
                    _buildHeader(context, scheme),
                    Expanded(
                      child: NotificationListener<ScrollNotification>(
                        onNotification: (notification) {
                          if (notification.metrics.extentAfter < 280 &&
                              controller.upHasMore &&
                              !controller.loading.value &&
                              controller.error.value == null) {
                            unawaited(controller.loadMore());
                          }
                          return false;
                        },
                        child: CustomScrollView(
                          slivers: [
                            SliverPadding(
                              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                              sliver: SliverGrid(
                                gridDelegate:
                                    const SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: 2,
                                  mainAxisSpacing: 12,
                                  crossAxisSpacing: 10,
                                  childAspectRatio: 0.9,
                                ),
                                delegate: SliverChildBuilderDelegate(
                                  (context, index) => _buildVideoCard(
                                    context,
                                    scheme,
                                    items[index],
                                    index,
                                    currentIndex,
                                  ),
                                  childCount: items.length,
                                ),
                              ),
                            ),
                            SliverToBoxAdapter(
                              child: Padding(
                                padding: const EdgeInsets.only(bottom: 24),
                                child: controller.loading.value
                                    ? const Center(
                                        child: Padding(
                                          padding: EdgeInsets.all(10),
                                          child: SizedBox(
                                            width: 22,
                                            height: 22,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          ),
                                        ),
                                      )
                                    : controller.error.value != null
                                        ? Center(
                                            child: TextButton(
                                              onPressed: () =>
                                                  unawaited(controller.loadMore()),
                                              child: const Text('加载失败，点击重试'),
                                            ),
                                          )
                                        : controller.upHasMore
                                            ? Center(
                                                child: TextButton(
                                                  onPressed: () => unawaited(
                                                    controller.loadMore(),
                                                  ),
                                                  child: const Text('加载更多'),
                                                ),
                                              )
                                            : Center(
                                                child: Text(
                                                  '已加载全部投稿',
                                                  style: TextStyle(
                                                    color:
                                                        scheme.onSurfaceVariant,
                                                    fontSize: 12,
                                                  ),
                                                ),
                                              ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context, ColorScheme scheme) {
    final face = controller.ownerFace.value;
    final name = controller.upDisplayName;
    final followed = controller.followed.value;
    final following = controller.following.value;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 12),
      child: Row(
        children: [
          ClipOval(
            child: face.isNotEmpty
                ? NetworkImgLayer(
                    src: face,
                    width: 44,
                    height: 44,
                    type: ImageType.avatar,
                  )
                : Container(
                    width: 44,
                    height: 44,
                    color: scheme.onSurface.withValues(alpha: 0.12),
                    child: Icon(
                      Icons.person,
                      color: scheme.onSurfaceVariant,
                      size: 26,
                    ),
                  ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: scheme.onSurface,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    GestureDetector(
                      onTap: following
                          ? null
                          : () => unawaited(controller.toggleFollow()),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: followed
                              ? scheme.onSurface.withValues(alpha: 0.1)
                              : scheme.primary,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          followed ? '已关注' : '关注',
                          style: TextStyle(
                            color: followed
                                ? scheme.onSurfaceVariant
                                : scheme.onPrimary,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '${controller.formatCount(controller.ownerFans.value)}粉丝 · '
                  '${controller.upTotalCount}投稿',
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(-1),
            child: const Text('进入空间'),
          ),
        ],
      ),
    );
  }

  Widget _buildVideoCard(
    BuildContext context,
    ColorScheme scheme,
    RcmdVideoItemAppModel item,
    int index,
    int currentIndex,
  ) {
    final cover = item.cover;
    final duration = _formatDuration(item.duration);
    final view = item.stat.view ?? 0;
    final isCurrent = index == currentIndex;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => Navigator.of(context).pop(index),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (cover != null && cover.isNotEmpty)
                    LayoutBuilder(
                      builder: (context, constraints) => NetworkImgLayer(
                        src: cover,
                        width: constraints.maxWidth,
                        height: constraints.maxHeight,
                      ),
                    )
                  else
                    ColoredBox(
                      color: scheme.onSurface.withValues(alpha: 0.1),
                      child: Icon(
                        Icons.movie_outlined,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  if (view > 0)
                    Positioned(
                      left: 6,
                      bottom: 6,
                      child: _UpBadge(
                        icon: Icons.play_arrow_rounded,
                        text: controller.formatCount(view),
                      ),
                    ),
                  if (duration.isNotEmpty)
                    Positioned(
                      right: 6,
                      bottom: 6,
                      child: _UpBadge(text: duration),
                    ),
                  if (isCurrent)
                    Positioned(
                      left: 6,
                      top: 6,
                      child: _UpBadge(
                        text: '播放中',
                        color: scheme.primary,
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            item.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: 13,
              height: 1.3,
            ),
          ),
        ],
      ),
    );
  }
}

class _UpBadge extends StatelessWidget {
  const _UpBadge({required this.text, this.icon, this.color});

  final String text;
  final IconData? icon;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: color ?? Colors.black.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: Colors.white),
            const SizedBox(width: 2),
          ],
          Text(
            text,
            style: const TextStyle(color: Colors.white, fontSize: 10),
          ),
        ],
      ),
    );
  }
}

/// 竖屏视频加载时的进度条动画：白线从中间向两侧展开，再淡出重来。
class _FeedProgressLoadingBar extends StatefulWidget {
  const _FeedProgressLoadingBar();

  @override
  State<_FeedProgressLoadingBar> createState() =>
      _FeedProgressLoadingBarState();
}

class _FeedProgressLoadingBarState extends State<_FeedProgressLoadingBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1000),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: _feedProgressBarHeight,
      child: Align(
        alignment: Alignment.center,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5),
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, child) {
              final t = _controller.value;
              final grow = (t / 0.72).clamp(0.0, 1.0).toDouble();
              final widthFactor = Curves.easeOutCubic.transform(grow);
              final opacity = t < 0.72
                  ? 1.0
                  : (1 - (t - 0.72) / 0.28).clamp(0.0, 1.0).toDouble();
              return SizedBox(
                height: 2,
                width: double.infinity,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    const ColoredBox(color: Colors.white24),
                    Align(
                      alignment: Alignment.center,
                      child: Opacity(
                        opacity: opacity,
                        child: FractionallySizedBox(
                          widthFactor: widthFactor,
                          heightFactor: 1,
                          child: const ColoredBox(color: Colors.white),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
