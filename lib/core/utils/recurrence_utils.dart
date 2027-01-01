enum RecurrenceFrequency { daily, weekly, monthly, yearly }

class RecurrenceConfig {
  final RecurrenceFrequency frequency;
  final int interval;
  final List<int>? daysOfWeek;
  final List<int>? daysOfMonth;
  final int? dayOfMonth;
  final int? weekOrdinal;
  final int? weekDay;
  final String? monthlyMode;
  final String? weekDayGroup;
  final int? monthOfYear;
  final String? endsAt;
  final int? endsAfterOccurrences;
  final String overflowPolicy;

  RecurrenceConfig({
    required this.frequency,
    this.interval = 1,
    this.daysOfWeek,
    this.daysOfMonth,
    this.dayOfMonth,
    this.weekOrdinal,
    this.weekDay,
    this.monthlyMode,
    this.weekDayGroup,
    this.monthOfYear,
    this.endsAt,
    this.endsAfterOccurrences,
    this.overflowPolicy = 'lastDay',
  });

  Map<String, dynamic> toJson() => {
    'frequency': frequency.name,
    'interval': interval,
    if (daysOfWeek != null) 'daysOfWeek': daysOfWeek,
    if (daysOfMonth != null) 'daysOfMonth': daysOfMonth,
    if (dayOfMonth != null) 'dayOfMonth': dayOfMonth,
    if (weekOrdinal != null) 'weekOrdinal': weekOrdinal,
    if (weekDay != null) 'weekDay': weekDay,
    if (monthlyMode != null) 'monthlyMode': monthlyMode,
    if (weekDayGroup != null) 'weekDayGroup': weekDayGroup,
    if (monthOfYear != null) 'monthOfYear': monthOfYear,
    if (endsAt != null) 'endsAt': endsAt,
    if (endsAfterOccurrences != null)
      'endsAfterOccurrences': endsAfterOccurrences,
    'overflowPolicy': overflowPolicy,
  };

  factory RecurrenceConfig.fromJson(Map<String, dynamic> json) {
    final parsedInterval = _parsePositiveInt(json['interval']) ?? 1;
    final parsedDaysOfWeek = _parseIntListInRange(json['daysOfWeek'], 1, 7);
    final parsedDaysOfMonth = _parseIntListInRange(json['daysOfMonth'], 1, 31);
    final parsedEndsAt = json['endsAt'] is String
        ? (json['endsAt'] as String).trim()
        : null;
    final overflowPolicy = json['overflowPolicy'] == 'skip'
        ? 'skip'
        : 'lastDay';

    return RecurrenceConfig(
      frequency: RecurrenceFrequency.values.firstWhere(
        (e) => e.name == json['frequency'],
        orElse: () => RecurrenceFrequency.daily,
      ),
      interval: parsedInterval,
      daysOfWeek: parsedDaysOfWeek,
      daysOfMonth: parsedDaysOfMonth,
      dayOfMonth: _parseIntInRange(json['dayOfMonth'], 1, 31),
      weekOrdinal: _parseInt(json['weekOrdinal']),
      weekDay: _parseIntInRange(json['weekDay'], 1, 7),
      monthlyMode: json['monthlyMode'] is String
          ? json['monthlyMode'] as String
          : null,
      weekDayGroup: json['weekDayGroup'] is String
          ? json['weekDayGroup'] as String
          : null,
      monthOfYear: _parseIntInRange(json['monthOfYear'], 1, 12),
      endsAt: parsedEndsAt != null && parsedEndsAt.isNotEmpty
          ? parsedEndsAt
          : null,
      endsAfterOccurrences: _parsePositiveInt(json['endsAfterOccurrences']),
      overflowPolicy: overflowPolicy,
    );
  }

  RecurrenceConfig copyWith({
    RecurrenceFrequency? frequency,
    int? interval,
    List<int>? daysOfWeek,
    List<int>? daysOfMonth,
    int? dayOfMonth,
    int? weekOrdinal,
    int? weekDay,
    String? monthlyMode,
    String? weekDayGroup,
    int? monthOfYear,
    String? endsAt,
    int? endsAfterOccurrences,
    String? overflowPolicy,
  }) {
    return RecurrenceConfig(
      frequency: frequency ?? this.frequency,
      interval: interval ?? this.interval,
      daysOfWeek: daysOfWeek ?? this.daysOfWeek,
      daysOfMonth: daysOfMonth ?? this.daysOfMonth,
      dayOfMonth: dayOfMonth ?? this.dayOfMonth,
      weekOrdinal: weekOrdinal ?? this.weekOrdinal,
      weekDay: weekDay ?? this.weekDay,
      monthlyMode: monthlyMode ?? this.monthlyMode,
      weekDayGroup: weekDayGroup ?? this.weekDayGroup,
      monthOfYear: monthOfYear ?? this.monthOfYear,
      endsAt: endsAt ?? this.endsAt,
      endsAfterOccurrences: endsAfterOccurrences ?? this.endsAfterOccurrences,
      overflowPolicy: overflowPolicy ?? this.overflowPolicy,
    );
  }
}

