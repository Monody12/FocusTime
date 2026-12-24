import 'package:flutter/material.dart';
import 'package:focus_my_time/features/update/services/update_service.dart';
import 'package:url_launcher/url_launcher.dart';

class UpdateDialog extends StatefulWidget {
  final UpdateInfo updateInfo;

  const UpdateDialog({super.key, required this.updateInfo});

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();

  /// 静态方法用于在全局显示更新弹窗
  static Future<void> show(BuildContext context, UpdateInfo updateInfo) {
    return showDialog(
      context: context,
      barrierDismissible: false, // 强制用户做出选择
      builder: (context) => UpdateDialog(updateInfo: updateInfo),
    );
  }
}

class _UpdateDialogState extends State<UpdateDialog> {
  bool _isBusy = false;
  String? _statusText;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  String? _errorText;

  Future<void> _ignoreVersion() async {
    try {
      await UpdateService.ignoreVersion(widget.updateInfo.version);
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('忽略版本失败: $e')));
      }
    }
  }

  Future<void> _startUpdate() async {
    setState(() {
      _isBusy = true;
      _errorText = null;
      _statusText = '正在准备更新...';
      _receivedBytes = 0;
      _totalBytes = widget.updateInfo.asset?.size ?? 0;
    });

    try {
      final outcome = await UpdateService.startInstall(
        widget.updateInfo,
        onProgress: (received, total, sourceLabel) {
          if (!mounted) return;
          setState(() {
            _receivedBytes = received;
            _totalBytes = total;
            _statusText = '正在从 $sourceLabel 下载...';
          });
        },
        onStatus: (text) {
          if (!mounted) return;
          setState(() {
            _statusText = text;
          });
        },
      );

      if (!mounted) return;
      if (outcome.status == UpdateInstallStatus.started) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(outcome.message)));
        Navigator.of(context).pop();
        return;
      }
      if (outcome.status == UpdateInstallStatus.permissionRequired) {
        setState(() {
          _isBusy = false;
          _statusText = null;
          _errorText = outcome.message;
        });
        return;
      }

      // unavailable / fallbackBrowser：自动降级为打开浏览器下载页
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(outcome.message)));
      await _openDownloadPage();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isBusy = false;
        _statusText = null;
        _errorText = '更新失败: $e';
      });
    }
  }

  Future<void> _openDownloadPage() async {
    try {
      final url = Uri.parse(widget.updateInfo.htmlUrl);
      if (!url.hasScheme || !(url.isScheme('http') || url.isScheme('https'))) {
        throw const FormatException('下载链接不是有效的网页地址');
      }

      // Android 11+ 的包可见性可能让 canLaunchUrl 返回 false，
      // 因此这里直接尝试外部浏览器打开，只有成功后才关闭弹窗。
      final launched = await launchUrl(
        url,
        mode: LaunchMode.externalApplication,
      );

      if (!mounted) return;
      if (launched) {
        Navigator.of(context).pop();
      } else {
        setState(() {
          _isBusy = false;
          _errorText = '无法打开浏览器，请稍后重试';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isBusy = false;
        _errorText = '无法打开下载页面: $e';
      });
    }
  }

  String _formatBytes(int bytes) {
    final mb = bytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final assetSize = widget.updateInfo.asset?.size ?? 0;
    final progress = _totalBytes > 0
        ? (_receivedBytes / _totalBytes).clamp(0.0, 1.0)
        : null;
    final buttonLabel = widget.updateInfo.supportsInAppUpdate
        ? '立即更新'
        : '前往下载';

    return AlertDialog(
      title: Text('发现新版本: v${widget.updateInfo.version}'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('更新内容:', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text(widget.updateInfo.releaseNotes),
            if (assetSize > 0 && !_isBusy) ...[
              const SizedBox(height: 12),
              Text(
                '安装包大小：${_formatBytes(assetSize)}（优先 GitHub，失败自动切换国内镜像）',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (_isBusy) ...[
              const SizedBox(height: 16),
              if (_statusText != null) Text(_statusText!),
              const SizedBox(height: 8),
              LinearProgressIndicator(value: progress),
              if (_totalBytes > 0) ...[
                const SizedBox(height: 6),
                Text(
                  '${_formatBytes(_receivedBytes)} / ${_formatBytes(_totalBytes)}'
                  ' (${((_receivedBytes / _totalBytes) * 100).clamp(0, 100).toStringAsFixed(0)}%)',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
            if (_errorText != null) ...[
              const SizedBox(height: 12),
              Text(
                _errorText!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isBusy ? null : _ignoreVersion,
          child: const Text('忽略此版本', style: TextStyle(color: Colors.grey)),
        ),
        TextButton(
          onPressed: _isBusy
              ? null
              : () {
                  Navigator.of(context).pop();
                },
          child: const Text('下次再说'),
        ),
        if (_errorText != null)
          TextButton(
            onPressed: _isBusy ? null : _openDownloadPage,
            child: const Text('浏览器下载'),
          ),
        FilledButton(
          onPressed: _isBusy
              ? null
              : (widget.updateInfo.supportsInAppUpdate
                    ? _startUpdate
                    : _openDownloadPage),
          child: _isBusy
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(buttonLabel),
        ),
      ],
    );
  }
}
