import 'package:flutter_test/flutter_test.dart';
import 'package:focus_my_time/core/services/desktop_shell_service.dart';
import 'package:focus_my_time/features/timer/providers/timer_provider.dart';

void main() {
  group('formatMenuBarRemainingTime', () {
    test('不足一小时显示 m:ss', () {
      expect(formatMenuBarRemainingTime(0), '0:00');
      expect(formatMenuBarRemainingTime(9), '0:09');
      expect(formatMenuBarRemainingTime(1170), '19:30');
    });

    test('达到一小时显示 h:mm:ss', () {
      expect(formatMenuBarRemainingTime(3600), '1:00:00');
      expect(formatMenuBarRemainingTime(3661), '1:01:01');
    });

    test('负数按 0 处理', () {
      expect(formatMenuBarRemainingTime(-5), '0:00');
    });
  });

  group('WindowCloseBehavior.fromValue', () {
    test('三个合法值都能解析', () {
      expect(WindowCloseBehavior.fromValue('quit'), WindowCloseBehavior.quit);
      expect(WindowCloseBehavior.fromValue('hide'), WindowCloseBehavior.hide);
      expect(
        WindowCloseBehavior.fromValue('hideWhenTiming'),
        WindowCloseBehavior.hideWhenTiming,
      );
    });

    test('未知值和空值回退到默认 hideWhenTiming', () {
      expect(
        WindowCloseBehavior.fromValue(null),
        WindowCloseBehavior.hideWhenTiming,
      );
      expect(
        WindowCloseBehavior.fromValue('bogus'),
        WindowCloseBehavior.hideWhenTiming,
      );
    });
  });

  group('shouldHideWindowOnClose', () {
    test('直接退出：任何状态都不隐藏', () {
      for (final status in TimerStatus.values) {
        expect(
          shouldHideWindowOnClose(status, WindowCloseBehavior.quit),
          isFalse,
          reason: '$status',
        );
      }
    });

    test('缩到后台：任何状态都隐藏', () {
      for (final status in TimerStatus.values) {
        expect(
          shouldHideWindowOnClose(status, WindowCloseBehavior.hide),
          isTrue,
          reason: '$status',
        );
      }
    });

    test('计时中不退出：running 和 paused 隐藏，completed 和 idle 退出', () {
      expect(
        shouldHideWindowOnClose(
          TimerStatus.running,
          WindowCloseBehavior.hideWhenTiming,
        ),
        isTrue,
      );
      expect(
        shouldHideWindowOnClose(
          TimerStatus.paused,
          WindowCloseBehavior.hideWhenTiming,
        ),
        isTrue,
      );
      expect(
        shouldHideWindowOnClose(
          TimerStatus.completed,
          WindowCloseBehavior.hideWhenTiming,
        ),
        isFalse,
      );
      expect(
        shouldHideWindowOnClose(
          TimerStatus.idle,
          WindowCloseBehavior.hideWhenTiming,
        ),
        isFalse,
      );
    });
  });

  group('buildDesktopShellState', () {
    test('计时中带上剩余秒数、任务名和托盘提示', () {
      final timerState = TimerState(
        timerStatus: TimerStatus.running,
        currentTask: '写周报',
        totalSeconds: 1500,
        elapsedSeconds: 330,
      );

      final stateMap = buildDesktopShellState(
        timerState,
        WindowCloseBehavior.hide,
      );

      expect(stateMap['status'], 'running');
      expect(stateMap['remainingSeconds'], 1170);
      expect(stateMap['totalSeconds'], 1500);
      expect(stateMap['taskTitle'], '写周报');
      expect(stateMap['closeBehavior'], 'hide');
      expect(stateMap['trayTooltip'], '19:30');
    });

    test('空闲时托盘提示为空字符串，由原生显示应用名', () {
      final stateMap = buildDesktopShellState(
        TimerState(),
        WindowCloseBehavior.hideWhenTiming,
      );

      expect(stateMap['status'], 'idle');
      expect(stateMap['trayTooltip'], '');
      expect(stateMap['taskTitle'], '');
    });
  });
}