int? _parseInt(dynamic raw) {
  if (raw is int) return raw;
  if (raw is num && raw.isFinite) return raw.toInt();
  return null;
}

int? _parsePositiveInt(dynamic raw) {
  final value = _parseInt(raw);
  if (value == null || value <= 0) return null;
  return value;
}

int? _parseIntInRange(dynamic raw, int min, int max) {
  final value = _parseInt(raw);
  if (value == null || value < min || value > max) return null;
  return value;
}

List<int>? _parseIntListInRange(dynamic raw, int min, int max) {
  if (raw is! List) return null;
  final result = <int>{};
  for (final item in raw) {
    final value = _parseIntInRange(item, min, max);
    if (value != null) {
      result.add(value);
    }
  }
  if (result.isEmpty) return null;
  final sorted = result.toList()..sort();
  return sorted;
}

/// 用 UTC 纯公历日期执行加减运算，避免夏令时切换导致日期停滞或周距偏移。
DateTime _civilDate(DateTime date) =>
    DateTime.utc(date.year, date.month, date.day);

DateTime _toLocalDate(DateTime utcDate) =>
    DateTime(utcDate.year, utcDate.month, utcDate.day);

int _daysInMonth(int year, int month) => DateTime.utc(year, month + 1, 0).day;

DateTime _dateWithOverflow(int year, int month, int day) {
  final daysInMonth = _daysInMonth(year, month);
  if (day <= daysInMonth) return DateTime.utc(year, month, day);
  return DateTime.utc(year, month, daysInMonth);
}

DateTime _nextMonthlyDateWithOverflow(
  DateTime from,
  List<int> sortedDays,
  RecurrenceConfig config,
) {
  if (sortedDays.isEmpty) {
    return _dateWithOverflow(from.year, from.month + config.interval, from.day);
  }
  var target = DateTime.utc(from.year, from.month + config.interval, 1);
  for (var i = 0; i < 240; i++) {
    final daysInTarget = _daysInMonth(target.year, target.month);
    for (final day in sortedDays) {
      if (day <= daysInTarget) {
        return DateTime.utc(target.year, target.month, day);
      }
    }
    if (config.overflowPolicy != 'skip') {
      return _dateWithOverflow(target.year, target.month, sortedDays.first);
    }
    target = DateTime.utc(target.year, target.month + config.interval, 1);
  }
  return _dateWithOverflow(target.year, target.month, sortedDays.first);
}

DateTime _nextYearlyDateWithOverflow(
  DateTime current,
  RecurrenceConfig config,
) {
  var targetYear = current.year + config.interval;
  for (var i = 0; i < 80; i++) {
    if (current.day <= _daysInMonth(targetYear, current.month)) {
      return DateTime.utc(targetYear, current.month, current.day);
    }
    if (config.overflowPolicy != 'skip') {
      return _dateWithOverflow(targetYear, current.month, current.day);
    }
    targetYear += config.interval;
  }
  return _dateWithOverflow(targetYear, current.month, current.day);
}

List<int> _weekDaysForGroup(RecurrenceConfig config) {
  if (config.weekDayGroup == 'weekdays') return [1, 2, 3, 4, 5];
  if (config.weekDayGroup == 'weekend') return [6, 7];
  if (config.weekDayGroup == 'all') return [1, 2, 3, 4, 5, 6, 7];
  return [config.weekDay ?? 1];
}

DateTime? _nthWeekdayOfMonth(
  int year,
  int month,
  int ordinal,
  List<int> weekdays,
) {
  final dates = <DateTime>[];
  final days = _daysInMonth(year, month);
  for (var day = 1; day <= days; day++) {
    final date = DateTime.utc(year, month, day);
    if (weekdays.contains(date.weekday)) dates.add(date);
  }
  if (dates.isEmpty) return null;
  if (ordinal == -1) return dates.last;
  final index = ordinal - 1;
  if (index < 0 || index >= dates.length) return null;
  return dates[index];
}

