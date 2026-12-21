import 'dart:async';
import 'dart:developer' as dev;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:focus_my_time/core/utils/app_time.dart';
import 'package:focus_my_time/core/utils/time_utils.dart';
import 'package:focus_my_time/core/services/timer_notification_service.dart';
import 'package:focus_my_time/data/database/app_database.dart';
import 'package:focus_my_time/data/sync/sync_service.dart';
import 'package:focus_my_time/features/tasks/providers/task_provider.dart';
import 'package:focus_my_time/features/tasks/services/reminder_service.dart';

enum TimerMode { singleCore, pomodoro, task }

enum TimerStatus { idle, running, paused, completed }

class SingleCoreConfig {
  final int minDuration;
  const SingleCoreConfig({this.minDuration = 25});
  SingleCoreConfig copyWith({int? minDuration}) =>
      SingleCoreConfig(minDuration: minDuration ?? this.minDuration);
}

class PomodoroConfig {
  final int focusDuration;
  final int breakDuration;
  final int longBreakDuration;
  final int cyclesBeforeLongBreak;
  final bool enableCycle;
  final int maxCycles;
  final bool autoStartNext;
  final bool autoStartBreak;

  const PomodoroConfig({
    this.focusDuration = 25,
    this.breakDuration = 5,
    this.longBreakDuration = 15,
    this.cyclesBeforeLongBreak = 4,
    this.enableCycle = false,
    this.maxCycles = 0,
    this.autoStartNext = false,
    this.autoStartBreak = false,
  });

  PomodoroConfig copyWith({
    int? focusDuration,
    int? breakDuration,
    int? longBreakDuration,
    int? cyclesBeforeLongBreak,
    bool? enableCycle,
    int? maxCycles,
    bool? autoStartNext,
    bool? autoStartBreak,
  }) => PomodoroConfig(
    focusDuration: focusDuration ?? this.focusDuration,
    breakDuration: breakDuration ?? this.breakDuration,
    longBreakDuration: longBreakDuration ?? this.longBreakDuration,
    cyclesBeforeLongBreak: cyclesBeforeLongBreak ?? this.cyclesBeforeLongBreak,
    enableCycle: enableCycle ?? this.enableCycle,
    maxCycles: maxCycles ?? this.maxCycles,
    autoStartNext: autoStartNext ?? this.autoStartNext,
    autoStartBreak: autoStartBreak ?? this.autoStartBreak,
  );
}

class TimerState {
  final TimerMode timerMode;
  final TimerStatus timerStatus;
  final String currentTask;
  final String? currentTaskId;
  final List<String> taskHistory;
  final int totalSeconds;
  final int elapsedSeconds;
  final DateTime? targetTime;

  /// Effective anchor used to recover elapsed time after browser throttling.
  final int startedAt;

  /// Original wall-clock start retained across pause and resume cycles.
  final int sessionStartedAt;
  final int plannedDurationSeconds;
  final SingleCoreConfig singleCoreConfig;
  final PomodoroConfig pomodoroConfig;
  final String timerPhase; // 'focus', 'break', 'long-break'
  final int currentCycle;
  final bool soundEnabled;
  final String notificationDuration; // 'short', 'long', 'persistent'
  final String notificationTemplate;
  final int snoozeDurationMinutes;
  final bool rememberModeChoice; // 是否记住超时后的模式选择
  final String
  preferredModeWhenOverdue; // 超时后偏好的模式: 'singleCore', 'pomodoro', ''

  TimerState({
    this.timerMode = TimerMode.singleCore,
    this.timerStatus = TimerStatus.idle,
    this.currentTask = '',
    this.currentTaskId,
    this.taskHistory = const [],
    this.totalSeconds = 0,
    this.elapsedSeconds = 0,
    this.targetTime,
    this.startedAt = 0,
    this.sessionStartedAt = 0,
    this.plannedDurationSeconds = 0,
    this.singleCoreConfig = const SingleCoreConfig(minDuration: 25),
    this.pomodoroConfig = const PomodoroConfig(),
    this.timerPhase = 'focus',
    this.currentCycle = 0,
    this.soundEnabled = true,
    this.notificationDuration = 'long',
    this.notificationTemplate = '计时完成！{task}',
    this.snoozeDurationMinutes = 10,
    this.rememberModeChoice = false,
    this.preferredModeWhenOverdue = '',
  });

