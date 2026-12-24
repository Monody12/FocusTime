import 'dart:async';
import 'dart:developer' as dev;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:windows_notification/windows_notification.dart';
import 'package:windows_notification/notification_message.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:focus_my_time/core/platform/platform_info.dart';
import 'package:focus_my_time/core/services/timer_notification_service.dart';
import 'package:focus_my_time/core/utils/app_time.dart';
import 'package:focus_my_time/features/tasks/providers/task_provider.dart';
import 'package:focus_my_time/features/calendar/services/calendar_service.dart';
import 'package:focus_my_time/data/database/app_database.dart';
import 'package:focus_my_time/data/sync/sync_service.dart';

/// 任务提醒服务
/// 职责：管理任务的定时提醒通知，支持 Android (系统级调度) 和 Windows (应用级调度)
class ReminderService {
  static const int _fnvOffsetBasis = 0x811C9DC5;
  static const int _fnvPrime = 0x01000193;

  // 与 TimerNotificationService 共享同一个插件实例和初始化配置
  static FlutterLocalNotificationsPlugin get _localPlugin =>
      TimerNotificationService.localNotifier;
  static WindowsNotification? get _winNotifier =>
      TimerNotificationService.windowsNotifier;
  static bool _initialized = false;

  // 用于追踪 Windows 端的内存定时器，以便在任务删除或提醒更改时取消它们
  static final Map<String, dynamic> _windowsTimers = {};
  // 记录本次会话已弹过的 Windows 错过提醒（taskId:reminderAt），避免反复 refreshAll 重复弹窗
  static final Set<String> _shownMissedWindowsReminders = <String>{};
  static final Map<String, Timer> _macOsAlarmTimers = {};
  static final Map<String, Timer> _webTimers = {};
  static bool _refreshInProgress = false; // 防止并发 refreshAll
  static bool _refreshPending = false; // 有等待中的 refreshAll 请求

  static final scaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>();

  /// 设置通知动作监听器（统一转发至 TimerNotificationService，避免多实例回调互相覆盖）
  static void setActionListener(Function(String) listener) {
    TimerNotificationService.setActionListener(listener);
  }

  /// 初始化服务，设置时区和通知通道
  static Future<void> initialize() async {
    if (_initialized) return;

    // 1. 初始化时区数据 (用于 Android 调度，确保通知在本地时间准时弹出)
    tz.initializeTimeZones();
    final dynamic timeZoneValue = await FlutterTimezone.getLocalTimezone();
    // 兼容不同版本的 flutter_timezone 插件
    // 有些版本返回 String，有些返回 TimezoneInfo 对象
    String timeZoneName;
    if (timeZoneValue is String) {
      timeZoneName = timeZoneValue;
    } else {
      // 尝试获取 .name 属性，或者从 toString() 中解析出名称
      try {
        timeZoneName =
            (timeZoneValue as dynamic).name ?? timeZoneValue.toString();
      } catch (e) {
        timeZoneName = timeZoneValue.toString();
      }
    }

    // 如果 toString 包含了 "TimezoneInfo(" 前缀，则尝试提取括号内的内容
    if (timeZoneName.contains('TimezoneInfo(')) {
      final match = RegExp(r'TimezoneInfo\(([^,]+)').firstMatch(timeZoneName);
      if (match != null) {
        timeZoneName = match.group(1)!;
      }
    }

    try {
      tz.setLocalLocation(tz.getLocation(timeZoneName));
    } catch (e) {
      dev.log('[ReminderService] 时区解析失败: $timeZoneName, 尝试降级策略。$e');
      try {
        final offsetHours = DateTime.now().timeZoneOffset.inHours;
        if (offsetHours == 8) {
          tz.setLocalLocation(tz.getLocation('Asia/Shanghai'));
        } else {
          tz.setLocalLocation(tz.UTC);
        }
      } catch (fallbackError) {
        tz.setLocalLocation(tz.UTC);
      }
    }

    // 2. 初始化本地通知与 Windows 通知客户端
    // 统一复用 TimerNotificationService 的单实例初始化，避免重复注册回调互相覆盖
    if (PlatformInfo.isAndroid ||
        PlatformInfo.isMacOS ||
        PlatformInfo.isWindows) {
      await TimerNotificationService.initialize();
    }

    _initialized = true;
    dev.log('[ReminderService] 初始化完成, 时区: $timeZoneName');
  }