List<DateTime> getRecurrenceDatesInRange(
  RecurrenceConfig config,
  String anchorDate,
  String startStr,
  String endStr,
) {
  final parsedAnchor = DateTime.tryParse(anchorDate);
  final parsedStart = DateTime.tryParse(startStr);
  final parsedEnd = DateTime.tryParse(endStr);
  if (parsedAnchor == null || parsedStart == null || parsedEnd == null) {
    return const [];
  }

  final dates = <DateTime>[];
  final start = _civilDate(parsedStart);
  final end = _civilDate(parsedEnd);
  var current = _civilDate(parsedAnchor);
  final parsedConfiguredEnd = config.endsAt == null
      ? null
      : DateTime.tryParse(config.endsAt!);
  final configuredEnd = parsedConfiguredEnd == null
      ? null
      : _civilDate(parsedConfiguredEnd);
  final occurrenceLimit = config.endsAfterOccurrences;
  var occurrence = 1;

  // Bound malformed or extremely old synced series so calendar loading cannot
  // get stuck. A valid recurrence always advances to a later date.
  for (var iteration = 0; iteration < 10000; iteration++) {
    if (current.isAfter(end) ||
        (configuredEnd != null && current.isAfter(configuredEnd)) ||
        (occurrenceLimit != null && occurrence > occurrenceLimit)) {
      break;
    }
    if (!current.isBefore(start)) {
      dates.add(_toLocalDate(current));
    }
    final next = _civilDate(getNextDate(current, config));
    if (!next.isAfter(current)) break;
    current = next;
    occurrence++;
  }

  return dates;
}

DateTime getNextDate(DateTime current, RecurrenceConfig config) {
  final base = _civilDate(current);
  final step = config.interval > 0 ? config.interval : 1;
  switch (config.frequency) {
    case RecurrenceFrequency.daily:
      return _toLocalDate(DateTime.utc(base.year, base.month, base.day + step));
    case RecurrenceFrequency.weekly:
      final validDays = <int>{};
      if (config.daysOfWeek != null) {
        for (final day in config.daysOfWeek!) {
          if (day >= 1 && day <= 7) validDays.add(day);
        }
      }
      if (validDays.isNotEmpty) {
        var next = DateTime.utc(base.year, base.month, base.day + 1);
        final anchorWeek = DateTime.utc(
          base.year,
          base.month,
          base.day - (base.weekday - 1),
        );
        for (var count = 0; count < 7 * step + 7; count++) {
          final nextWeek = DateTime.utc(
            next.year,
            next.month,
            next.day - (next.weekday - 1),
          );
          final weekDistance = nextWeek.difference(anchorWeek).inDays ~/ 7;
          final weekAllowed = weekDistance % step == 0;
          if (weekAllowed && validDays.contains(next.weekday)) {
            return _toLocalDate(next);
          }
          next = DateTime.utc(next.year, next.month, next.day + 1);
        }
        return _toLocalDate(next);
      }
      return _toLocalDate(
        DateTime.utc(base.year, base.month, base.day + 7 * step),
      );
    case RecurrenceFrequency.monthly:
      if (config.monthlyMode == 'weekday' && config.weekOrdinal != null) {
        var monthCursor = DateTime.utc(base.year, base.month + step, 1);
        final weekdays = _weekDaysForGroup(config);
        for (var i = 0; i < 48; i++) {
          final next = _nthWeekdayOfMonth(
            monthCursor.year,
            monthCursor.month,
            config.weekOrdinal!,
            weekdays,
          );
          if (next != null) return _toLocalDate(next);
          monthCursor = DateTime.utc(
            monthCursor.year,
            monthCursor.month + step,
            1,
          );
        }
      }
      final rawDays = config.daysOfMonth ?? [config.dayOfMonth ?? base.day];
      final uniqueDays = <int>{};
      for (final day in rawDays) {
        if (day >= 1 && day <= 31) uniqueDays.add(day);
      }
      final sortedDays = uniqueDays.isEmpty
          ? <int>[base.day]
          : (uniqueDays.toList()..sort());
      final currentMonthDays = _daysInMonth(base.year, base.month);
      for (final day in sortedDays) {
        if (day <= base.day) continue;
        if (day <= currentMonthDays) {
          return DateTime(base.year, base.month, day);
        }
        if (config.overflowPolicy != 'skip') {
          final candidate = DateTime.utc(
            base.year,
            base.month,
            currentMonthDays,
          );
          if (candidate.isAfter(base)) {
            return _toLocalDate(candidate);
          }
        }
      }
      return _toLocalDate(
        _nextMonthlyDateWithOverflow(
          base,
          sortedDays,
          config.copyWith(interval: step),
        ),
      );
    case RecurrenceFrequency.yearly:
      return _toLocalDate(
        _nextYearlyDateWithOverflow(base, config.copyWith(interval: step)),
      );
  }
}