  TimerState copyWith({
    TimerMode? timerMode,
    TimerStatus? timerStatus,
    String? currentTask,
    String? currentTaskId,
    List<String>? taskHistory,
    int? totalSeconds,
    int? elapsedSeconds,
    DateTime? targetTime,
    int? startedAt,
    int? sessionStartedAt,
    int? plannedDurationSeconds,
    SingleCoreConfig? singleCoreConfig,
    PomodoroConfig? pomodoroConfig,
    String? timerPhase,
    int? currentCycle,
    bool? soundEnabled,
    String? notificationDuration,
    String? notificationTemplate,
    int? snoozeDurationMinutes,
    bool? rememberModeChoice,
    String? preferredModeWhenOverdue,
    bool clearTargetTime = false,
  }) => TimerState(
    timerMode: timerMode ?? this.timerMode,
    timerStatus: timerStatus ?? this.timerStatus,
    currentTask: currentTask ?? this.currentTask,
    currentTaskId: currentTaskId ?? this.currentTaskId,
    taskHistory: taskHistory ?? this.taskHistory,
    totalSeconds: totalSeconds ?? this.totalSeconds,
    elapsedSeconds: elapsedSeconds ?? this.elapsedSeconds,
    targetTime: clearTargetTime ? null : (targetTime ?? this.targetTime),
    startedAt: startedAt ?? this.startedAt,
    sessionStartedAt: sessionStartedAt ?? this.sessionStartedAt,
    plannedDurationSeconds:
        plannedDurationSeconds ?? this.plannedDurationSeconds,
    singleCoreConfig: singleCoreConfig ?? this.singleCoreConfig,
    pomodoroConfig: pomodoroConfig ?? this.pomodoroConfig,
    timerPhase: timerPhase ?? this.timerPhase,
    currentCycle: currentCycle ?? this.currentCycle,
    soundEnabled: soundEnabled ?? this.soundEnabled,
    notificationDuration: notificationDuration ?? this.notificationDuration,
    notificationTemplate: notificationTemplate ?? this.notificationTemplate,
    snoozeDurationMinutes: snoozeDurationMinutes ?? this.snoozeDurationMinutes,
    rememberModeChoice: rememberModeChoice ?? this.rememberModeChoice,
    preferredModeWhenOverdue:
        preferredModeWhenOverdue ?? this.preferredModeWhenOverdue,
  );

  int get remainingSeconds =>
      (totalSeconds - elapsedSeconds).clamp(0, totalSeconds);
  double get progress =>
      totalSeconds > 0 ? (elapsedSeconds / totalSeconds).clamp(0.0, 1.0) : 0.0;
  String get formattedTime =>
      formatTime(remainingSeconds.clamp(0, totalSeconds));
}

class TimerNotifier extends StateNotifier<TimerState> {
  Timer? _timer;
  final Ref _ref;

  TimerNotifier(this._ref) : super(TimerState()) {
    _loadState();
    _initNotificationListeners();
  }

  /// 初始化通知中心按钮动作监听
  void _initNotificationListeners() {
    // 1. 计时完成通知监听
    TimerNotificationService.setActionListener(_handleNotificationAction);

    // 2. 任务提醒通知监听
    ReminderService.setActionListener(_handleNotificationAction);
  }

  void _handleNotificationAction(String action) {
    dev.log('[TimerNotifier] 接收到通知动作: $action');

    if (action.startsWith('action:start_focus_task:')) {
      // 先停铃，防止任务未找到时铃声一直响
      TimerNotificationService.stopAlarm();
      final taskId = action.replaceFirst('action:start_focus_task:', '');
      final task = _ref
          .read(taskProvider)
          .tasks
          .where((t) => t.id == taskId)
          .firstOrNull;
      if (task != null) {
        startFocus(taskTitle: task.title, taskId: task.id);
      }
      return;
    }

    if (action.startsWith('action:snooze_reminder:')) {
      TimerNotificationService.stopAlarm();
      final taskId = action.replaceFirst('action:snooze_reminder:', '');
      final nextReminder = AppTime.now().add(
        Duration(minutes: state.snoozeDurationMinutes),
      );
      _ref.read(taskProvider.notifier).setReminder(taskId, nextReminder);
      return;
    }

    switch (action) {
      case 'action:start_break':
        startBreak();
        break;
      case 'action:start_focus':
        startFocus();
        break;
      case 'action:skip_break':
        skipBreak();
        break;
      case 'action:stop_alarm':
        TimerNotificationService.stopAlarm();
        break;
    }
  }

