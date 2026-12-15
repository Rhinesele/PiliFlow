import 'package:PiliPlus/models/model_owner.dart';
import 'package:PiliPlus/models/model_video.dart';

final _rcmdReasonSeparator = RegExp(r'\s*[|｜丨]\s*');

bool _hasVerticalReason(String? reason) =>
    reason != null && reason.split(_rcmdReasonSeparator).contains('竖屏');

String? _normalizeRcmdReason(String? reason) {
  if (reason == null) return null;
  final parts = reason
      .split(_rcmdReasonSeparator)
      .where((e) => e.isNotEmpty && e != '竖屏')
      .toList();
  return parts.isEmpty ? null : parts.join(' | ');
}

abstract class BaseRcmdVideoItemModel extends BaseVideoItemModel {
  String? goto;
  String? uri;
  String? rcmdReason;
  /// Whether this recommendation is identified as a portrait video.
  bool isVertical = false;

  // app推荐专属
  int? param;
  String? pgcBadge;
}

class RcmdVideoItemModel extends BaseRcmdVideoItemModel {
  RcmdVideoItemModel.fromJson(Map<String, dynamic> json) {
    aid = json["id"];
    bvid = json["bvid"];
    cid = json["cid"];
    goto = json["goto"];
    uri = json["uri"];
    cover = json["pic"];
    title = json["title"];
    duration = json["duration"];
    pubdate = json["pubdate"];
    owner = Owner.fromJson(json["owner"]);
    stat = Stat.fromJson(json["stat"]);
    isFollowed = json["is_followed"] == 1;
    // rcmdReason = json["rcmd_reason"] != null
    //     ? RcmdReason.fromJson(json["rcmd_reason"])
    //     : RcmdReason(content: '');
    rcmdReason = json["rcmd_reason"]?['content'];
    final dimension = json['dimension'];
    if (dimension is Map) {
      final width = dimension['width'];
      final height = dimension['height'];
      if (width is num && height is num) isVertical = height > width;
    }
    isVertical = isVertical || _hasVerticalReason(rcmdReason);
    rcmdReason = _normalizeRcmdReason(rcmdReason);
  }

  // @override
  // String? get desc => null;
}

// @HiveType(typeId: 2)
// class RcmdReason {
//   RcmdReason({
//     this.reasonType,
//     this.content,
//   });
// //   int? reasonType;
// //   String? content;
//
//   RcmdReason.fromJson(Map<String, dynamic> json) {
//     reasonType = json["reason_type"];
//     content = json["content"] ?? '';
//   }
// }