  /// 请求通知权限（跨平台）
  ///
  /// - Android: 通过 permission_handler 请求 POST_NOTIFICATIONS 权限
  /// - macOS: 通过 flutter_local_notifications 的 macOS 实现请求弹窗/声音/角标权限
  /// - Windows: 无需权限，直接返回 true
  static Future<bool> requestNotificationPermission() async {
    if (!_initialized) await initialize();

    if (PlatformInfo.isAndroid) {
      final status = await Permission.notification.request();
      return status.isGranted;
    }

    if (PlatformInfo.isMacOS) {
      // macOS 不能使用 permission_handler（它没有 macOS 实现），
      // 必须通过 flutter_local_notifications 的 macOS 平台插件来请求权限
      final macOsPlugin = _localPlugin
          .resolvePlatformSpecificImplementation<
            MacOSFlutterLocalNotificationsPlugin
          >();
      final granted = await macOsPlugin?.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
      return granted ?? false;
    }

    if (PlatformInfo.isWeb) {
      return TimerNotificationService.requestWebPermission();
    }

    return PlatformInfo.isWindows;
  }

  /// 打开系统通知设置页面（跨平台）
  ///
  /// macOS: 通过 URL scheme 直接跳转到系统设置的通知面板
  /// 其他平台: 使用 permission_handler 的 openAppSettings
  static Future<void> openNotificationSettings() async {
    if (PlatformInfo.isWeb) return;
    if (PlatformInfo.isMacOS) {
      final opened = await launchUrl(
        Uri.parse(
          'x-apple.systempreferences:com.apple.Notifications-Settings.extension',
        ),
        mode: LaunchMode.externalApplication,
      );
      if (!opened) await openAppSettings();
      return;
    }

    await openAppSettings();
  }

  /// 检查是否已获得通知权限（跨平台，不弹请求对话框）
  ///
  /// - Android: 通过 permission_handler 检查
  /// - macOS: 通过 flutter_local_notifications 的 macOS 实现检查
  ///   isEnabled = 系统通知总开关，isAlertEnabled = 横幅/弹窗开关
  /// - Windows: 无需权限，始终返回 true
  static Future<bool> _hasNotificationPermission() async {
    if (PlatformInfo.isWeb) return true;
    if (PlatformInfo.isAndroid) {
      return Permission.notification.isGranted;
    }

    if (PlatformInfo.isMacOS) {
      final macOsPlugin = _localPlugin
          .resolvePlatformSpecificImplementation<
            MacOSFlutterLocalNotificationsPlugin
          >();
      final permissions = await macOsPlugin?.checkPermissions();
      // macOS 通知权限包含多个维度，任一维度开启即视为有权限
      return permissions?.isEnabled == true ||
          permissions?.isAlertEnabled == true;
    }

    return PlatformInfo.isWindows;
  }

