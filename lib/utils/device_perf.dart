import 'dart:io' show Platform;

import 'package:device_info_plus/device_info_plus.dart';

/// 低配设备判断：竖屏播放器池据此减少同时解码的路数。
abstract final class DevicePerf {
  static bool _lowEnd = Platform.numberOfProcessors <= 4;

  /// 是否按低配设备处理竖屏播放
  static bool get isLowEnd => _lowEnd;

  /// 应用启动时调用一次；Android 上补充内存/芯片厂商标识判断。
  static Future<void> detect() async {
    if (!Platform.isAndroid) return;
    try {
      final info = await DeviceInfoPlugin().androidInfo;
      final hardware =
          '${info.hardware} ${info.board} ${info.manufacturer} ${info.model}'
              .toLowerCase();
      if (info.isLowRamDevice ||
          info.physicalRamSize <= 4096 ||
          hardware.contains('unisoc') ||
          hardware.contains('spreadtrum') ||
          hardware.contains('ums') ||
          hardware.contains('sc98') ||
          hardware.contains('sc85')) {
        _lowEnd = true;
      }
    } catch (_) {}
  }
}
