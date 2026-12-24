import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:focus_my_time/core/platform/platform_info.dart';
import 'package:focus_my_time/core/services/desktop_shell_service.dart';
import 'package:hashlib/hashlib.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 更新下载/安装结果。
enum UpdateInstallStatus {
  started,
  permissionRequired,
  unavailable,
  fallbackBrowser,
}

class UpdateInstallOutcome {
  const UpdateInstallOutcome({
    required this.status,
    required this.message,
  });

  final UpdateInstallStatus status;
  final String message;
}

class UpdateAsset {
  const UpdateAsset({
    required this.name,
    required this.url,
    required this.mirrorUrl,
    this.size = 0,
    this.sha256,
    this.edSignature,
    this.dmgUrl,
  });

  final String name;
  final String url;
  final String mirrorUrl;
  final int size;
  final String? sha256;
  final String? edSignature;
  final String? dmgUrl;
}

/// 原生端更新执行器：
/// - macOS：通过 `com.focusmytime.updater` 启动 Sparkle 2（支持 GitHub / 镜像双源 feed）
/// - Windows：双源流式下载 Inno Setup 安装包 -> SHA256 校验 -> 静默启动安装器并退出托盘进程
/// - Android：双源流式下载 APK -> SHA256 校验 -> FileProvider 调起系统安装器
class UpdateInstaller {
  static const MethodChannel _channel = MethodChannel(
    'com.focusmytime.updater',
  );
  static const Duration _connectTimeout = Duration(seconds: 20);
  static const Duration _chunkTimeout = Duration(seconds: 30);

  static Future<UpdateInstallOutcome> startMacOsUpdate({
    required List<String> feedUrls,
  }) async {
    if (!PlatformInfo.isMacOS) {
      return const UpdateInstallOutcome(
        status: UpdateInstallStatus.unavailable,
        message: '仅 macOS 支持 Sparkle 更新',
      );
    }
    try {
      final result = await _channel.invokeMethod<String>(
        'startSparkleUpdate',
        {'feedUrls': feedUrls},
      );
      if (result == 'STARTED') {
        return const UpdateInstallOutcome(
          status: UpdateInstallStatus.started,
          message: '已启动更新程序，请按提示完成更新并自动重启',
        );
      }
      if (result == 'UNAVAILABLE') {
        return const UpdateInstallOutcome(
          status: UpdateInstallStatus.unavailable,
          message: '当前构建未配置 Sparkle 公钥，改为打开下载页',
        );
      }
      return UpdateInstallOutcome(
        status: UpdateInstallStatus.fallbackBrowser,
        message: '自动更新启动失败（$result），可改用浏览器下载',
      );
    } on MissingPluginException {
      return const UpdateInstallOutcome(
        status: UpdateInstallStatus.unavailable,
        message: '当前构建未集成 Sparkle 更新组件，改为打开下载页',
      );
    } catch (e) {
      return UpdateInstallOutcome(
        status: UpdateInstallStatus.fallbackBrowser,
        message: '启动 Sparkle 更新失败: $e',
      );
    }
  }

  static Future<UpdateInstallOutcome> downloadAndInstall({
    required UpdateAsset asset,
    required void Function(int received, int total, String sourceLabel)
    onProgress,
    required void Function(String statusText) onStatus,
  }) async {
    if (!PlatformInfo.isWindows && !PlatformInfo.isAndroid) {
      return const UpdateInstallOutcome(
        status: UpdateInstallStatus.unavailable,
        message: '当前平台不支持应用内安装包更新',
      );
    }

    final downloaded = await _downloadWithFallback(
      asset: asset,
      onProgress: onProgress,
      onStatus: onStatus,
    );

    if (PlatformInfo.isWindows) {
      onStatus('校验通过，正在启动静默安装并退出当前程序...');
      await _launchWindowsInstaller(downloaded.file);
      return UpdateInstallOutcome(
        status: UpdateInstallStatus.started,
        message: '正在安装更新（来源：${downloaded.sourceLabel}），完成后将自动重启',
      );
    }

    onStatus('校验通过，正在调起系统安装器...');
    return _installAndroidApk(downloaded.file, downloaded.sourceLabel);
  }

