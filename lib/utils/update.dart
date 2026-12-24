import 'dart:io' show Platform;

import 'package:PiliPlus/build_config.dart';
import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

abstract final class Update {
  static const _maxUpdateCommits = 15;
  static final _fullChangelogLine = RegExp(
    r'^\*{0,2}Full Changelog\*{0,2}\s*[:：]\s*https?://',
    caseSensitive: false,
  );

  // 检查更新
  static Future<void> checkUpdate([bool isAuto = true]) async {
    if (kDebugMode) return;
    SmartDialog.dismiss();
    try {
      final res = await Request().get(
        Api.latestApp,
        options: Options(
          headers: {'user-agent': BrowserUa.mob},
          extra: {'account': const NoAccount()},
        ),
      );
      final raw = res.data;
      if (raw is! List || raw.isEmpty) {
        if (!isAuto) {
          SmartDialog.showToast('检查更新失败，GitHub接口未返回数据，请检查网络');
        }
        return;
      }
      final releases = raw.cast<Map>();
      final data = releases.firstWhere(
        (e) => e['draft'] != true && e['prerelease'] != true,
        orElse: () => releases.first,
      );
      final current = _parseVersion(BuildConfig.versionName);
      final latest = _parseVersion('${data['tag_name']}');
      final bool hasUpdate;
      if (current != null && latest != null) {
        // CI 的构建时间早于 Release 创建时间，不能再用时间判断版本新旧，
        // 否则同一个版本也会反复提示更新。优先比较版本标签。
        hasUpdate = _compareVersion(latest, current) > 0;
      } else {
        final int releaseTime =
            DateTime.parse(data['created_at']).millisecondsSinceEpoch ~/ 1000;
        hasUpdate = BuildConfig.buildTime < releaseTime;
      }
      if (!hasUpdate) {
        if (!isAuto) {
          SmartDialog.showToast('已是最新版本');
        }
      } else {
        final latestTag = '${data['tag_name']}';
        final compare = await _fetchCompare(
          BuildConfig.versionName,
          latestTag,
        );
        final commits = compare?.commits ?? const <_UpdateCommit>[];
        final compareUrl = compare?.htmlUrl;
        SmartDialog.show(
          animationType: SmartAnimationType.centerFade_otherSlide,
          builder: (context) {
            final colorScheme = ColorScheme.of(context);
            final rawBody = data['body'];
            final releaseNotes = _cleanReleaseNotes(
              rawBody is String ? rawBody.trim() : '',
            );
            final displayedCommits =
                commits.reversed.take(_maxUpdateCommits).toList();
            final hiddenCount = commits.length - displayedCommits.length;
            final linkUrl =
                compareUrl ?? '${Constants.sourceCodeUrl}/commits/main';
            Widget downloadBtn(String text, {String? ext}) => TextButton(
              onPressed: () => onDownload(data, ext: ext),
              child: Text(text),
            );
            return AlertDialog(
              title: const Text('🎉 发现新版本 '),
              content: SizedBox(
                height: 280,
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        latestTag,
                        style: const TextStyle(fontSize: 20),
                      ),
                      if (releaseNotes.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(releaseNotes),
                      ],
                      if (displayedCommits.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Text(
                          '本次更新（${commits.length} 个提交）',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: colorScheme.primary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        for (final commit in displayedCommits)
                          _buildCommitTile(commit, colorScheme),
                        if (hiddenCount > 0)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              '还有 $hiddenCount 个更早的提交',
                              style: TextStyle(
                                fontSize: 12,
                                color: colorScheme.outline,
                              ),
                            ),
                          ),
                      ],
                      if (releaseNotes.isEmpty && displayedCommits.isEmpty)
                        const Text('该版本暂无更新说明，可点击下方查看提交记录。'),
                      TextButton(
                        onPressed: () => PageUtils.launchURL(linkUrl),
                        child: Text(
                          compareUrl != null
                              ? '查看完整提交对比'
                              : '点此查看完整更新(即commit)内容',
                          style: TextStyle(color: colorScheme.primary),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                if (isAuto)
                  TextButton(
                    onPressed: () {
                      SmartDialog.dismiss();
                      GStorage.setting.put(SettingBoxKey.autoUpdate, false);
                    },
                    child: Text(
                      '不再提醒',
                      style: TextStyle(color: colorScheme.outline),
                    ),
                  ),
                TextButton(
                  onPressed: SmartDialog.dismiss,
                  child: Text(
                    '取消',
                    style: TextStyle(color: colorScheme.outline),
                  ),
                ),
                if (Platform.isWindows) ...[
                  downloadBtn('zip', ext: 'zip'),
                  downloadBtn('exe', ext: 'exe'),
                ] else if (Platform.isLinux) ...[
                  downloadBtn('rpm', ext: 'rpm'),
                  downloadBtn('deb', ext: 'deb'),
                  downloadBtn('targz', ext: 'tar.gz'),
                ] else
                  downloadBtn('Github'),
              ],
            );
          },
        );
      }
    } catch (e) {
      if (kDebugMode) debugPrint('failed to check update: $e');
    }
  }

