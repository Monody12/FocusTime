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

class UpdateInstaller {
  static Future<UpdateInstallOutcome> startMacOsUpdate({
    required List<String> feedUrls,
  }) async {
    return const UpdateInstallOutcome(
      status: UpdateInstallStatus.unavailable,
      message: '当前平台不支持自动更新',
    );
  }

  static Future<UpdateInstallOutcome> downloadAndInstall({
    required UpdateAsset asset,
    required void Function(int received, int total, String sourceLabel)
    onProgress,
    required void Function(String statusText) onStatus,
  }) async {
    return const UpdateInstallOutcome(
      status: UpdateInstallStatus.unavailable,
      message: '当前平台不支持自动更新',
    );
  }
}