  Future<void> _loadState() async {
    final prefs = await SharedPreferences.getInstance();
    final timerModeStr = prefs.getString('timerMode') ?? 'singleCore';
    final timerStatusStr = prefs.getString('timerStatus') ?? 'idle';
    final timerPhase = prefs.getString('timerPhase') ?? 'focus';
    final currentCycle = prefs.getInt('currentCycle') ?? 0;
    final singleCoreMinDuration = prefs.getInt('singleCoreMinDuration') ?? 25;
    final focusDuration = prefs.getInt('focusDuration') ?? 25;
    final breakDuration = prefs.getInt('breakDuration') ?? 5;
    final longBreakDuration = prefs.getInt('longBreakDuration') ?? 15;
    final cyclesBeforeLongBreak = prefs.getInt('cyclesBeforeLongBreak') ?? 4;
    final enableCycle = prefs.getBool('enableCycle') ?? false;
    final autoStartNext = prefs.getBool('autoStartNext') ?? false;
    final autoStartBreak = prefs.getBool('autoStartBreak') ?? false;
    final soundEnabled = prefs.getBool('soundEnabled') ?? true;
    final notificationDuration =
        prefs.getString('notificationDuration') ?? 'long';
    final notificationTemplate =
        prefs.getString('notificationTemplate') ?? '计时完成！{task}';
    final snoozeDurationMinutes = prefs.getInt('snoozeDurationMinutes') ?? 10;
    final rememberModeChoice = prefs.getBool('rememberModeChoice') ?? false;
    final preferredModeWhenOverdue =
        prefs.getString('preferredModeWhenOverdue') ?? '';
    final taskHistoryStr = prefs.getString('taskHistory') ?? '';
    final taskHistory = taskHistoryStr.isEmpty
        ? <String>[]
        : taskHistoryStr.split(',').take(20).toList();

    // Timer running state
    final currentTask = prefs.getString('currentTask') ?? '';
    final currentTaskId = prefs.getString('currentTaskId');
    final totalSeconds = prefs.getInt('totalSeconds') ?? 0;
    final savedElapsedSeconds = prefs.getInt('elapsedSeconds') ?? 0;
    final startedAt = prefs.getInt('startedAt') ?? 0;
    final sessionStartedAt = prefs.getInt('sessionStartedAt') ?? startedAt;
    final plannedDurationSeconds = prefs.getInt('plannedDurationSeconds') ?? 0;
    final targetTimeStr = prefs.getString('targetTime');

    DateTime? targetTime;
    if (targetTimeStr != null) {
      targetTime = DateTime.tryParse(targetTimeStr);
    }

    // If timer was running, calculate actual elapsed time
    int elapsedSeconds = savedElapsedSeconds;
    if (timerStatusStr == 'running' && startedAt > 0) {
      final recovered =
          (DateTime.now().millisecondsSinceEpoch - startedAt) ~/ 1000;
      elapsedSeconds = recovered < savedElapsedSeconds
          ? savedElapsedSeconds
          : recovered;
      if (totalSeconds > 0) {
        elapsedSeconds = elapsedSeconds.clamp(0, totalSeconds);
      }
    }

    state = state.copyWith(
      timerMode: timerModeStr == 'pomodoro'
          ? TimerMode.pomodoro
          : timerModeStr == 'task'
          ? TimerMode.task
          : TimerMode.singleCore,
      timerStatus: timerStatusStr == 'running'
          ? TimerStatus.running
          : timerStatusStr == 'paused'
          ? TimerStatus.paused
          : TimerStatus
                .idle, // Reset completed to idle on app restart as requested
      timerPhase: timerPhase,
      currentCycle: currentCycle,
      currentTask: currentTask,
      currentTaskId: currentTaskId,
      totalSeconds: totalSeconds,
      elapsedSeconds: elapsedSeconds,
      startedAt: startedAt,
      sessionStartedAt: sessionStartedAt,
      plannedDurationSeconds: plannedDurationSeconds,
      targetTime: targetTime,
      clearTargetTime: targetTime == null,
      singleCoreConfig: SingleCoreConfig(minDuration: singleCoreMinDuration),
      pomodoroConfig: PomodoroConfig(
        focusDuration: focusDuration,
        breakDuration: breakDuration,
        longBreakDuration: longBreakDuration,
        cyclesBeforeLongBreak: cyclesBeforeLongBreak,
        enableCycle: enableCycle,
        autoStartNext: autoStartNext,
        autoStartBreak: autoStartBreak,
      ),
      soundEnabled: soundEnabled,
      notificationDuration: notificationDuration,
      notificationTemplate: notificationTemplate,
      snoozeDurationMinutes: snoozeDurationMinutes,
      rememberModeChoice: rememberModeChoice,
      preferredModeWhenOverdue: preferredModeWhenOverdue,
      taskHistory: taskHistory,
    );

    // If timer was running, restart the timer
    if (timerStatusStr == 'running' && startedAt > 0) {
      _startTimer();
    }
  }

