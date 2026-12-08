import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:focus_my_time/app.dart';
import 'package:focus_my_time/core/services/timer_notification_service.dart';
import 'package:focus_my_time/core/theme/app_theme.dart';

void main() {
  testWidgets('Web 提醒为空或显示时主界面都不会塌缩', (tester) async {
    final reminder = ValueNotifier<WebReminder?>(null);
    addTearDown(reminder.dispose);

    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: Stack(
              key: const Key('application-stack'),
              children: [
                const Positioned.fill(
                  child: ColoredBox(
                    key: Key('application-body'),
                    color: Colors.white,
                  ),
                ),
                WebReminderOverlay(
                  topInset: 0,
                  isMobile: false,
                  reminderListenable: reminder,
                  onDismiss: () => reminder.value = null,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    expect(
      tester.getSize(find.byKey(const Key('application-stack'))),
      const Size(1200, 800),
    );
    expect(
      tester.getSize(find.byKey(const Key('application-body'))),
      const Size(1200, 800),
    );

    reminder.value = const WebReminder(title: '任务提醒', body: '测试任务');
    await tester.pump();
    expect(find.text('任务提醒'), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const Key('application-body'))),
      const Size(1200, 800),
    );

    await tester.tap(find.byTooltip('关闭提醒'));
    await tester.pump();
    expect(reminder.value, isNull);
    expect(
      tester.getSize(find.byKey(const Key('application-body'))),
      const Size(1200, 800),
    );
  });

  testWidgets('响铃浮条为空或显示时主界面都不会塌缩，点击「关闭铃声」可停铃',
      (tester) async {
    final alarm = ValueNotifier<ActiveAlarmBanner?>(null);
    addTearDown(alarm.dispose);
    var stopCount = 0;

    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: Stack(
              key: const Key('alarm-stack'),
              children: [
                const Positioned.fill(
                  child: ColoredBox(
                    key: Key('alarm-body'),
                    color: Colors.white,
                  ),
                ),
                AlarmBannerOverlay(
                  topInset: 0,
                  isMobile: false,
                  alarmListenable: alarm,
                  onStop: () => stopCount++,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    expect(
      tester.getSize(find.byKey(const Key('alarm-stack'))),
      const Size(1200, 800),
    );
    expect(find.text('关闭铃声'), findsNothing);

    alarm.value = const ActiveAlarmBanner(
      title: '专注结束',
      body: '该休息一下了',
      isPersistent: false,
    );
    await tester.pump();
    expect(find.text('专注结束'), findsOneWidget);
    expect(find.text('该休息一下了'), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const Key('alarm-body'))),
      const Size(1200, 800),
    );

    await tester.tap(find.text('关闭铃声'));
    await tester.pump();
    expect(stopCount, 1);

    alarm.value = null;
    await tester.pump();
    expect(find.text('关闭铃声'), findsNothing);
    expect(
      tester.getSize(find.byKey(const Key('alarm-body'))),
      const Size(1200, 800),
    );
  });

  testWidgets('常驻响铃浮条显示提示文案', (tester) async {
    final alarm = ValueNotifier<ActiveAlarmBanner?>(
      const ActiveAlarmBanner(
        title: '任务提醒',
        body: '喝水',
        isPersistent: true,
      ),
    );
    addTearDown(alarm.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: Stack(
            children: [
              const Positioned.fill(child: SizedBox.expand()),
              AlarmBannerOverlay(
                topInset: 0,
                isMobile: false,
                alarmListenable: alarm,
                onStop: () {},
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.text('喝水（常驻响铃中）'), findsOneWidget);

    alarm.value = const ActiveAlarmBanner(
      title: '任务提醒',
      body: '',
      isPersistent: true,
    );
    await tester.pump();
    expect(find.text('常驻闹钟响铃中'), findsOneWidget);
  });

  testWidgets('回归夹具能复现零尺寸非定位子项导致的 Stack 塌缩', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: Stack(
              key: Key('legacy-stack'),
              children: [
                Positioned.fill(child: ColoredBox(color: Colors.white)),
                SizedBox.shrink(),
              ],
            ),
          ),
        ),
      ),
    );

    expect(tester.getSize(find.byKey(const Key('legacy-stack'))), Size.zero);
  });
}