  // 版本号形如 26.1219.2，也兼容 v1.2.3 这类标签。
  static List<int>? _parseVersion(String? version) {
    if (version == null) return null;
    final match = RegExp(r'^[vV]?(\d+(?:\.\d+)*)').firstMatch(version.trim());
    if (match == null) return null;
    return match.group(1)!.split('.').map(int.parse).toList();
  }

  static int _compareVersion(List<int> a, List<int> b) {
    final length = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < length; i++) {
      final av = i < a.length ? a[i] : 0;
      final bv = i < b.length ? b[i] : 0;
      if (av != bv) return av.compareTo(bv);
    }
    return 0;
  }

  static String _cleanReleaseNotes(String notes) {
    if (notes.isEmpty) return '';
    final cleaned = notes
        .split('\n')
        .where((line) => !_fullChangelogLine.hasMatch(line.trim()))
        .join('\n')
        .trim();
    return cleaned;
  }

  static Future<_CompareResult?> _fetchCompare(
    String currentVersion,
    String latestTag,
  ) async {
    try {
      final segments = Uri.tryParse(Constants.sourceCodeUrl)
              ?.pathSegments
              .where((e) => e.isNotEmpty)
              .toList() ??
          const <String>[];
      if (segments.length < 2) return null;
      final base = currentVersion.trim();
      final head = latestTag.trim();
      if (base.isEmpty || head.isEmpty) return null;
      final repo = '${segments[0]}/${segments[1]}';
      final url = 'https://api.github.com/repos/$repo/compare/'
          '${Uri.encodeComponent(base)}...${Uri.encodeComponent(head)}';
      final res = await Request().get(
        url,
        options: Options(
          headers: {
            'user-agent': BrowserUa.mob,
            'accept': 'application/vnd.github+json',
          },
          extra: {'account': const NoAccount()},
          sendTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 10),
        ),
      );
      final data = res.data;
      if (data is! Map) return null;
      final rawCommits = data['commits'];
      final commits = <_UpdateCommit>[];
      if (rawCommits is List) {
        for (final item in rawCommits) {
          if (item is! Map) continue;
          final commit = item['commit'];
          if (commit is! Map) continue;
          final rawMessage = commit['message'];
          if (rawMessage is! String) continue;
          final message = rawMessage.trim();
          if (message.isEmpty) continue;
          final newLine = message.indexOf('\n');
          final subject = newLine == -1
              ? message
              : message.substring(0, newLine).trim();
          final body = newLine == -1
              ? ''
              : message.substring(newLine + 1).trim();
          final commitUrl = item['html_url'];
          commits.add(
            _UpdateCommit(
              subject: subject.isEmpty ? message : subject,
              body: body,
              url: commitUrl is String && commitUrl.isNotEmpty
                  ? commitUrl
                  : null,
            ),
          );
        }
      }
      final htmlUrl = data['html_url'];
      return _CompareResult(
        commits: commits,
        htmlUrl: htmlUrl is String && htmlUrl.isNotEmpty ? htmlUrl : null,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('failed to fetch compare commits: $e');
      return null;
    }
  }

  static Widget _buildCommitTile(
    _UpdateCommit commit,
    ColorScheme colorScheme,
  ) {
    return InkWell(
      onTap: commit.url == null
          ? null
          : () => PageUtils.launchURL(commit.url!),
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '• ',
              style: TextStyle(color: colorScheme.primary, fontSize: 13),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    commit.subject,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (commit.body.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        commit.body,
                        style: TextStyle(
                          fontSize: 12,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // 下载适用于当前系统的安装包
  static Future<void> onDownload(Map data, {String? ext}) async {
    SmartDialog.dismiss();
    try {
      void download(String plat) {
        if (data['assets'].isNotEmpty) {
          for (Map<String, dynamic> i in data['assets']) {
            final String name = i['name'];
            if (name.contains(plat) &&
                (ext == null || ext.isEmpty ? true : name.endsWith(ext))) {
              PageUtils.launchURL(i['browser_download_url']);
              return;
            }
          }
          throw UnsupportedError('platform not found: $plat');
        }
      }

      if (Platform.isAndroid) {
        // 获取设备信息
        AndroidDeviceInfo androidInfo = await DeviceInfoPlugin().androidInfo;
        // [arm64-v8a]
        download(androidInfo.supportedAbis.first);
      } else {
        download(Platform.operatingSystem);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('download error: $e');
      PageUtils.launchURL('${Constants.sourceCodeUrl}/releases/latest');
    }
  }
}

class _UpdateCommit {
  const _UpdateCommit({
    required this.subject,
    required this.body,
    this.url,
  });

  final String subject;
  final String body;
  final String? url;
}

class _CompareResult {
  const _CompareResult({
    required this.commits,
    required this.htmlUrl,
  });

  final List<_UpdateCommit> commits;
  final String? htmlUrl;
}