  Future<void> _saveState() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('timerMode', state.timerMode.name);
    await prefs.setString('timerStatus', state.timerStatus.name);
    await prefs.setString('timerPhase', state.timerPhase);
    await prefs.setInt('currentCycle', state.currentCycle);
    await prefs.setString('currentTask', state.currentTask);
    if (state.currentTaskId != null) {
      await prefs.setString('currentTaskId', state.currentTaskId!);
    } else {
      await prefs.remove('currentTaskId');
    }
    await prefs.setInt('totalSeconds', state.totalSeconds);
    await prefs.setInt('elapsedSeconds', state.elapsedSeconds);
    await prefs.setInt('startedAt', state.startedAt);
    await prefs.setInt('sessionStartedAt', state.sessionStartedAt);
    await prefs.setInt('plannedDurationSeconds', state.plannedDurationSeconds);
    if (state.targetTime != null) {
      await prefs.setString('targetTime', state.targetTime!.toIso8601String());
    } else {
      await prefs.remove('targetTime');
    }
    await prefs.setInt(
      'singleCoreMinDuration',
      state.singleCoreConfig.minDuration,
    );
    await prefs.setInt('focusDuration', state.pomodoroConfig.focusDuration);
    await prefs.setInt('breakDuration', state.pomodoroConfig.breakDuration);
    await prefs.setInt(
      'longBreakDuration',
      state.pomodoroConfig.longBreakDuration,
    );
    await prefs.setInt(
      'cyclesBeforeLongBreak',
      state.pomodoroConfig.cyclesBeforeLongBreak,
    );
    await prefs.setBool('enableCycle', state.pomodoroConfig.enableCycle);
    await prefs.setBool('autoStartNext', state.pomodoroConfig.autoStartNext);
    await prefs.setBool('autoStartBreak', state.pomodoroConfig.autoStartBreak);
    await prefs.setBool('soundEnabled', state.soundEnabled);
    await prefs.setString('notificationDuration', state.notificationDuration);
    await prefs.setString('notificationTemplate', state.notificationTemplate);
    await prefs.setInt('snoozeDurationMinutes', state.snoozeDurationMinutes);
    await prefs.setBool('rememberModeChoice', state.rememberModeChoice);
    await prefs.setString(
      'preferredModeWhenOverdue',
      state.preferredModeWhenOverdue,
    );
    await prefs.setString('taskHistory', state.taskHistory.join(','));
  }

  void setTimerMode(TimerMode mode) {
    state = state.copyWith(timerMode: mode);
    _saveState();
  }

  void updateSingleCoreConfig(SingleCoreConfig config) {
    state = state.copyWith(singleCoreConfig: config);
    _saveState();
  }

  void updatePomodoroConfig(PomodoroConfig config) {
    state = state.copyWith(pomodoroConfig: config);
    _saveState();
  }

  void toggleSound() {
    final wasEnabled = state.soundEnabled;
    state = state.copyWith(soundEnabled: !state.soundEnabled);
    // 关闭提示音时立即停止正在响的铃声
    if (wasEnabled && !state.soundEnabled) {
      TimerNotificationService.stopAlarm();
    }
    _saveState();
  }

  void setNotificationDuration(String duration) {
    state = state.copyWith(notificationDuration: duration);
    _saveState();
  }

  void setNotificationTemplate(String template) {
    state = state.copyWith(notificationTemplate: template);
    _saveState();
  }

  void setSnoozeDuration(int minutes) {
    state = state.copyWith(snoozeDurationMinutes: minutes);
    _saveState();
  }

  void setRememberModeChoice(bool value) {
    state = state.copyWith(rememberModeChoice: value);
    _saveState();
  }

  void setPreferredModeWhenOverdue(String mode) {
    state = state.copyWith(preferredModeWhenOverdue: mode);
    _saveState();
  }

  void setCurrentTask(String task) {
    state = state.copyWith(currentTask: task);
    // 添加到历史记录
    final history = state.taskHistory.where((t) => t != task).toList();
    state = state.copyWith(taskHistory: [task, ...history].take(20).toList());
    _saveState();
  }

  void removeFromHistory(String task) {
    state = state.copyWith(
      taskHistory: state.taskHistory.where((t) => t != task).toList(),
    );
    _saveState();
  }

  void startFocus({String? taskTitle, String? taskId}) {
    // 停止铃声提醒
    TimerNotificationService.stopAlarm();

    // 检查任务预期时间
    if (taskId != null) {
      final task = _ref
          .read(taskProvider)
          .tasks
          .where((t) => t.id == taskId)
          .firstOrNull;
      if (task != null &&
          task.expectedMinutes != null &&
          task.expectedMinutes! > 0) {
        // 计算已专注时间并检查是否超时
        _checkTaskExpectedTimeAndPrompt(
          task.id,
          task.title,
          task.expectedMinutes!,
        );
        return;
      }
    }

    _doStartFocus(taskTitle: taskTitle, taskId: taskId);
  }

  Future<void> _checkTaskExpectedTimeAndPrompt(
    String taskId,
    String taskTitle,
    int expectedMinutes,
  ) async {
    // 计算任务已专注时间
    final sessions = await AppDatabase.getSessionsByTaskId(taskId);
    int spentSeconds = 0;
    for (final s in sessions) {
      spentSeconds += (s['durationSeconds'] as int? ?? 0);
    }

    final remainingSeconds = calculateTaskRemainingSeconds(
      expectedMinutes,
      spentSeconds,
    );

    if (remainingSeconds <= 0) {
      // 已超时，弹出选择模式对话框
      // 如果记住选择且有偏好模式，直接使用
      if (state.rememberModeChoice &&
          state.preferredModeWhenOverdue.isNotEmpty) {
        final mode = state.preferredModeWhenOverdue == 'pomodoro'
            ? TimerMode.pomodoro
            : TimerMode.singleCore;
        _doStartFocus(taskTitle: taskTitle, taskId: taskId, overrideMode: mode);
        return;
      }
      // 需要用户选择模式
      _showOverdueModeDialog(taskId, taskTitle);
    } else {
      // 正常开始专注
      _doStartFocus(
        taskTitle: taskTitle,
        taskId: taskId,
        taskExpectedSeconds: remainingSeconds,
      );
    }
  }

  void _showOverdueModeDialog(String taskId, String taskTitle) {
    // 通过 event 通知 UI 显示对话框
    // 创建一个 stream/broadcast 来触发 UI 对话框
    _overdueTaskId = taskId;
    _overdueTaskTitle = taskTitle;
    _ref.read(overdueModeDialogProvider.notifier).state =
        DateTime.now().millisecondsSinceEpoch;
  }

  String? _overdueTaskId;
  String? _overdueTaskTitle;

  void confirmOverdueMode(TimerMode mode) {
    if (_overdueTaskId != null && _overdueTaskTitle != null) {
      _doStartFocus(
        taskTitle: _overdueTaskTitle,
        taskId: _overdueTaskId,
        overrideMode: mode,
      );
      _overdueTaskId = null;
      _overdueTaskTitle = null;
    }
  }

  void _doStartFocus({
    String? taskTitle,
    String? taskId,
    TimerMode? overrideMode,
    int? taskExpectedSeconds,
  }) {
    final now = AppTime.now();
    int totalSeconds;
    DateTime? target;
    final effectiveMode = overrideMode ?? state.timerMode;

    if (effectiveMode == TimerMode.singleCore) {
      final result = calculateSingleCoreTarget(
        state.singleCoreConfig.minDuration,
      );
      totalSeconds = result.durationMinutes * 60;
      target = result.targetTime;
    } else if (effectiveMode == TimerMode.pomodoro) {
      totalSeconds = state.pomodoroConfig.focusDuration * 60;
    } else {
      // task 模式：有预期时间用预期时间，否则用单核配置
      if (taskExpectedSeconds != null && taskExpectedSeconds > 0) {
        totalSeconds = taskExpectedSeconds;
      } else {
        final result = calculateSingleCoreTarget(
          state.singleCoreConfig.minDuration,
        );
        totalSeconds = result.durationMinutes * 60;
        target = result.targetTime;
      }
    }

    final startedAt = now.millisecondsSinceEpoch;
    state = state.copyWith(
      timerStatus: TimerStatus.running,
      timerPhase: 'focus',
      currentTask: taskTitle ?? state.currentTask,
      currentTaskId: taskId ?? state.currentTaskId,
      totalSeconds: totalSeconds,
      elapsedSeconds: 0,
      targetTime: target,
      clearTargetTime: target == null,
      startedAt: startedAt,
      sessionStartedAt: startedAt,
      plannedDurationSeconds: totalSeconds,
    );

    _startTimer();
    _saveState();
  }

  /// 开始休息阶段
  void startBreak() {
    // 停止铃声提醒
    TimerNotificationService.stopAlarm();

    if (state.timerMode != TimerMode.pomodoro) return;

    // 逻辑修复：优先检查 timerPhase，因为在手动模式下，currentCycle 可能在专注结束时已被重置
    final isLongBreak =
        state.timerPhase == 'long-break' ||
        state.currentCycle >= state.pomodoroConfig.cyclesBeforeLongBreak;

    final breakSeconds =
        (isLongBreak
            ? state.pomodoroConfig.longBreakDuration
            : state.pomodoroConfig.breakDuration) *
        60;

    final startedAt = DateTime.now().millisecondsSinceEpoch;
    state = state.copyWith(
      timerStatus: TimerStatus.running,
      timerPhase: isLongBreak ? 'long-break' : 'break',
      totalSeconds: breakSeconds,
      elapsedSeconds: 0,
      clearTargetTime: true,
      startedAt: startedAt,
      sessionStartedAt: startedAt,
      plannedDurationSeconds: breakSeconds,
    );

    _startTimer();
    _saveState();
  }

  void skipBreak() {
    // 停止铃声提醒
    TimerNotificationService.stopAlarm();

    if (state.timerMode != TimerMode.pomodoro) return;
    if (state.timerPhase == 'idle' || state.timerPhase == 'focus') return;

    final shouldResetCycle = state.timerPhase == 'long-break';
    final focusSeconds = state.pomodoroConfig.focusDuration * 60;

    state = state.copyWith(
      timerStatus: TimerStatus.idle,
      timerPhase: 'focus',
      currentCycle: shouldResetCycle ? 0 : state.currentCycle,
      totalSeconds: focusSeconds,
      elapsedSeconds: 0,
      clearTargetTime: true,
      startedAt: 0,
      sessionStartedAt: 0,
      plannedDurationSeconds: 0,
    );

    _stopTimer();
    _saveState();
  }

  void pauseFocus() {
    final elapsed = _currentElapsedSeconds();
    _stopTimer();
    // 暂停时也停止铃声，防止极端情况下铃声一直响
    TimerNotificationService.stopAlarm();
    if (state.totalSeconds > 0 && elapsed >= state.totalSeconds) {
      state = state.copyWith(elapsedSeconds: state.totalSeconds);
      _onComplete();
      return;
    }
    state = state.copyWith(
      timerStatus: TimerStatus.paused,
      elapsedSeconds: elapsed,
    );
    _saveState();
  }

  void resumeFocus() {
    // Recalculate startedAt to be current time minus already elapsed
    final now = DateTime.now();
    final elapsedBeforePause = state.elapsedSeconds;
    final newStartedAt =
        now.millisecondsSinceEpoch - (elapsedBeforePause * 1000);
    state = state.copyWith(
      timerStatus: TimerStatus.running,
      startedAt: newStartedAt,
    );
    _startTimer();
    _saveState();
  }

  void resetFocus() {
    // 停止铃声提醒
    TimerNotificationService.stopAlarm();

    // 保存未完成的专注记录（>60秒），暂停时不计入暂停时长。
    if (state.sessionStartedAt > 0 &&
        state.timerPhase == 'focus' &&
        state.timerStatus != TimerStatus.completed) {
      final elapsed = _currentElapsedSeconds();
      if (elapsed >= 60) {
        _saveFocusSession(false);
      }
    }

    _stopTimer();
    state = state.copyWith(
      timerStatus: TimerStatus.idle,
      timerPhase: 'focus',
      currentCycle: 0,
      totalSeconds: 0,
      elapsedSeconds: 0,
      clearTargetTime: true,
      startedAt: 0,
      sessionStartedAt: 0,
      plannedDurationSeconds: 0,
    );
    _saveState();
  }

  void _startTimer() {
    _stopTimer();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final elapsed = _currentElapsedSeconds();
      if (elapsed >= state.totalSeconds) {
        // 计时到达目标时间
        state = state.copyWith(elapsedSeconds: state.totalSeconds);
        _onComplete();
      } else {
        // 基于绝对开始时间计算，浏览器后台节流后恢复时仍能立即校正。
        state = state.copyWith(elapsedSeconds: elapsed);
      }
    });
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  int _currentElapsedSeconds() {
    if (state.timerStatus != TimerStatus.running) {
      return state.elapsedSeconds;
    }
    if (state.startedAt <= 0) return state.elapsedSeconds + 1;
    final calculated =
        (DateTime.now().millisecondsSinceEpoch - state.startedAt) ~/ 1000;
    final monotonic = calculated < state.elapsedSeconds
        ? state.elapsedSeconds
        : calculated;
    if (state.totalSeconds <= 0) return monotonic.clamp(0, 1 << 31);
    return monotonic.clamp(0, state.totalSeconds);
  }

  void _onComplete() {
    _stopTimer();

    // 记录刚刚结束的阶段，用于通知显示
    final finishedPhase = state.timerPhase;
    // 捕获完成的时长，防止在状态重置后变为 0
    final completedDuration = state.totalSeconds;

    // 番茄工作法逻辑
    if (state.timerMode == TimerMode.pomodoro) {
      if (state.timerPhase == 'focus') {
        // 专注阶段完成
        _saveFocusSession(true); // 保存完成的专注记录

        final newCycle = state.currentCycle + 1;
        final isLongBreak =
            state.pomodoroConfig.enableCycle &&
            newCycle >= state.pomodoroConfig.cyclesBeforeLongBreak;

        if (state.pomodoroConfig.autoStartBreak) {
          // 自动模式：专注结束直接开始休息
          startBreak();
          // 长休息后重置 cycle 计数（此处 reset 不会影响 startBreak 因为 startBreak 是同步执行的）
          if (isLongBreak) {
            state = state.copyWith(currentCycle: 0);
          }
        } else {
          // 手动模式：进入 completed 状态，等待用户在 UI 上点击”开始休息”
          // 这里提前设置好 timerPhase，确保用户点击时能正确识别是长休息还是短休息
          state = state.copyWith(
            timerStatus: TimerStatus.completed,
            timerPhase: isLongBreak ? 'long-break' : 'break',
            currentCycle: isLongBreak ? 0 : newCycle,
          );
        }
      } else {
        // 休息阶段完成
        if (state.pomodoroConfig.autoStartNext) {
          // 自动开始下一轮专注
          startFocus();
        } else {
          // 手动模式：进入 idle 状态
          state = state.copyWith(
            timerStatus: TimerStatus.idle,
            timerPhase: 'focus',
            startedAt: 0,
            sessionStartedAt: 0,
            plannedDurationSeconds: 0,
            clearTargetTime: true,
          );
        }
      }
    } else if (state.timerMode == TimerMode.singleCore) {
      // 单核工作法完成
      _saveFocusSession(true);
      state = state.copyWith(timerStatus: TimerStatus.completed);
    } else {
      // 任务模式完成
      _saveFocusSession(true);
      state = state.copyWith(
        timerStatus: TimerStatus.idle,
        timerPhase: 'focus',
        totalSeconds: 0,
        elapsedSeconds: 0,
        startedAt: 0,
        sessionStartedAt: 0,
        plannedDurationSeconds: 0,
        clearTargetTime: true,
      );
    }

    // 所有阶段结束后保存状态并触发铃声/系统通知
    _saveState();
    _triggerCompletionNotification(finishedPhase, completedDuration);
  }

  String _formatDuration(int totalSeconds) {
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    if (minutes > 0 && seconds > 0) return '$minutes分$seconds秒';
    if (minutes > 0) return '$minutes分钟';
    return '$seconds秒';
  }

  /// 计时结束时触发铃声 + Windows 通知中心 Toast + 应用内弹窗
  void _triggerCompletionNotification(
    String finishedPhase,
    int completedDuration,
  ) {
    final task = state.currentTask.isNotEmpty ? state.currentTask : null;
    final template = state.notificationTemplate;
    final durationStr = _formatDuration(completedDuration);
    final modeStr = state.timerMode == TimerMode.singleCore ? '单核工作法' : '番茄工作法';
    // 替换模板中的占位符
    var body = template
        .replaceAll('{duration}', durationStr)
        .replaceAll('{mode}', modeStr);
    body = task != null
        ? body.replaceAll('{task}', task)
        : body.replaceAll('！{task}', '！').replaceAll('{task}', '');

    // 根据刚刚结束的阶段决定通知标题
    String title;
    if (finishedPhase == 'focus') {
      title = '🎉 专注完成！';
    } else if (finishedPhase == 'long-break') {
      title = '☕ 长休息结束';
    } else {
      title = '⏰ 休息结束';
    }

    // 异步触发，不阻塞计时器状态更新
    TimerNotificationService.triggerAlarm(
      title: title,
      body: body,
      soundEnabled: state.soundEnabled,
      phase: finishedPhase,
      duration: state.notificationDuration,
    );
  }

  /// 退出应用前的收尾：和 resetFocus 相同的保存条件（专注阶段且已满 60 秒），
  /// 但会等专注记录写库完成后才返回，避免进程在落库前结束。不改变计时状态。
  Future<void> prepareForExit() async {
    TimerNotificationService.stopAlarm();
    if (state.sessionStartedAt > 0 &&
        state.timerPhase == 'focus' &&
        state.timerStatus != TimerStatus.completed) {
      final elapsed = _currentElapsedSeconds();
      if (elapsed >= 60) {
        await _persistFocusSession(false);
      }
    }
  }

  void _saveFocusSession(bool completed) {
    unawaited(_persistFocusSession(completed));
  }

  Future<void> _persistFocusSession(bool completed) async {
    if (state.sessionStartedAt == 0) return;
    final elapsed = _currentElapsedSeconds();
    if (elapsed < 60) return;

    final taskId = state.currentTaskId;
    final taskTitle = state.currentTask.isNotEmpty
        ? state.currentTask
        : '（未设置）';
    final timerMode = state.timerMode.name;
    final plannedDurationSeconds = state.plannedDurationSeconds;
    final sessionStartedAt = state.sessionStartedAt;
    final completedAt = DateTime.now().millisecondsSinceEpoch;

    try {
        await AppDatabase.addFocusSession(
          taskId: taskId,
          taskTitle: taskTitle,
          timerMode: timerMode,
          durationSeconds: elapsed,
          plannedDurationSeconds: plannedDurationSeconds,
          completed: completed,
          startedAt: sessionStartedAt,
          completedAt: completedAt,
        );
        if (!mounted) return;
        _ref.read(sessionUpdateProvider.notifier).state++;
        if (SyncService.isLoggedIn) {
          SyncService.triggerBackgroundSync();
        }
      } catch (error, stackTrace) {
        dev.log(
          '[TimerNotifier] 保存专注记录失败',
          error: error,
          stackTrace: stackTrace,
        );
    }
  }

  @override
  void dispose() {
    _stopTimer();
    super.dispose();
  }
}

final timerProvider = StateNotifierProvider<TimerNotifier, TimerState>((ref) {
  return TimerNotifier(ref);
});

final sessionUpdateProvider = StateProvider<int>((ref) => 0);

/// 触发超时任务模式选择对话框的时间戳
final overdueModeDialogProvider = StateProvider<int>((ref) => 0);
