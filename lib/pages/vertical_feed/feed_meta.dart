import 'package:get/get.dart';

/// 竖屏条目的独立元数据缓存。
///
/// 每个视频（bvid）各自持有响应式字段，页面只订阅自己这一条的数据。
/// 这样切换视频时不会让所有已构建的页面都跟着当前视频的全局状态重建。
class FeedVideoMeta {
  FeedVideoMeta({required this.bvid});

  final String bvid;

  final likeCount = 0.obs;
  final replyCount = 0.obs;
  final coinCount = 0.obs;
  final favCount = 0.obs;
  final shareCount = 0.obs;

  final ownerFace = ''.obs;
  final ownerFans = 0.obs;
  final ownerName = ''.obs;
  final ownerMid = 0.obs;

  final liked = false.obs;
  final disliked = false.obs;
  final coined = false.obs;
  final faved = false.obs;
  final followed = false.obs;

  bool introLoaded = false;
  bool relationLoaded = false;
  bool ownerLoaded = false;

  void applyOwnerCard({required String face, required int fans, String? name}) {
    if (face.isNotEmpty) ownerFace.value = face;
    ownerFans.value = fans;
    if (name != null && name.isNotEmpty) ownerName.value = name;
    ownerLoaded = true;
  }
}
