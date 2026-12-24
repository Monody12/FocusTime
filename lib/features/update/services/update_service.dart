import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:focus_my_time/core/platform/platform_info.dart';
import 'package:focus_my_time/core/utils/app_time.dart';
import 'package:focus_my_time/features/update/services/update_installer.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

export 'package:focus_my_time/features/update/services/update_installer.dart';

class UpdateInfo {
  const UpdateInfo({
    required this.version,
    required this.releaseNotes,
    required this.htmlUrl,
    this.buildNumber,
    this.tag,
    this.asset,
    this.sourceLabel = 'GitHub',
    this.primaryAppcastUrl = UpdateService.primaryAppcastUrl,
    this.mirrorAppcastUrl = UpdateService.mirrorAppcastUrl,
  });

  final String version;
  final String releaseNotes;
  final String htmlUrl;
  final int? buildNumber;
  final String? tag;
  final UpdateAsset? asset;
  final String sourceLabel;
  final String primaryAppcastUrl;
  final String mirrorAppcastUrl;

  bool get supportsInAppUpdate =>
      asset != null || PlatformInfo.isMacOS;
}

class UpdateService {
  static const String _lastCheckKey = 'last_update_check_date';
  static const String _ignoredVersionKey = 'ignored_update_version';

  static const String primaryLatestJsonUrl =
      'https://github.com/Monody12/FocusTime/releases/latest/download/latest.json';
  static const String mirrorBaseUrl = 'https://focus.dluserver.cn/downloads';
  static const String mirrorLatestJsonUrl = '$mirrorBaseUrl/latest.json';
  static const String primaryAppcastUrl =
      'https://github.com/Monody12/FocusTime/releases/latest/download/appcast.xml';
  static const String mirrorAppcastUrl = '$mirrorBaseUrl/appcast.xml';
  static const String legacyGithubApiUrl =
      'https://api.github.com/repos/Monody12/FocusTime/releases/latest';
  static const String defaultReleaseUrl =
      'https://github.com/Monody12/FocusTime/releases/latest';

  static const Duration _checkTimeout = Duration(seconds: 8);

  /// 当前运行平台对应的 `latest.json` asset key。
  static String? currentPlatformKey() {
    if (kIsWeb) return null;
    if (PlatformInfo.isMacOS) return 'macos';
    if (PlatformInfo.isWindows) return 'windows';
    if (PlatformInfo.isAndroid) return 'android';
    return null;
  }

