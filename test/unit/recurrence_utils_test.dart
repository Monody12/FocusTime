import 'package:flutter_test/flutter_test.dart';
import 'package:focus_my_time/core/utils/recurrence_utils.dart';

void main() {
  group('Recurrence utils', () {
    test('monthly skip policy skips invalid month dates', () {
      final config = RecurrenceConfig(
        frequency: RecurrenceFrequency.monthly,
        monthlyMode: 'date',
        daysOfMonth: [31],
        overflowPolicy: 'skip',
      );

      final next = getNextDate(DateTime(2026, 1, 31), config);
      expect(next, DateTime(2026, 3, 31));
    });

    test('yearly skip policy skips non-leap years for Feb 29', () {
      final config = RecurrenceConfig(
        frequency: RecurrenceFrequency.yearly,
        overflowPolicy: 'skip',
      );

      final next = getNextDate(DateTime(2024, 2, 29), config);
      expect(next, DateTime(2028, 2, 29));
    });

    test('weekly custom days use DateTime weekday values', () {
      final config = RecurrenceConfig(
        frequency: RecurrenceFrequency.weekly,
        daysOfWeek: [DateTime.monday, DateTime.friday],
      );

      final next = getNextDate(DateTime(2026, 7, 7), config);
      expect(next.weekday, DateTime.friday);
    });

    test('range respects the configured end date', () {
      final config = RecurrenceConfig(
        frequency: RecurrenceFrequency.daily,
        endsAt: '2026-08-03',
      );

      final dates = getRecurrenceDatesInRange(
        config,
        '2026-08-01',
        '2026-08-01',
        '2026-08-10',
      );

      expect(dates, [
        DateTime(2026, 8, 1),
        DateTime(2026, 8, 2),
        DateTime(2026, 8, 3),
      ]);
    });

    test('range respects the remaining occurrence count', () {
      final config = RecurrenceConfig(
        frequency: RecurrenceFrequency.daily,
        endsAfterOccurrences: 2,
      );

      final dates = getRecurrenceDatesInRange(
        config,
        '2026-08-01',
        '2026-08-01',
        '2026-08-10',
      );

      expect(dates, [DateTime(2026, 8, 1), DateTime(2026, 8, 2)]);
    });

    test('invalid synced interval falls back to one', () {
      final config = RecurrenceConfig.fromJson({
        'frequency': 'daily',
        'interval': 0,
      });

      expect(config.interval, 1);
      expect(getNextDate(DateTime(2026, 8, 1), config), DateTime(2026, 8, 2));
    });

    test('monthly skip policy skips invalid day within same month', () {
      final config = RecurrenceConfig(
        frequency: RecurrenceFrequency.monthly,
        monthlyMode: 'date',
        daysOfMonth: [15, 31],
        overflowPolicy: 'skip',
      );

      final next = getNextDate(DateTime(2026, 2, 15), config);
      expect(next, DateTime(2026, 3, 15));
    });

    test('monthly lastDay policy falls back within same month', () {
      final config = RecurrenceConfig(
        frequency: RecurrenceFrequency.monthly,
        monthlyMode: 'date',
        daysOfMonth: [15, 31],
        overflowPolicy: 'lastDay',
      );

      final next = getNextDate(DateTime(2026, 2, 15), config);
      expect(next, DateTime(2026, 2, 28));
      final afterFallback = getNextDate(DateTime(2026, 2, 28), config);
      expect(afterFallback, DateTime(2026, 3, 15));
    });

    test('empty or invalid synced day arrays are ignored safely', () {
      final weekly = RecurrenceConfig.fromJson({
        'frequency': 'weekly',
        'daysOfWeek': [],
      });
      final monthly = RecurrenceConfig.fromJson({
        'frequency': 'monthly',
        'monthlyMode': 'date',
        'daysOfMonth': [0, 32],
      });

      expect(weekly.daysOfWeek, isNull);
      expect(monthly.daysOfMonth, isNull);
      expect(getNextDate(DateTime(2026, 8, 1), weekly), DateTime(2026, 8, 8));
      expect(getNextDate(DateTime(2026, 8, 1), monthly), DateTime(2026, 9, 1));
    });

    test('overdue daily task advances to tomorrow when minimum is tomorrow', () {
      final config = RecurrenceConfig(frequency: RecurrenceFrequency.daily);
      final tomorrow = DateTime(2027, 1, 2);

      final next = getNextDateOnOrAfter(DateTime(2026, 12, 20), config, tomorrow);
      expect(next, DateTime(2027, 1, 2));
    });

    test('getNextDateOnOrAfter returns next future due date for early completion', () {
      final config = RecurrenceConfig(frequency: RecurrenceFrequency.daily);
      final tomorrow = DateTime(2027, 1, 2);

      final next = getNextDateOnOrAfter(DateTime(2027, 1, 5), config, tomorrow);
      expect(next, DateTime(2027, 1, 6));
    });

    test('getRecurrenceSummary includes detailed schedule and end conditions', () {
      final monthlyDate = RecurrenceConfig(
        frequency: RecurrenceFrequency.monthly,
        monthlyMode: 'date',
        daysOfMonth: [1, 31],
        overflowPolicy: 'skip',
        endsAt: '2027-06-30',
      );
      expect(
        getRecurrenceSummary(monthlyDate),
        '每月1、31日（无此日跳过） · 截至2027-06-30',
      );

      final monthlyWeekday = RecurrenceConfig(
        frequency: RecurrenceFrequency.monthly,
        monthlyMode: 'weekday',
        weekOrdinal: 2,
        weekDay: DateTime.friday,
        weekDayGroup: 'single',
        endsAfterOccurrences: 5,
      );
      expect(getRecurrenceSummary(monthlyWeekday), '每月第二个周五 · 剩余5次');
    });
  });
}
