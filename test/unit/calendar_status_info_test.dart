import 'package:flutter_test/flutter_test.dart';
import 'package:focus_my_time/core/services/timer_notification_service.dart';
import 'package:focus_my_time/features/calendar/models/calendar_status_info.dart';

void main() {
  group('CalendarStatusInfo.sourceLabel', () {
    test('formats local source clearly for macOS users', () {
      const unnamedLocal = CalendarStatusInfo(
        supported: true,
        hasFullAccess: true,
        sourceType: 'local',
        sourceTitle: '',
      );
      expect(unnamedLocal.sourceLabel, '我的 Mac 上（本地）');

      const namedLocal = CalendarStatusInfo(
        supported: true,
        hasFullAccess: true,
        sourceType: 'local',
        sourceTitle: '我的 Mac 上',
      );
      expect(namedLocal.sourceLabel, '我的 Mac 上（本地）');
    });

    test('returns source title for cloud sources', () {
      const icloud = CalendarStatusInfo(
        supported: true,
        hasFullAccess: true,
        sourceType: 'calDAV',
        sourceTitle: 'iCloud',
      );
      expect(icloud.sourceLabel, 'iCloud');
    });
  });

  group('TimerNotificationService.escapeXml', () {
    test('escapes all XML special characters', () {
      expect(
        TimerNotificationService.escapeXml('复习 C++ vector<int> & "map"\'s'),
        '复习 C++ vector&lt;int&gt; &amp; &quot;map&quot;&apos;s',
      );
    });
  });
}