DateTime getNextDateOnOrAfter(
  DateTime current,
  RecurrenceConfig config,
  DateTime minimumDate,
) {
  final minimumDay = _civilDate(minimumDate);
  var prev = _civilDate(current);
  var next = _civilDate(getNextDate(prev, config));

  // 防御性上限，避免异常配置造成无限循环。
  for (var i = 0; i < 10000; i++) {
    if (!next.isBefore(minimumDay)) return _toLocalDate(next);
    if (!next.isAfter(prev)) break;
    prev = next;
    next = _civilDate(getNextDate(prev, config));
  }

  return _toLocalDate(next);
}

String getRecurrenceSummary(RecurrenceConfig config) {
  final step = config.interval > 0 ? config.interval : 1;
  String summary;
  switch (config.frequency) {
    case RecurrenceFrequency.daily:
      summary = step == 1 ? '每天' : '每$step天';
      break;
    case RecurrenceFrequency.weekly:
      final days = config.daysOfWeek;
      final suffix = days == null || days.isEmpty
          ? ''
          : '（${days.map(_weekdayLabel).join('、')}）';
      summary = step == 1 ? '每周$suffix' : '每$step周$suffix';
      break;
    case RecurrenceFrequency.monthly:
      final prefix = step == 1 ? '每月' : '每$step个月';
      if (config.monthlyMode == 'weekday') {
        final ordinal = _weekOrdinalLabel(config.weekOrdinal ?? 1);
        final target = _weekDayTargetLabel(config);
        summary = '$prefix$ordinal$target';
      } else {
        final days = <int>{};
        if (config.daysOfMonth != null && config.daysOfMonth!.isNotEmpty) {
          days.addAll(config.daysOfMonth!);
        } else if (config.dayOfMonth != null) {
          days.add(config.dayOfMonth!);
        }
        final sortedDays = days.toList()..sort();
        if (sortedDays.isEmpty) {
          summary = '$prefix按日期';
        } else {
          final hasOverflowRisk = sortedDays.any((day) => day > 28);
          final policySuffix = hasOverflowRisk
              ? (config.overflowPolicy == 'skip' ? '（无此日跳过）' : '（无此日取月末）')
              : '';
          summary = '$prefix${sortedDays.join('、')}日$policySuffix';
        }
      }
      break;
    case RecurrenceFrequency.yearly:
      final prefix = step == 1 ? '每年' : '每$step年';
      final policySuffix = config.overflowPolicy == 'skip' ? '（无此日跳过）' : '';
      summary = '$prefix$policySuffix';
      break;
  }

  if (config.endsAt != null && config.endsAt!.isNotEmpty) {
    return '$summary · 截至${config.endsAt}';
  }
  if (config.endsAfterOccurrences != null) {
    return '$summary · 剩余${config.endsAfterOccurrences}次';
  }
  return summary;
}

String _weekOrdinalLabel(int ordinal) {
  switch (ordinal) {
    case 1:
      return '第一个';
    case 2:
      return '第二个';
    case 3:
      return '第三个';
    case 4:
      return '第四个';
    case -1:
      return '最后一个';
    default:
      return '第$ordinal个';
  }
}

String _weekDayTargetLabel(RecurrenceConfig config) {
  if (config.weekDayGroup == 'weekdays') return '工作日';
  if (config.weekDayGroup == 'weekend') return '周末日';
  if (config.weekDayGroup == 'all') return '自然日';
  return _weekdayLabel(config.weekDay ?? 1);
}

String _weekdayLabel(int weekday) {
  const labels = {
    1: '周一',
    2: '周二',
    3: '周三',
    4: '周四',
    5: '周五',
    6: '周六',
    7: '周日',
  };
  return labels[weekday] ?? '周一';
}
