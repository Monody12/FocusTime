import 'package:flutter_test/flutter_test.dart';
import 'package:focus_my_time/core/services/timer_notification_service.dart';

/// 依次代表 short / long / persistent / 未知值
const List<String> _allDurations = <String>['short', 'long', 'persistent', ''];

void _expectPlan(
  AlarmPlaybackPlan plan, {
  required bool shouldPlay,
  required bool loop,
  Duration? autoStopAfter,
}) {
  expect(plan.shouldPlay, shouldPlay);
  expect(plan.loop, loop);
  expect(plan.autoStopAfter, autoStopAfter);
}

void main() {
  group('resolvePlaybackPlan', () {
    test('关闭声音时任何平台、任何持续时间都不播放', () {
      for (final bool isWindows in <bool>[false, true]) {
        for (final bool isWeb in <bool>[false, true]) {
          for (final String duration in _allDurations) {
            final AlarmPlaybackPlan plan =
                TimerNotificationService.resolvePlaybackPlan(
                  soundEnabled: false,
                  duration: duration,
                  isWindows: isWindows,
                  isWeb: isWeb,
                );
            _expectPlan(plan, shouldPlay: false, loop: false);
          }
        }
      }
    });

    test('Windows 开启声音时仍由系统 Toast 发声，应用内不播放', () {
      for (final String duration in _allDurations) {
        final AlarmPlaybackPlan plan =
            TimerNotificationService.resolvePlaybackPlan(
              soundEnabled: true,
              duration: duration,
              isWindows: true,
              isWeb: false,
            );
        _expectPlan(plan, shouldPlay: false, loop: false);
      }
    });

    test('Web 开启声音时始终单遍播放', () {
      for (final String duration in _allDurations) {
        final AlarmPlaybackPlan plan =
            TimerNotificationService.resolvePlaybackPlan(
              soundEnabled: true,
              duration: duration,
              isWindows: false,
              isWeb: true,
            );
        _expectPlan(plan, shouldPlay: true, loop: false);
      }
    });

    test('macOS / Android 短铃声：单遍播放', () {
      final AlarmPlaybackPlan plan = TimerNotificationService.resolvePlaybackPlan(
        soundEnabled: true,
        duration: 'short',
        isWindows: false,
        isWeb: false,
      );
      _expectPlan(plan, shouldPlay: true, loop: false);
    });

    test('macOS / Android 持久铃声：循环且不自动停止', () {
      final AlarmPlaybackPlan plan = TimerNotificationService.resolvePlaybackPlan(
        soundEnabled: true,
        duration: 'persistent',
        isWindows: false,
        isWeb: false,
      );
      _expectPlan(plan, shouldPlay: true, loop: true);
    });

    test('macOS / Android 长铃声：循环并在 10 秒后自动停止', () {
      expect(
        TimerNotificationService.longAlarmAutoStopDuration,
        const Duration(seconds: 10),
      );
      final AlarmPlaybackPlan plan = TimerNotificationService.resolvePlaybackPlan(
        soundEnabled: true,
        duration: 'long',
        isWindows: false,
        isWeb: false,
      );
      _expectPlan(
        plan,
        shouldPlay: true,
        loop: true,
        autoStopAfter: const Duration(seconds: 10),
      );
    });

    test('未知持续时间按长铃声处理（循环 + 10 秒自动停止）', () {
      for (final String duration in <String>['', 'unknown', 'LONG']) {
        final AlarmPlaybackPlan plan =
            TimerNotificationService.resolvePlaybackPlan(
              soundEnabled: true,
              duration: duration,
              isWindows: false,
              isWeb: false,
            );
        _expectPlan(
          plan,
          shouldPlay: true,
          loop: true,
          autoStopAfter: TimerNotificationService.longAlarmAutoStopDuration,
        );
      }
    });
  });

  group('resolveNotificationAction', () {
    test('直接点击通知主体等同于关闭铃声', () {
      expect(
        TimerNotificationService.resolveNotificationAction(
          payload: 'action:stop_alarm',
        ),
        'action:stop_alarm',
      );
      expect(
        TimerNotificationService.resolveNotificationAction(
          payload: 'action:none',
        ),
        'action:stop_alarm',
      );
      expect(
        TimerNotificationService.resolveNotificationAction(
          actionId: null,
          payload: 'task:abc',
        ),
        'action:stop_alarm',
      );
    });

    test('点击通知主体且 payload 为空时关闭铃声', () {
      expect(
        TimerNotificationService.resolveNotificationAction(actionId: ''),
        'action:stop_alarm',
      );
      expect(
        TimerNotificationService.resolveNotificationAction(payload: '  '),
        'action:stop_alarm',
      );
      expect(
        TimerNotificationService.resolveNotificationAction(),
        'action:stop_alarm',
      );
    });

    test('点击通知主体时其他 action payload 原样保留', () {
      expect(
        TimerNotificationService.resolveNotificationAction(
          payload: 'action:start_break',
        ),
        'action:start_break',
      );
      expect(
        TimerNotificationService.resolveNotificationAction(payload: 'start_focus'),
        'action:start_focus',
      );
    });

    test('点击「关闭铃声」按钮返回关闭动作', () {
      expect(
        TimerNotificationService.resolveNotificationAction(
          actionId: 'stop_alarm',
          payload: 'action:stop_alarm',
        ),
        'action:stop_alarm',
      );
      expect(
        TimerNotificationService.resolveNotificationAction(
          actionId: ' stop_alarm ',
          payload: 'task:abc',
        ),
        'action:stop_alarm',
      );
    });

    test('点击专注 / 休息按钮返回对应动作', () {
      const List<String> actionIds = <String>[
        'start_break',
        'start_focus',
        'skip_break',
      ];
      for (final String actionId in actionIds) {
        expect(
          TimerNotificationService.resolveNotificationAction(
            actionId: actionId,
            payload: 'action:stop_alarm',
          ),
          'action:$actionId',
        );
      }
    });

    test('已带 action: 前缀的动作不会重复加前缀', () {
      expect(
        TimerNotificationService.resolveNotificationAction(
          actionId: 'action:skip_break',
          payload: 'action:stop_alarm',
        ),
        'action:skip_break',
      );
    });

    test('任务提醒的按钮携带 taskId', () {
      expect(
        TimerNotificationService.resolveNotificationAction(
          actionId: 'start_focus_task',
          payload: 'task:task-123',
        ),
        'action:start_focus_task:task-123',
      );
      expect(
        TimerNotificationService.resolveNotificationAction(
          actionId: 'snooze_reminder',
          payload: 'task:task-123',
        ),
        'action:snooze_reminder:task-123',
      );
    });

    test('任务提醒按钮缺少 taskId 时返回 null', () {
      expect(
        TimerNotificationService.resolveNotificationAction(
          actionId: 'start_focus_task',
          payload: 'task:',
        ),
        isNull,
      );
      expect(
        TimerNotificationService.resolveNotificationAction(
          actionId: 'snooze_reminder',
          payload: 'action:stop_alarm',
        ),
        isNull,
      );
    });
  });
}