  /// 发送一个即时测试通知，用于验证通知通道是否畅通
  static Future<void> showImmediateTestNotification() async {
    if (!_initialized) await initialize();

    if (PlatformInfo.isWeb) {
      await TimerNotificationService.triggerAlarm(
        title: '测试提醒',
        body: '浏览器页面运行期间可播放提醒铃声。',
        soundEnabled: true,
        duration: 'short',
      );
      return;
    }

    if ((PlatformInfo.isAndroid || PlatformInfo.isMacOS) &&
        !await _hasNotificationPermission()) {
      final granted = await requestNotificationPermission();
      if (!granted) {
        await openNotificationSettings();
        throw Exception('通知权限未开启');
      }
    }

    if (PlatformInfo.isAndroid || PlatformInfo.isMacOS) {
      const AndroidNotificationDetails androidDetails =
          AndroidNotificationDetails(
            'task_reminders',
            '任务提醒',
            importance: Importance.max,
            priority: Priority.high,
          );
      const DarwinNotificationDetails darwinDetails = DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
        presentBanner: true,
        presentList: true,
        interruptionLevel: InterruptionLevel.timeSensitive,
      );
      const NotificationDetails details = NotificationDetails(
        android: androidDetails,
        macOS: darwinDetails,
      );
      await _localPlugin.show(999, '测试通知', '如果你看到了这条消息，说明通知通道正常。', details);
    } else if (PlatformInfo.isWindows) {
      final message = NotificationMessage.fromCustomTemplate(
        'test_id',
        group: 'test',
      );
      const String toastXml = r'''
        <toast>
          <visual>
            <binding template="ToastGeneric">
              <text>测试通知</text>
              <text>如果你看到了这条消息，说明通知通道正常。</text>
            </binding>
          </visual>
        </toast>
      ''';
      _winNotifier?.showNotificationCustomTemplate(message, toastXml);
    }
  }

  /// 获取当前权限状态字符串
  static Future<Map<String, String>> getPermissionStatus() async {
    final status = <String, String>{};
    try {
      if (PlatformInfo.isAndroid) {
        try {
          status['Notification'] = (await Permission.notification.status)
              .toString();
        } catch (e) {
          status['Notification'] = 'Error: $e';
        }
        try {
          status['Exact Alarm'] = (await Permission.scheduleExactAlarm.status)
              .toString();
        } catch (e) {
          status['Exact Alarm'] = 'Error: $e';
        }
        try {
          status['Battery Optimization'] =
              (await Permission.ignoreBatteryOptimizations.status).toString();
        } catch (e) {
          status['Battery Optimization'] = 'Error: $e';
        }
      } else if (PlatformInfo.isWindows) {
        status['Platform'] = 'Windows (Not required)';
      } else if (PlatformInfo.isWeb) {
        status['Platform'] = 'Web（页面运行期间提醒有效）';
      } else if (PlatformInfo.isMacOS) {
        status['Platform'] = 'macOS';
        try {
          final macOsPlugin = _localPlugin
              .resolvePlatformSpecificImplementation<
                MacOSFlutterLocalNotificationsPlugin
              >();
          final permissions = await macOsPlugin?.checkPermissions();
          status['Notification'] = permissions?.isEnabled == true
              ? 'PermissionStatus.granted'
              : 'PermissionStatus.denied';
        } catch (e) {
          status['Notification'] = 'Error: $e';
        }
        try {
          final hasCal = await CalendarService.hasPermissions();
          status['Calendar'] = hasCal
              ? 'PermissionStatus.granted'
              : 'PermissionStatus.denied';
        } catch (e) {
          status['Calendar'] = 'Error: $e';
        }
      } else {
        status['Platform'] = PlatformInfo.operatingSystem;
      }
    } catch (e) {
      dev.log('[ReminderService] getPermissionStatus error: $e');
    }
    return status;
  }

  /// 为单个任务调度提醒
  /// 如果任务已完成或没有设置提醒时间，则取消现有调度
  static Future<void> scheduleReminder(TaskItem task) async {
    if (!_initialized) await initialize();

    // 如果任务已完成或提醒时间为空，清理现有的调度
    if (task.reminderAt == null || task.completed) {
      await cancelReminder(task.id);
      return;
    }

    final reminderDateTime = DateTime.fromMillisecondsSinceEpoch(
      task.reminderAt!,
    );
    // 如果提醒时间是过去，取消已有定时器防止过期提醒还在队列中排队
    if (reminderDateTime.isBefore(DateTime.now())) {
      dev.log('[ReminderService] 提醒时间已过期: ${task.title}');
      await cancelReminder(task.id);
      return;
    }

    if (PlatformInfo.isAndroid || PlatformInfo.isMacOS) {
      await _scheduleLocalPlugin(task, reminderDateTime);
    } else if (PlatformInfo.isWindows) {
      await _scheduleWindows(task, reminderDateTime);
    } else if (PlatformInfo.isWeb) {
      _scheduleWeb(task, reminderDateTime);
    }
  }

  /// 统一调度提醒（优先日历，其次通知）
  static Future<String?> scheduleUnifiedReminders(TaskItem task) async {
    if (!_initialized) await initialize();

    final latestTask = await _loadActiveTaskForScheduling(task.id);
    if (latestTask == null) {
      await cancelReminder(task.id);
      if (task.calendarEventId != null) {
        try {
          await CalendarService.removeTask(task.calendarEventId!);
        } catch (e) {
          dev.log('[ReminderService] 清理日历事件失败: ${task.title}, $e');
        }
        await AppDatabase.updateTaskCalendarEventId(task.id, null);
      }
      return null;
    }

    final taskToSchedule = latestTask;
    if (taskToSchedule.reminderAt == null || taskToSchedule.completed) {
      await cancelReminder(taskToSchedule.id);
      if (taskToSchedule.calendarEventId != null) {
        try {
          await CalendarService.removeTask(taskToSchedule.calendarEventId!);
        } catch (e) {
          dev.log('[ReminderService] 清理日历事件失败: ${taskToSchedule.title}, $e');
        }
        await AppDatabase.updateTaskCalendarEventId(taskToSchedule.id, null);
      }
      return null;
    }

    // 检查日历权限和启用状态（仅在支持的平台上查询）
    bool hasCalendarPermission = false;
    bool calendarEnabled = false;
    if (CalendarService.isSupported) {
      try {
        hasCalendarPermission = await CalendarService.hasPermissions();
        calendarEnabled = await CalendarService.isEnabled();
      } catch (e) {
        dev.log('[ReminderService] 日历权限检查失败: $e');
      }
    }

    // 检查通知权限
    final bool hasNotificationPermission = await _hasNotificationPermission();

    dev.log(
      '[ReminderService] 权限检查 - 日历: $hasCalendarPermission, 启用: $calendarEnabled, 通知: $hasNotificationPermission',
    );

    if (hasCalendarPermission && calendarEnabled) {
      dev.log('[ReminderService] 优先使用日历同步: ${taskToSchedule.title}');
      // try-catch 保护：日历操作在桌面平台或权限异常时可能失败
      try {
        final eventId = await CalendarService.syncTask(taskToSchedule);
        if (eventId != null && eventId != taskToSchedule.calendarEventId) {
          await AppDatabase.updateTaskCalendarEventId(
            taskToSchedule.id,
            eventId,
          );
        }
        await cancelReminder(taskToSchedule.id);
        return eventId;
      } catch (e) {
        dev.log('[ReminderService] 日历同步失败，回退到通知: ${taskToSchedule.title}, $e');
        // 日历失败后回退到系统通知
        if (hasNotificationPermission) {
          await scheduleReminder(taskToSchedule);
        }
        return taskToSchedule.calendarEventId;
      }
    } else if (hasNotificationPermission) {
      dev.log('[ReminderService] 使用系统通知: ${taskToSchedule.title}');
      await scheduleReminder(taskToSchedule);
      if (taskToSchedule.calendarEventId != null) {
        try {
          await CalendarService.removeTask(taskToSchedule.calendarEventId!);
        } catch (e) {
          dev.log('[ReminderService] 清理日历事件失败（预期桌面平台）: $e');
        }
        await AppDatabase.updateTaskCalendarEventId(taskToSchedule.id, null);
      }
      return null;
    } else {
      dev.log('[ReminderService] 无任何提醒权限: ${taskToSchedule.title}');
      return taskToSchedule.calendarEventId;
    }
  }

  static Future<TaskItem?> _loadActiveTaskForScheduling(String taskId) async {
    final dbTask = await AppDatabase.getTaskById(taskId);
    if (dbTask == null) return null;
    return _taskFromMap(dbTask);
  }

  static Future<List<TaskItem>> _loadAllTaskItemsForScheduling() async {
    final allDbTasks = await AppDatabase.getAllTasks();
    return allDbTasks.map(_taskFromMap).toList();
  }

  static TaskItem _taskFromMap(Map<String, dynamic> m) {
    return TaskItem(
      id: m['id'] as String,
      listId: m['listId'] as String,
      title: m['title'] as String,
      notes: m['notes'] as String?,
      completed: m['completed'] == true,
      completedAt: m['completedAt'] as int?,
      dueDate: m['dueDate'] as String?,
      dueTime: m['dueTime'] as String?,
      sortOrder: m['sortOrder'] as int,
      isMyDay: m['isMyDay'] == true,
      myDayAddedAt: m['myDayAddedAt'] as int?,
      recurrenceConfig: m['recurrenceConfig'] as Map<String, dynamic>?,
      expectedMinutes: m['expectedMinutes'] as int?,
      isImportant: m['isImportant'] == true,
      reminderAt: m['reminderAt'] as int?,
      calendarEventId: m['calendarEventId'] as String?,
      createdAt: m['createdAt'] as int,
      updatedAt: m['updatedAt'] as int,
      archived: m['archived'] == true,
      archivedAt: m['archivedAt'] as int?,
    );
  }

  /// 检查是否至少有一个提醒权限可用（日历或通知）
  static Future<bool> hasAnyReminderPermission() async {
    if (!_initialized) await initialize();

    // try-catch 保护：桌面平台调用日历/通知插件可能抛 MissingPluginException
    try {
      final bool hasCalendarPermission = CalendarService.isSupported
          ? await CalendarService.hasPermissions()
          : false;
      final bool calendarEnabled = CalendarService.isSupported
          ? await CalendarService.isEnabled()
          : false;
      final bool hasNotificationPermission = await _hasNotificationPermission();
      return (hasCalendarPermission && calendarEnabled) ||
          hasNotificationPermission;
    } catch (e) {
      dev.log('[ReminderService] 权限检查异常（预期桌面平台）: $e');
      // 桌面平台回退：仅检查通知权限
      try {
        return await _hasNotificationPermission();
      } catch (_) {
        return false;
      }
    }
  }

  /// 取消指定任务的提醒调度
  static Future<void> cancelReminder(String taskId) async {
    // Android/macOS 端：根据任务 ID 的 Hash 取消系统调度
    if (PlatformInfo.isAndroid || PlatformInfo.isMacOS) {
      final int notificationId = _notificationIdForTask(taskId);
      await _localPlugin.cancel(notificationId);
    }

    final macOsTimer = _macOsAlarmTimers.remove(taskId);
    macOsTimer?.cancel();

    final webTimer = _webTimers.remove(taskId);
    webTimer?.cancel();

    // Windows 端：取消内存中的定时器
    if (PlatformInfo.isWindows) {
      final existingTimer = _windowsTimers[taskId];
      if (existingTimer != null) {
        // Timer 支持 cancel()，可真正阻止回调执行
        if (existingTimer is Timer) {
          existingTimer.cancel();
        } else if (existingTimer is StreamSubscription) {
          existingTimer.cancel();
        } else if (existingTimer is Future) {
          // Future 无法直接取消，仅作兼容保留
        }
        _windowsTimers.remove(taskId);
      }
    }
  }

  static Future<void> _scheduleLocalPlugin(
    TaskItem task,
    DateTime scheduledTime,
  ) async {
    final int notificationId = _notificationIdForTask(task.id);
    final _AlarmSettings settings = await _loadAlarmSettings();

    // 先取消旧调度再创建新的，防止部分 OEM 设备出现重复通知
    await _localPlugin.cancel(notificationId);

    try {
      await _zonedScheduleLocalNotification(
        notificationId: notificationId,
        task: task,
        scheduledTime: scheduledTime,
        scheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
        soundEnabled: settings.soundEnabled,
      );
    } on PlatformException catch (e) {
      if (!PlatformInfo.isAndroid) rethrow;
      dev.log('[ReminderService] 精确提醒调度失败，降级为非精确调度: ${e.message}');
      await _zonedScheduleLocalNotification(
        notificationId: notificationId,
        task: task,
        scheduledTime: scheduledTime,
        scheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        soundEnabled: settings.soundEnabled,
      );
    }
    if (PlatformInfo.isMacOS) {
      _scheduleMacOsAlarmTimer(task, scheduledTime);
    }
    dev.log(
      '[ReminderService] 本地提醒已调度 (Android/macOS): ${task.title} at $scheduledTime',
    );
  }

  static int _notificationIdForTask(String taskId) {
    var hash = _fnvOffsetBasis;
    for (final codeUnit in taskId.codeUnits) {
      hash ^= codeUnit;
      hash = (hash * _fnvPrime) & 0x7fffffff;
    }
    return hash == 0 ? 1 : hash;
  }

  /// 读取用户的提醒声音与铃声持续时间设置
  static Future<_AlarmSettings> _loadAlarmSettings() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return _AlarmSettings(
      soundEnabled: prefs.getBool('soundEnabled') ?? true,
      notificationDuration: prefs.getString('notificationDuration') ?? 'long',
    );
  }

  static Future<void> _zonedScheduleLocalNotification({
    required int notificationId,
    required TaskItem task,
    required DateTime scheduledTime,
    required AndroidScheduleMode scheduleMode,
    required bool soundEnabled,
  }) async {
    const AndroidNotificationDetails androidDetails =
        AndroidNotificationDetails(
          'task_reminders',
          '任务提醒',
          channelDescription: '用于发送定时任务提醒',
          importance: Importance.max,
          priority: Priority.max,
          showWhen: true,
          fullScreenIntent: true,
          category: AndroidNotificationCategory.alarm,
          audioAttributesUsage: AudioAttributesUsage.alarm,
        );
    final DarwinNotificationDetails darwinDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: soundEnabled,
      presentBanner: true,
      presentList: true,
      interruptionLevel: InterruptionLevel.timeSensitive,
      categoryIdentifier: TimerNotificationService.taskReminderCategoryId,
    );
    await _localPlugin.zonedSchedule(
      notificationId,
      '任务提醒',
      task.title,
      tz.TZDateTime.from(scheduledTime, AppTime.notificationLocation()),
      NotificationDetails(android: androidDetails, macOS: darwinDetails),
      androidScheduleMode: scheduleMode,
      uiLocalNotificationDateInterpretation:
          UILocalNotificationDateInterpretation.absoluteTime,
      payload: 'task:${task.id}',
    );
  }

  /// 为 macOS 调度应用内响铃定时器
  ///
  /// macOS 的系统通知不支持类似 Android 的全屏闹钟体验，
  /// 因此在系统通知触发的同时，用应用内 Timer 补充播放闹钟铃声。
  /// 注意：仅在 APP 运行期间有效，APP 退出后定时器消失。
  static void _scheduleMacOsAlarmTimer(TaskItem task, DateTime scheduledTime) {
    // 取消旧的定时器（如果存在），防止修改提醒时间后重复触发
    _macOsAlarmTimers.remove(task.id)?.cancel();

    final duration = scheduledTime.difference(DateTime.now());
    if (duration.isNegative) return;

    _macOsAlarmTimers[task.id] = Timer(duration, () async {
      _macOsAlarmTimers.remove(task.id);
      // 到点时动态读取设置，确保用户修改声音/持续时间后立即生效
      try {
        final _AlarmSettings settings = await _loadAlarmSettings();
        await TimerNotificationService.triggerTaskReminderAlarm(
          title: '任务提醒',
          body: task.title,
          soundEnabled: settings.soundEnabled,
          duration: settings.notificationDuration,
          notificationId: _notificationIdForTask(task.id),
        );
      } catch (e) {
        dev.log('[ReminderService] 任务提醒响铃失败: ${task.title}, $e');
      }
    });
  }

  static Future<void> _scheduleWindows(
    TaskItem task,
    DateTime scheduledTime,
  ) async {
    final duration = scheduledTime.difference(DateTime.now());
    if (duration.isNegative) return;

    // 先取消旧的定时器，Timer.cancel() 可真正阻止旧回调执行
    await cancelReminder(task.id);

    // 使用 Timer 而非 Future.delayed：Timer 支持 cancel()，
    // 确保修改提醒时间后旧定时器的回调不会误触发
    final timer = Timer(duration, () async {
      if (_winNotifier != null) {
        final _AlarmSettings settings = await _loadAlarmSettings();
        final String audioElement = settings.soundEnabled
            ? ''
            : '<audio silent="true" />';
        final String safeTitle = TimerNotificationService.escapeXml(task.title);
        final String safeTaskId = TimerNotificationService.escapeXml(task.id);
        final message = NotificationMessage.fromCustomTemplate(
          task.id,
          group: 'reminders',
        );

        final String toastXml =
            '''
          <toast scenario="alarm">
            <visual>
              <binding template="ToastGeneric">
                <text>任务提醒</text>
                <text>$safeTitle</text>
              </binding>
            </visual>
            <actions>
              <action content="开始专注" arguments="action:start_focus_task:$safeTaskId" />
              <action content="稍后提醒我" arguments="action:snooze_reminder:$safeTaskId" />
            </actions>
            $audioElement
          </toast>
        ''';

        _winNotifier!.showNotificationCustomTemplate(message, toastXml);
      }
      _windowsTimers.remove(task.id);
      await _handleTriggeredReminder(task.id);
    });

    _windowsTimers[task.id] = timer;
    dev.log('[ReminderService] Windows 提醒已加入内存调度: ${task.title}');
  }

  static void _scheduleWeb(TaskItem task, DateTime scheduledTime) {
    _webTimers.remove(task.id)?.cancel();
    final duration = scheduledTime.difference(DateTime.now());
    if (duration.isNegative) return;

    _webTimers[task.id] = Timer(duration, () async {
      _webTimers.remove(task.id);
      await TimerNotificationService.triggerAlarm(
        title: '任务提醒',
        body: task.title,
        soundEnabled: true,
        phase: 'focus',
        duration: 'short',
      );
      await _handleTriggeredReminder(task.id);
    });
    dev.log('[ReminderService] Web 提醒已加入页面内调度: ${task.title}');
  }

  static Future<void> _clearTriggeredReminder(String taskId) async {
    await AppDatabase.updateTask(taskId, {'reminderAt': null});
    SyncService.triggerBackgroundSync();
  }

  static Future<void> _handleTriggeredReminder(String taskId) async {
    try {
      await _clearTriggeredReminder(taskId);
    } catch (error, stackTrace) {
      dev.log(
        '[ReminderService] 清理已触发提醒失败',
        error: error,
        stackTrace: stackTrace,
      );
      scaffoldMessengerKey.currentState?.showSnackBar(
        const SnackBar(content: Text('提醒已触发，但状态更新失败，请稍后重试')),
      );
    }
  }

  @visibleForTesting
  static Future<void> clearTriggeredReminderForTesting(String taskId) =>
      _clearTriggeredReminder(taskId);

  /// 请求忽略电池优化 (Android 专用)
  static Future<void> requestIgnoreBatteryOptimizations() async {
    if (PlatformInfo.isAndroid) {
      if (await Permission.ignoreBatteryOptimizations.isDenied) {
        await Permission.ignoreBatteryOptimizations.request();
      } else {
        // 如果已经请求过但仍然被优化，可以引导去设置
        openAppSettings();
      }
    }
  }

  /// 请求精确闹钟权限 (Android 专用)
  static Future<void> requestExactAlarmPermission() async {
    if (PlatformInfo.isAndroid) {
      final status = await Permission.scheduleExactAlarm.status;
      if (status.isGranted) {
        dev.log('[ReminderService] 精确闹钟权限已授予');
      } else {
        // 在某些 Android 13+ 设备上，request() 可能无反应，
        // 此时引导用户去系统设置页面的“闹钟与提醒”手动开启
        await Permission.scheduleExactAlarm.request();
        // 如果请求后仍未授予，尝试打开应用设置或特定权限页面
        if (!(await Permission.scheduleExactAlarm.isGranted)) {
          await openAppSettings();
        }
      }
    }
  }

  /// 刷新所有未来的提醒（通常在启动或同步后调用）
  /// 仅调度未来的提醒，过期的跳过（不自动删除——保留用户数据）
  static Future<void> refreshAll(List<TaskItem> tasks) async {
    // 如果已有 refreshAll 正在执行，标记待重跑，等当前执行完后自动重跑一次
    if (_refreshInProgress) {
      _refreshPending = true;
      return;
    }
    _refreshInProgress = true;
    try {
      await _doRefreshAll(tasks);
      // 如果在执行期间收到了新的 refreshAll 请求，再跑一次（合并多次请求）
      while (_refreshPending) {
        _refreshPending = false;
        await _doRefreshAll(await _loadAllTaskItemsForScheduling());
      }
    } finally {
      _refreshInProgress = false;
    }
  }

  static Future<void> _doRefreshAll(List<TaskItem> tasks) async {
    if (!_initialized) await initialize();

    final now = DateTime.now();
    final nowMs = now.millisecondsSinceEpoch;
    final missedThreshold = nowMs - 30 * 60 * 1000; // 过去 30 分钟（仅 Windows 用）

    for (final task in tasks) {
      try {
        if (task.reminderAt == null || task.completed) {
          if (task.calendarEventId != null) {
            await scheduleUnifiedReminders(task);
          }
          continue;
        }

        final reminderTime = DateTime.fromMillisecondsSinceEpoch(
          task.reminderAt!,
        );
        if (reminderTime.isAfter(now)) {
          // 未来提醒：正常调度，并将 eventId 持久化到本机数据库
          final eventId = await scheduleUnifiedReminders(task);
          if (eventId != null && eventId != task.calendarEventId) {
            await AppDatabase.updateTaskCalendarEventId(task.id, eventId);
          }
        } else if (PlatformInfo.isWindows &&
            task.reminderAt! >= missedThreshold &&
            _winNotifier != null) {
          // Windows 端：检测刚错过的提醒（APP 关闭期间的提醒），
          // 按 taskId + reminderAt 去重，防止 30 分钟内每次 refreshAll 重复弹窗。
          final missedKey = '${task.id}:${task.reminderAt}';
          if (_shownMissedWindowsReminders.add(missedKey)) {
            final safeTitle = TimerNotificationService.escapeXml(task.title);
            final message = NotificationMessage.fromCustomTemplate(
              'missed_${task.id}',
              group: 'reminders',
            );
            final String toastXml =
                '''
          <toast>
            <visual>
              <binding template="ToastGeneric">
                <text>错过了提醒</text>
                <text>$safeTitle</text>
              </binding>
            </visual>
          </toast>
        ''';
            _winNotifier!.showNotificationCustomTemplate(message, toastXml);
          }
        }
      } catch (e, stackTrace) {
        dev.log(
          '[ReminderService] 刷新任务提醒失败: ${task.title}',
          error: e,
          stackTrace: stackTrace,
        );
      }
      // 过期提醒不自动删除 reminder_at，保留用户数据
    }
  }

  /// 触发一个立即生效的系统闹钟提醒（全屏、高优先级）
  static Future<void> triggerTestAlarm() async {
    if (!_initialized) await initialize();
    _AlarmSettings settings;

    if (PlatformInfo.isWeb) {
      await TimerNotificationService.triggerAlarm(
        title: '测试提醒',
        body: '浏览器页面运行期间会播放铃声。',
        soundEnabled: true,
        phase: 'focus',
        duration: 'short',
      );
      return;
    }

    if (PlatformInfo.isMacOS) {
      settings = await _loadAlarmSettings();
      // 测试时始终发声以便验证铃声，但持续时间遵循用户设置且可关闭
      await TimerNotificationService.triggerAlarm(
        title: '测试系统闹钟',
        body: '这是一条模拟任务到期的响铃提醒测试。',
        soundEnabled: true,
        phase: 'focus',
        duration: settings.notificationDuration,
      );
      return;
    }

    if (PlatformInfo.isAndroid) {
      await _localPlugin.show(
        888,
        '测试系统闹钟',
        '这是一条模拟任务到期的全屏提醒测试。',
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'task_reminders',
            '任务提醒',
            importance: Importance.max,
            priority: Priority.max,
            fullScreenIntent: true,
            category: AndroidNotificationCategory.alarm,
            audioAttributesUsage: AudioAttributesUsage.alarm,
          ),
          macOS: DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
            presentBanner: true,
            presentList: true,
            interruptionLevel: InterruptionLevel.timeSensitive,
          ),
        ),
      );
    }
  }
}

/// 用户的提醒声音设置
class _AlarmSettings {
  const _AlarmSettings({
    required this.soundEnabled,
    required this.notificationDuration,
  });

  final bool soundEnabled;
  final String notificationDuration;
}
