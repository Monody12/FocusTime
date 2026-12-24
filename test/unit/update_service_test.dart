import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:focus_my_time/features/update/services/update_service.dart';

void main() {
  group('UpdateService.isNewerVersion', () {
    test('compares semantic version segments', () {
      expect(UpdateService.isNewerVersion('1.13.1', '1.13.0'), true);
      expect(UpdateService.isNewerVersion('1.14.0', '1.13.9'), true);
      expect(UpdateService.isNewerVersion('1.13.0', '1.13.0'), false);
      expect(UpdateService.isNewerVersion('1.12.9', '1.13.0'), false);
      expect(UpdateService.isNewerVersion('1.13.0.1', '1.13.0'), true);
    });

    test('falls back to build number when semantic versions match', () {
      expect(
        UpdateService.isNewerVersion(
          '1.13.0',
          '1.13.0',
          latestBuild: 56,
          currentBuild: 55,
        ),
        true,
      );
      expect(
        UpdateService.isNewerVersion(
          '1.13.0',
          '1.13.0',
          latestBuild: 55,
          currentBuild: 55,
        ),
        false,
      );
      expect(
        UpdateService.isNewerVersion(
          '1.13.0+56',
          '1.13.0+55',
          latestBuild: 56,
          currentBuild: 55,
        ),
        true,
      );
    });
  });

  group('UpdateService.parseLatestJson', () {
    test('parses platform asset and builds mirror fallback URL', () {
      final raw = jsonEncode({
        'version': 'v1.14.0',
        'buildNumber': 56,
        'tag': 'v1.14.0',
        'releaseNotes': '优化日历与自动更新',
        'htmlUrl': 'https://github.com/Monody12/FocusTime/releases/tag/v1.14.0',
        'assets': {
          'windows': {
            'name': 'FocusMyTime-Windows-Setup-v1.14.0.exe',
            'url':
                'https://github.com/Monody12/FocusTime/releases/download/v1.14.0/FocusMyTime-Windows-Setup-v1.14.0.exe',
            'size': 15335944,
            'sha256': 'abc123',
          },
          'macos': {
            'name': 'FocusMyTime-macOS-x64-v1.14.0.zip',
            'url':
                'https://github.com/Monody12/FocusTime/releases/download/v1.14.0/FocusMyTime-macOS-x64-v1.14.0.zip',
            'mirrorUrl':
                'https://custom.example.com/FocusMyTime-macOS-x64-v1.14.0.zip',
            'size': 17000000,
            'sha256': 'def456',
            'edSignature': 'sig==',
          },
        },
      });

      final winInfo = UpdateService.parseLatestJson(
        raw,
        platformKey: 'windows',
      );
      expect(winInfo, isNotNull);
      expect(winInfo!.version, '1.14.0');
      expect(winInfo.buildNumber, 56);
      expect(winInfo.asset, isNotNull);
      expect(
        winInfo.asset!.mirrorUrl,
        'https://focus.dluserver.cn/downloads/FocusMyTime-Windows-Setup-v1.14.0.exe',
      );
      expect(winInfo.asset!.sha256, 'abc123');

      final macInfo = UpdateService.parseLatestJson(raw, platformKey: 'macos');
      expect(macInfo!.asset!.edSignature, 'sig==');
      expect(
        macInfo.asset!.mirrorUrl,
        'https://custom.example.com/FocusMyTime-macOS-x64-v1.14.0.zip',
      );

      final missingAssetInfo = UpdateService.parseLatestJson(
        raw,
        platformKey: 'android',
      );
      expect(missingAssetInfo, isNotNull);
      expect(missingAssetInfo!.asset, isNull);
    });

    test('returns null on empty version or non-map JSON', () {
      expect(
        UpdateService.parseLatestJson('[]', platformKey: 'macos'),
        isNull,
      );
      expect(
        UpdateService.parseLatestJson('{}', platformKey: 'macos'),
        isNull,
      );
    });
  });
}