  static Future<({File file, String sourceLabel})> _downloadWithFallback({
    required UpdateAsset asset,
    required void Function(int received, int total, String sourceLabel)
    onProgress,
    required void Function(String statusText) onStatus,
  }) async {
    final safeFileName = p.basename(asset.name);
    if (safeFileName.isEmpty || safeFileName == '.' || safeFileName == '..') {
      throw const FormatException('更新文件名无效');
    }

    final tempDir = await getTemporaryDirectory();
    final updateDir = Directory(p.join(tempDir.path, 'focus_my_time_updates'));
    if (!await updateDir.exists()) {
      await updateDir.create(recursive: true);
    }
    final targetFile = File(p.join(updateDir.path, safeFileName));

    // 如果已完整下载且 SHA256 匹配，直接复用，避免权限授权返回后重复下载
    final expectedHash = asset.sha256?.trim().toLowerCase() ?? '';
    if (expectedHash.isNotEmpty && await targetFile.exists()) {
      final cachedHash = await _computeSha256(targetFile);
      if (cachedHash == expectedHash) {
        onStatus('已找到本地校验通过的安装包');
        return (file: targetFile, sourceLabel: '本地缓存');
      }
    }

    final candidates = <({String label, String url})>[
      if (asset.url.isNotEmpty) (label: 'GitHub', url: asset.url),
      if (asset.mirrorUrl.isNotEmpty && asset.mirrorUrl != asset.url)
        (label: '国内镜像', url: asset.mirrorUrl),
    ];
    if (candidates.isEmpty) {
      throw Exception('更新包下载地址为空');
    }

    Object? lastError;
    for (int i = 0; i < candidates.length; i++) {
      final candidate = candidates[i];
      final partFile = File('${targetFile.path}.part');
      try {
        onStatus(
          i == 0
              ? '正在从 ${candidate.label} 下载...'
              : '主源下载失败，正在切换至${candidate.label}...',
        );
        await _streamDownloadToFile(
          url: candidate.url,
          destination: partFile,
          fallbackTotal: asset.size,
          onProgress: (received, total) =>
              onProgress(received, total, candidate.label),
        );

        if (expectedHash.isNotEmpty) {
          onStatus('正在校验安装包完整性 (SHA-256)...');
          final actualHash = await _computeSha256(partFile);
          if (actualHash != expectedHash) {
            throw Exception('安装包校验失败（SHA-256 不匹配）');
          }
        }

        if (await targetFile.exists()) {
          await targetFile.delete();
        }
        await partFile.rename(targetFile.path);
        return (file: targetFile, sourceLabel: candidate.label);
      } catch (e) {
        lastError = e;
        if (await partFile.exists()) {
          try {
            await partFile.delete();
          } catch (_) {
            // 清理临时文件失败不阻塞后续兜底源
          }
        }
      }
    }

    throw Exception('所有下载源均失败: $lastError');
  }

  static Future<void> _streamDownloadToFile({
    required String url,
    required File destination,
    required int fallbackTotal,
    required void Function(int received, int total) onProgress,
  }) async {
    final uri = Uri.parse(url);
    if (!uri.hasScheme || !(uri.isScheme('http') || uri.isScheme('https'))) {
      throw FormatException('无效的下载地址: $url');
    }

    final client = http.Client();
    IOSink? sink;
    try {
      final request = http.Request('GET', uri);
      final response = await client.send(request).timeout(_connectTimeout);
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}', uri: uri);
      }

      final total = (response.contentLength != null && response.contentLength! > 0)
          ? response.contentLength!
          : fallbackTotal;
      sink = destination.openWrite();
      var received = 0;

      await for (final chunk in response.stream.timeout(_chunkTimeout)) {
        sink.add(chunk);
        received += chunk.length;
        onProgress(received, total);
      }

      await sink.flush();
      await sink.close();
      sink = null;

      if (received == 0) {
        throw Exception('下载的文件为空');
      }
    } finally {
      if (sink != null) {
        await sink.close();
      }
      client.close();
    }
  }

  static Future<String> _computeSha256(File file) async {
    final bytes = await file.readAsBytes();
    return sha256.convert(bytes).hex().toLowerCase();
  }

  static Future<void> _launchWindowsInstaller(File installerFile) async {
    // 传入 /AUTOUPDATE 让 Inno Setup 在静默安装完成后自动拉起新版本
    await Process.start(
      installerFile.path,
      const [
        '/VERYSILENT',
        '/SUPPRESSMSGBOXES',
        '/NORESTART',
        '/CLOSEAPPLICATIONS',
        '/AUTOUPDATE',
      ],
      mode: ProcessStartMode.detached,
    );
    // 给安装器极短启动窗口后主动退出主程序与托盘，释放 EXE/DLL 锁
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await DesktopShellService.exitAppForUpdate();
  }

  static Future<UpdateInstallOutcome> _installAndroidApk(
    File apkFile,
    String sourceLabel,
  ) async {
    final result = await _channel.invokeMethod<String>('installApk', {
      'path': apkFile.path,
    });
    if (result == 'PERMISSION_REQUIRED') {
      return const UpdateInstallOutcome(
        status: UpdateInstallStatus.permissionRequired,
        message: '请在系统设置中允许“安装未知应用”，返回后再次点击“立即更新”',
      );
    }
    if (result == 'STARTED') {
      return UpdateInstallOutcome(
        status: UpdateInstallStatus.started,
        message: '已调起系统安装器（来源：$sourceLabel）',
      );
    }
    return UpdateInstallOutcome(
      status: UpdateInstallStatus.fallbackBrowser,
      message: '未能调起系统安装器（$result），请尝试浏览器下载',
    );
  }
}