  /// 检查是否有更新（GitHub Releases 优先，失败自动回退 focus.dluserver.cn 镜像）。
  /// 每天最多静默检查一次；手动检查传 `force: true`。
  static Future<UpdateInfo?> checkForUpdates({bool force = false}) async {
    if (kIsWeb) return null;
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastCheckStr = prefs.getString(_lastCheckKey);
      final todayStr = AppTime.formatDate(AppTime.now());

      if (!force && lastCheckStr == todayStr) {
        return null;
      }

      final packageInfo = await PackageInfo.fromPlatform();
      final currentVersion = packageInfo.version;
      final currentBuild = int.tryParse(packageInfo.buildNumber);
      final platformKey = currentPlatformKey();

      final info = await _fetchLatestUpdateInfo(platformKey: platformKey);
      if (info == null) {
        return null;
      }

      await prefs.setString(_lastCheckKey, todayStr);

      if (!isNewerVersion(
        info.version,
        currentVersion,
        latestBuild: info.buildNumber,
        currentBuild: currentBuild,
      )) {
        return null;
      }

      final ignoredVersion = prefs.getString(_ignoredVersionKey);
      if (!force && ignoredVersion == info.version) {
        return null;
      }

      return info;
    } catch (_) {
      return null;
    }
  }

  static Future<UpdateInfo?> _fetchLatestUpdateInfo({
    required String? platformKey,
  }) async {
    final latestJsonSources = <({String label, String url})>[
      const (label: 'GitHub', url: primaryLatestJsonUrl),
      const (label: '国内镜像', url: mirrorLatestJsonUrl),
    ];

    for (final source in latestJsonSources) {
      try {
        final response = await http
            .get(Uri.parse(source.url))
            .timeout(_checkTimeout);
        if (response.statusCode != 200) continue;
        final parsed = parseLatestJson(
          utf8.decode(response.bodyBytes),
          platformKey: platformKey,
          sourceLabel: source.label,
        );
        if (parsed != null) return parsed;
      } catch (_) {
        // 切换下一个候选源
      }
    }

    // 兼容尚未包含 latest.json 的旧版 Release（降级为浏览器打开 Release 页）
    try {
      final response = await http
          .get(Uri.parse(legacyGithubApiUrl))
          .timeout(_checkTimeout);
      if (response.statusCode != 200) return null;
      final data = json.decode(utf8.decode(response.bodyBytes));
      if (data is! Map) return null;
      final tagName = (data['tag_name'] as String?)?.trim() ?? '';
      if (tagName.isEmpty) return null;
      final latestVersion = tagName.startsWith('v')
          ? tagName.substring(1)
          : tagName;
      return UpdateInfo(
        version: latestVersion,
        tag: tagName,
        releaseNotes: (data['body'] as String?) ?? '暂无更新说明',
        htmlUrl: (data['html_url'] as String?) ?? defaultReleaseUrl,
        sourceLabel: 'GitHub',
      );
    } catch (_) {
      return null;
    }
  }

  /// 解析 CI 生成的 `latest.json`（纯函数，便于单元测试）。
  static UpdateInfo? parseLatestJson(
    String rawJson, {
    required String? platformKey,
    String sourceLabel = 'GitHub',
    String mirrorRoot = mirrorBaseUrl,
  }) {
    final dynamic decoded = json.decode(rawJson);
    if (decoded is! Map) return null;

    final rawVersion = (decoded['version'] as String?)?.trim() ?? '';
    final tag = (decoded['tag'] as String?)?.trim();
    final version = rawVersion.isNotEmpty
        ? (rawVersion.startsWith('v') ? rawVersion.substring(1) : rawVersion)
        : (tag != null && tag.startsWith('v') ? tag.substring(1) : (tag ?? ''));
    if (version.isEmpty) return null;

    final dynamic rawBuild = decoded['buildNumber'];
    final int? buildNumber = rawBuild is int
        ? rawBuild
        : (rawBuild is num ? rawBuild.toInt() : int.tryParse('$rawBuild'));

    UpdateAsset? asset;
    final dynamic assetsMap = decoded['assets'];
    if (platformKey != null && assetsMap is Map) {
      final dynamic platformEntry = assetsMap[platformKey];
      if (platformEntry is Map) {
        final name = (platformEntry['name'] as String?)?.trim() ?? '';
        final url = (platformEntry['url'] as String?)?.trim() ?? '';
        final explicitMirror =
            (platformEntry['mirrorUrl'] as String?)?.trim() ?? '';
        if (name.isNotEmpty && (url.isNotEmpty || explicitMirror.isNotEmpty)) {
          final dynamic rawSize = platformEntry['size'];
          final int size = rawSize is int
              ? rawSize
              : (rawSize is num ? rawSize.toInt() : 0);
          asset = UpdateAsset(
            name: name,
            url: url,
            mirrorUrl: explicitMirror.isNotEmpty
                ? explicitMirror
                : '$mirrorRoot/$name',
            size: size,
            sha256: (platformEntry['sha256'] as String?)?.trim(),
            edSignature: (platformEntry['edSignature'] as String?)?.trim(),
            dmgUrl: (platformEntry['dmgUrl'] as String?)?.trim(),
          );
        }
      }
    }

    return UpdateInfo(
      version: version,
      buildNumber: buildNumber,
      tag: tag,
      releaseNotes: (decoded['releaseNotes'] as String?)?.trim().isNotEmpty ==
              true
          ? (decoded['releaseNotes'] as String)
          : '暂无更新说明',
      htmlUrl: (decoded['htmlUrl'] as String?)?.trim().isNotEmpty == true
          ? (decoded['htmlUrl'] as String)
          : defaultReleaseUrl,
      asset: asset,
      sourceLabel: sourceLabel,
    );
  }

  /// 忽略某个版本
  static Future<void> ignoreVersion(String version) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_ignoredVersionKey, version);
  }

  /// 执行对应平台的自动更新流程。
  static Future<UpdateInstallOutcome> startInstall(
    UpdateInfo info, {
    required void Function(int received, int total, String sourceLabel)
    onProgress,
    required void Function(String statusText) onStatus,
  }) async {
    if (PlatformInfo.isMacOS) {
      return UpdateInstaller.startMacOsUpdate(
        feedUrls: [info.primaryAppcastUrl, info.mirrorAppcastUrl],
      );
    }
    if (info.asset != null &&
        (PlatformInfo.isWindows || PlatformInfo.isAndroid)) {
      return UpdateInstaller.downloadAndInstall(
        asset: info.asset!,
        onProgress: onProgress,
        onStatus: onStatus,
      );
    }
    return const UpdateInstallOutcome(
      status: UpdateInstallStatus.fallbackBrowser,
      message: '未找到可直接安装的安装包，将打开下载页面',
    );
  }

  /// 比较版本号 (例如 1.0.11 > 1.0.10)；语义版本相同时再比较 buildNumber。
  static bool isNewerVersion(
    String latest,
    String current, {
    int? latestBuild,
    int? currentBuild,
  }) {
    final normalizedLatest = latest.split('+').first.trim();
    final normalizedCurrent = current.split('+').first.trim();

    final latestParts = normalizedLatest
        .split('.')
        .map((e) => int.tryParse(e) ?? 0)
        .toList();
    final currentParts = normalizedCurrent
        .split('.')
        .map((e) => int.tryParse(e) ?? 0)
        .toList();

    final minLen = latestParts.length < currentParts.length
        ? latestParts.length
        : currentParts.length;
    for (int i = 0; i < minLen; i++) {
      if (latestParts[i] > currentParts[i]) return true;
      if (latestParts[i] < currentParts[i]) return false;
    }

    if (latestParts.length != currentParts.length) {
      return latestParts.length > currentParts.length;
    }

    if (latestBuild != null && currentBuild != null) {
      return latestBuild > currentBuild;
    }
    return false;
  }
}
