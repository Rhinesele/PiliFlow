import 'package:get/get.dart';

/// 竖屏条目的独立元数据缓存。
///
/// 每个视频（bvid）各自持有响应式字段，页面只订阅自己这一条的数据。
/// 这样切换视频时不会让所有已构建的页面都跟着当前视频的全局状态重建。
///
/// 字段本身用普通变量，按“作者信息 / 互动数据 / 关注状态”分别提供一个
/// 版本号。一次网络响应可以一次性更新多个字段，只触发一次对应区块重建，
/// 避免逐字段赋值造成的连续刷新。
class FeedVideoMeta {
  FeedVideoMeta({required this.bvid});

  final String bvid;

  final ownerVersion = 0.obs;
  final statsVersion = 0.obs;
  final followVersion = 0.obs;

  int likeCount = 0;
  int replyCount = 0;
  int coinCount = 0;
  int favCount = 0;
  int shareCount = 0;

  String ownerFace = '';
  int ownerFans = 0;
  String ownerName = '';
  int ownerMid = 0;

  bool liked = false;
  bool disliked = false;
  bool coined = false;
  bool faved = false;
  bool followed = false;

  bool introLoaded = false;
  bool relationLoaded = false;
  bool ownerLoaded = false;

  void touchOwner() => ownerVersion.value++;

  void touchStats() => statsVersion.value++;

  void touchFollow() => followVersion.value++;

  void applyOwnerCard({required String face, required int fans, String? name}) {
    var changed = false;
    if (face.isNotEmpty && ownerFace != face) {
      ownerFace = face;
      changed = true;
    }
    if (ownerFans != fans) {
      ownerFans = fans;
      changed = true;
    }
    if (name != null && name.isNotEmpty && ownerName != name) {
      ownerName = name;
      changed = true;
    }
    ownerLoaded = true;
    if (changed) touchOwner();
  }
}
