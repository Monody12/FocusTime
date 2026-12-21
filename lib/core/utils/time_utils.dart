import 'package:focus_my_time/core/utils/app_time.dart';

String formatTime(int totalSeconds) {
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
}

({int durationMinutes, DateTime targetTime}) calculateSingleCoreTarget(
  int minDuration,
) {
  final now = AppTime.now();
  final minute = now.minute;

  // 找到下一个整点或半点
  DateTime nextTarget;
  if (minute < 30) {
    nextTarget = AppTime.create(now.year, now.month, now.day, now.hour, 30);
  } else {
    nextTarget = AppTime.create(now.year, now.month, now.day, now.hour + 1, 0);
  }

  int durationMinutes = nextTarget.difference(now).inMinutes;

  // 如果不足最小时长，继续跳到下一个整点/半点
  while (durationMinutes < minDuration) {
    nextTarget = nextTarget.add(const Duration(minutes: 30));
    durationMinutes = nextTarget.difference(now).inMinutes;
  }

  return (durationMinutes: durationMinutes, targetTime: nextTarget);
}

/// 任务模式倒计时的剩余秒数：预计分钟 × 60 − 已专注秒数。
/// 剩余不足 0 秒时返回 0，由调用方走超时分支。
int calculateTaskRemainingSeconds(int expectedMinutes, int spentSeconds) {
  final remainingSeconds = expectedMinutes * 60 - spentSeconds;
  if (remainingSeconds <= 0) {
    return 0;
  }
  return remainingSeconds;
}

String formatDate(DateTime date) {
  return AppTime.formatDate(date);
}

String formatTimeOfDay(DateTime date) {
  return AppTime.formatTime(date);
}
