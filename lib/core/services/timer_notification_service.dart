import 'dart:async';
import 'dart:developer' as dev;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:windows_notification/windows_notification.dart';
import 'package:windows_notification/notification_message.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:focus_my_time/core/platform/platform_info.dart';
import 'package:focus_my_time/core/services/web_notification_stub.dart'
    if (dart.library.js_interop) 'package:focus_my_time/core/services/web_notification_web.dart';

/// 计时器铃声与系统通知服务
/// 职责：
///   1. 播放 assets/audio/alarm.wav 铃声（audioplayers, 支持循环模式）
///   2. 发送 Windows 操作中心 Toast 通知（windows_notification）
///   3. 发送 Android / macOS 本地通知（flutter_local_notifications）
class TimerNotificationService {
  /// 专注完成通知的 macOS category（关闭铃声 / 开始休息 / 继续专注）
  static const String focusCompleteCategoryId = 'timer_focus_complete';

  /// 休息完成通知的 macOS category（关闭铃声 / 开始专注 / 跳过休息）
  static const String breakCompleteCategoryId = 'timer_break_complete';

  /// 任务提醒通知的 macOS category（关闭铃声 / 开始专注 / 稍后提醒）
  static const String taskReminderCategoryId = 'task_reminder';

  /// 「长」铃声的自动停止时长
  static const Duration longAlarmAutoStopDuration = Duration(seconds: 10);

  /// macOS 原生层通知被手动划掉时的回调通道
  static const MethodChannel _notificationDismissChannel = MethodChannel(
    'com.focusmytime.notification_dismiss',
  );

  static final AudioPlayer _audioPlayer = AudioPlayer();
  static StreamSubscription<void>? _playerCompleteSubscription;

  // Windows 通知客户端（仅 Windows 平台初始化）
  static WindowsNotification? _winNotifier;

  // 本地通知插件 (Android & macOS)，与 ReminderService 共享同一个实例
  static final FlutterLocalNotificationsPlugin _localNotifier =
      FlutterLocalNotificationsPlugin();

  /// 共享的 Windows 通知客户端实例（避免多个插件实例竞争回调）
  static WindowsNotification? get windowsNotifier => _winNotifier;

  /// 转义 XML 特殊字符，防止任务标题含 `<`、`>`、`&` 等字符导致 Windows Toast 丢弃
  static String escapeXml(String input) {
    return input
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  /// 共享的本地通知插件实例
  static FlutterLocalNotificationsPlugin get localNotifier => _localNotifier;

  static bool _initialized = false;
  static Future<void>? _initializing;

  static final ValueNotifier<WebReminder?> webReminder = ValueNotifier(null);

  /// 应用内响铃浮条状态（非 Web 平台响铃期间显示「关闭铃声」按钮）
  static final ValueNotifier<ActiveAlarmBanner?> activeAlarm = ValueNotifier(
    null,
  );

  static Timer? _autoStopTimer;
  static bool _isPlayingAlarm = false;
  static bool _isLoopingAlarm = false;

  // 当前正在响铃所对应的本地通知 id（0 为计时完成通知，其余为任务提醒通知）
  static int? _currentRingingNotificationId;

  // 外部监听通知动作的回调
  static Function(String)? _onAction;

  /// 应在 main() 中调用，初始化通知能力（幂等，可安全并发调用）
  static Future<void> initialize() async {
    if (_initialized) return;
    final Future<void>? inFlight = _initializing;
    if (inFlight != null) {
      await inFlight;
      return;
    }
    final Completer<void> completer = Completer<void>();
    _initializing = completer.future;
    try {
      await _doInitialize();
      _initialized = true;
    } finally {
      _initializing = null;
      if (!completer.isCompleted) completer.complete();
    }
  }

  static Future<void> _doInitialize() async {
    dev.log('[TimerNotificationService] 正在初始化通知服务...');

    // 1. 监听铃声播放结束（只注册一次）
    _registerPlayerCompleteListener();

    // 2. 仅在 Windows 下创建通知客户端
    if (PlatformInfo.isWindows) {
      _initWindowsNotifier();
    }

    // 3. 在 Android 和 macOS 下初始化本地通知插件
    if (PlatformInfo.isAndroid || PlatformInfo.isMacOS) {
      await _initLocalNotifier();
    }
  }

  static void _registerPlayerCompleteListener() {
    if (_playerCompleteSubscription != null) return;
    _playerCompleteSubscription = _audioPlayer.onPlayerComplete.listen((
      _,
    ) {
      // 单遍播放自然结束：收起响铃状态；循环模式下不会触发此回调
      if (_isPlayingAlarm && !_isLoopingAlarm) {
        _autoStopTimer?.cancel();
        _autoStopTimer = null;
        _isPlayingAlarm = false;
        activeAlarm.value = null;
      }
    });
  }

  static void _initWindowsNotifier() {
    try {
      _winNotifier = WindowsNotification(
        applicationId:
            r'{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe',
      );

      _winNotifier!.initNotificationCallBack((details) {
        final String? arguments = details.argrument;
        dev.log('[TimerNotificationService] 通知被激活, 动作: $arguments');
        if (arguments != null && _onAction != null) {
          _onAction!(arguments);
        }
      });
    } catch (e) {
      dev.log('[TimerNotificationService] Windows 通知初始化失败: $e');
    }
  }

  static Future<void> _initLocalNotifier() async {
    const AndroidInitializationSettings initializationSettingsAndroid =
        AndroidInitializationSettings('@mipmap/ic_launcher');

    // 每个按钮都带 customDismissAction：用户直接划掉通知时视为「关闭铃声」
    const Set<DarwinNotificationCategoryOption> dismissableOptions =
        <DarwinNotificationCategoryOption>{
          DarwinNotificationCategoryOption.customDismissAction,
        };
    const Set<DarwinNotificationActionOption> foregroundOptions =
        <DarwinNotificationActionOption>{
          DarwinNotificationActionOption.foreground,
        };

    final DarwinInitializationSettings initializationSettingsDarwin =
        DarwinInitializationSettings(
          requestSoundPermission: true,
          requestBadgePermission: true,
          requestAlertPermission: true,
          notificationCategories: <DarwinNotificationCategory>[
            DarwinNotificationCategory(
              focusCompleteCategoryId,
              actions: <DarwinNotificationAction>[
                DarwinNotificationAction.plain('stop_alarm', '关闭铃声'),
                DarwinNotificationAction.plain(
                  'start_break',
                  '开始休息',
                  options: foregroundOptions,
                ),
                DarwinNotificationAction.plain(
                  'start_focus',
                  '继续专注',
                  options: foregroundOptions,
                ),
              ],
              options: dismissableOptions,
            ),
            DarwinNotificationCategory(
              breakCompleteCategoryId,
              actions: <DarwinNotificationAction>[
                DarwinNotificationAction.plain('stop_alarm', '关闭铃声'),
                DarwinNotificationAction.plain(
                  'start_focus',
                  '开始专注',
                  options: foregroundOptions,
                ),
                DarwinNotificationAction.plain(
                  'skip_break',
                  '跳过休息',
                  options: foregroundOptions,
                ),
              ],
              options: dismissableOptions,
            ),
            DarwinNotificationCategory(
              taskReminderCategoryId,
              actions: <DarwinNotificationAction>[
                DarwinNotificationAction.plain('stop_alarm', '关闭铃声'),
                DarwinNotificationAction.plain(
                  'start_focus_task',
                  '开始专注',
                  options: foregroundOptions,
                ),
                DarwinNotificationAction.plain('snooze_reminder', '稍后提醒'),
              ],
              options: dismissableOptions,
            ),
          ],
        );

    final InitializationSettings initializationSettings = InitializationSettings(
      android: initializationSettingsAndroid,
      macOS: initializationSettingsDarwin,
    );

    await _localNotifier.initialize(
      initializationSettings,
      onDidReceiveNotificationResponse: _handleNotificationResponse,
    );

    if (PlatformInfo.isAndroid) {
      // 创建通知渠道（Android 8.0+）：计时完成 + 任务提醒
      const AndroidNotificationChannel timerChannel =
          AndroidNotificationChannel(
            'focus_timer_channel',
            '专注计时器',
            description: '用于发送计时结束的提醒',
            importance: Importance.max,
            playSound: true,
            enableVibration: true,
          );
      const AndroidNotificationChannel reminderChannel =
          AndroidNotificationChannel(
            'task_reminders',
            '任务提醒',
            description: '用于发送定时任务提醒',
            importance: Importance.max,
            playSound: true,
            enableVibration: true,
          );

      final AndroidFlutterLocalNotificationsPlugin? androidPlugin = _localNotifier
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await androidPlugin?.createNotificationChannel(timerChannel);
      await androidPlugin?.createNotificationChannel(reminderChannel);
    }

    if (PlatformInfo.isMacOS) {
      // 接收原生层「通知被划掉」的回调
      _notificationDismissChannel.setMethodCallHandler(
        _handleDismissMethodCall,
      );
      try {
        // 插件注册后可能重新占用通知中心代理，这里再确认代理已安装
        await _notificationDismissChannel.invokeMethod<void>(
          'installDismissProxy',
        );
      } catch (e) {
        dev.log('[TimerNotificationService] 安装通知划掉代理失败: $e');
      }
    }
  }

  static Future<Object?> _handleDismissMethodCall(MethodCall call) async {
    if (call.method == 'onNotificationDismissed') {
      final Object? arguments = call.arguments;
      if (arguments is Map) {
        final Object? notificationId = arguments['notificationId'];
        final int? dismissedId = notificationId is int
            ? notificationId
            : (notificationId is num ? notificationId.toInt() : null);
        if (dismissedId != null && dismissedId == _currentRingingNotificationId) {
          _currentRingingNotificationId = null;
        }
      }
      dev.log('[TimerNotificationService] 通知被用户划掉，停止铃声');
      await stopAlarm(clearNotifications: false);
    }
    return null;
  }

  static void _handleNotificationResponse(NotificationResponse response) {
    final String? resolved = resolveNotificationAction(
      actionId: response.actionId,
      payload: response.payload,
    );
    dev.log('[TimerNotificationService] 本地通知动作: $resolved');

    // 先立即停止响铃，再分发动作，避免任何分支漏停；
    // 仅清除本次交互对应的通知，不误伤其他未读任务提醒通知。
    if (resolved == 'action:stop_alarm') {
      unawaited(stopAlarm(onlyNotificationId: response.id));
    } else {
      unawaited(stopAlarm(clearNotifications: false));
    }

    if (resolved != null && _onAction != null) {
      _onAction!(resolved);
    }
  }

  /// 统一把通知点击 / 按钮回调解析为 `action:...` 动作字符串。
  ///
  /// - 点击「关闭铃声」、直接点击通知主体、划掉通知 → `action:stop_alarm`
  /// - 任务提醒的开始专注 / 稍后提醒 → `action:<按钮>:<taskId>`
  /// - 无法识别时返回 null
  static String? resolveNotificationAction({
    String? actionId,
    String? payload,
  }) {
    final String? trimmedActionId = actionId?.trim();
    final String? trimmedPayload = payload?.trim();

    if (trimmedActionId != null && trimmedActionId.isNotEmpty) {
      if (trimmedActionId == 'stop_alarm') {
        return 'action:stop_alarm';
      }
      if (trimmedActionId == 'start_focus_task' ||
          trimmedActionId == 'snooze_reminder') {
        if (trimmedPayload != null && trimmedPayload.startsWith('task:')) {
          final String taskId = trimmedPayload.substring(5);
          if (taskId.isNotEmpty) {
            return 'action:$trimmedActionId:$taskId';
          }
        }
        return null;
      }
      return trimmedActionId.startsWith('action:')
          ? trimmedActionId
          : 'action:$trimmedActionId';
    }

    // 用户直接点击通知主体：payload 为空、占位值或任务提醒时都视为关闭铃声
    if (trimmedPayload == null ||
        trimmedPayload.isEmpty ||
        trimmedPayload == 'action:none' ||
        trimmedPayload.startsWith('task:')) {
      return 'action:stop_alarm';
    }
    return trimmedPayload.startsWith('action:')
        ? trimmedPayload
        : 'action:$trimmedPayload';
  }

  /// 根据平台与「铃声持续时间」设置计算响铃策略。
  ///
  /// - 关闭声音 / Windows（由系统 Toast 自行发声）→ 不播放
  /// - Web / 短 → 单遍播放
  /// - 持久 → 循环播放，直到用户手动关闭
  /// - 长（含未知值）→ 循环播放，[longAlarmAutoStopDuration] 后自动停止
  static AlarmPlaybackPlan resolvePlaybackPlan({
    required bool soundEnabled,
    required String duration,
    required bool isWindows,
    required bool isWeb,
  }) {
    if (!soundEnabled || isWindows) {
      return const AlarmPlaybackPlan(shouldPlay: false, loop: false);
    }
    if (isWeb) {
      return const AlarmPlaybackPlan(shouldPlay: true, loop: false);
    }
    if (duration == 'short') {
      return const AlarmPlaybackPlan(shouldPlay: true, loop: false);
    }
    if (duration == 'persistent') {
      return const AlarmPlaybackPlan(shouldPlay: true, loop: true);
    }
    return const AlarmPlaybackPlan(
      shouldPlay: true,
      loop: true,
      autoStopAfter: longAlarmAutoStopDuration,
    );
  }

  /// 注册通知动作监听器
  static void setActionListener(Function(String) listener) {
    _onAction = listener;
  }

  /// 触发计时完成
  static Future<void> triggerAlarm({
    required String title,
    required String body,
    bool soundEnabled = true,
    String phase = 'focus',
    String duration = 'long',
  }) async {
    if (!_initialized) await initialize();

    // 1. 响铃处理：按平台与持续时间设置决定是否播放、是否循环、何时自动停
    final AlarmPlaybackPlan plan = resolvePlaybackPlan(
      soundEnabled: soundEnabled,
      duration: duration,
      isWindows: PlatformInfo.isWindows,
      isWeb: PlatformInfo.isWeb,
    );
    if (plan.shouldPlay) {
      await _playAlarmSound(
        loop: plan.loop,
        autoStopAfter: plan.autoStopAfter,
        bannerTitle: title,
        bannerBody: body,
      );
    }

    // 2. 发送通知
    if (PlatformInfo.isWindows && _winNotifier != null) {
      await _sendActionableToast(
        title: title,
        body: body,
        phase: phase,
        duration: duration,
        soundEnabled: soundEnabled,
      );
    } else if (PlatformInfo.isAndroid || PlatformInfo.isMacOS) {
      _currentRingingNotificationId = 0;
      await _sendLocalNotification(
        title: title,
        body: body,
        phase: phase,
        soundEnabled: soundEnabled,
      );
    } else if (PlatformInfo.isWeb) {
      await showWebNotification(title, body);
      webReminder.value = WebReminder(title: title, body: body);
    }
  }

  /// 触发任务提醒响铃（供 ReminderService 的 macOS 应用内定时器调用）
  static Future<void> triggerTaskReminderAlarm({
    required String title,
    required String body,
    required bool soundEnabled,
    required String duration,
    int? notificationId,
  }) async {
    if (!_initialized) await initialize();
    if (notificationId != null) {
      _currentRingingNotificationId = notificationId;
    }
    final AlarmPlaybackPlan plan = resolvePlaybackPlan(
      soundEnabled: soundEnabled,
      duration: duration,
      isWindows: PlatformInfo.isWindows,
      isWeb: PlatformInfo.isWeb,
    );
    if (plan.shouldPlay) {
      await _playAlarmSound(
        loop: plan.loop,
        autoStopAfter: plan.autoStopAfter,
        bannerTitle: title,
        bannerBody: body,
      );
    }
  }

  static Future<bool> requestWebPermission() =>
      requestWebNotificationPermission();

  static void dismissWebReminder() {
    webReminder.value = null;
    unawaited(stopAlarm(clearNotifications: false));
  }

  static Future<void> _sendLocalNotification({
    required String title,
    required String body,
    required String phase,
    required bool soundEnabled,
  }) async {
    final List<AndroidNotificationAction> actions = [];
    if (phase == 'focus') {
      actions.add(
        const AndroidNotificationAction(
          'start_break',
          '开始休息',
          showsUserInterface: true,
        ),
      );
      actions.add(
        const AndroidNotificationAction(
          'start_focus',
          '继续专注',
          showsUserInterface: true,
        ),
      );
    } else {
      actions.add(
        const AndroidNotificationAction(
          'start_focus',
          '开始专注',
          showsUserInterface: true,
        ),
      );
      actions.add(
        const AndroidNotificationAction(
          'skip_break',
          '跳过休息',
          showsUserInterface: true,
        ),
      );
    }

    final AndroidNotificationDetails androidPlatformChannelSpecifics =
        AndroidNotificationDetails(
          'focus_timer_channel',
          '专注计时器',
          channelDescription: '用于发送计时结束的提醒',
          importance: Importance.max,
          priority: Priority.high,
          ticker: 'ticker',
          actions: actions,
          fullScreenIntent: true,
          category: AndroidNotificationCategory.alarm,
          playSound: soundEnabled,
        );

    final NotificationDetails platformChannelSpecifics = NotificationDetails(
      android: androidPlatformChannelSpecifics,
      // macOS 铃声由 audioplayers 播放 alarm.wav，这里不再叠播系统默认提示音
      macOS: DarwinNotificationDetails(
        presentAlert: true, // 弹窗提示
        presentBadge: true, // 角标
        presentSound: false,
        presentBanner: true, // macOS: 横幅样式（屏幕顶部滑入）
        presentList: true, // macOS: 通知中心列表中可见
        interruptionLevel:
            InterruptionLevel.timeSensitive, // macOS: 时间敏感，突破专注模式
        categoryIdentifier: phase == 'focus'
            ? focusCompleteCategoryId
            : breakCompleteCategoryId,
      ),
    );

    await _localNotifier.show(
      0,
      title,
      body,
      platformChannelSpecifics,
      // 点击通知主体即视为关闭铃声
      payload: 'action:stop_alarm',
    );
  }

  /// 播放内置铃声文件
  static Future<void> _playAlarmSound({
    bool loop = true,
    Duration? autoStopAfter,
    String? bannerTitle,
    String? bannerBody,
  }) async {
    _autoStopTimer?.cancel();
    _autoStopTimer = null;
    try {
      await _audioPlayer.stop();
      _isPlayingAlarm = true;
      _isLoopingAlarm = loop;

      if (!PlatformInfo.isWeb && bannerTitle != null) {
        activeAlarm.value = ActiveAlarmBanner(
          title: bannerTitle,
          body: bannerBody ?? '',
          isPersistent: loop && autoStopAfter == null,
        );
      }

      await _audioPlayer.setReleaseMode(
        loop ? ReleaseMode.loop : ReleaseMode.release,
      );
      await _audioPlayer.play(AssetSource('audio/alarm.wav'));

      if (autoStopAfter != null) {
        // 到点自动停音并收起浮条，保留通知中心的历史通知
        _autoStopTimer = Timer(autoStopAfter, () {
          unawaited(stopAlarm(clearNotifications: false));
        });
      }
    } catch (e) {
      dev.log('[TimerNotificationService] 铃声播放失败: $e');
      _autoStopTimer?.cancel();
      _autoStopTimer = null;
      _isPlayingAlarm = false;
      _isLoopingAlarm = false;
      activeAlarm.value = null;
    }
  }

  /// 公开的铃声播放接口（兼容旧签名）
  static Future<void> playAlarmSound({
    bool loop = true,
    Duration? autoStopAfter,
  }) async {
    if (!_initialized) await initialize();
    await _playAlarmSound(loop: loop, autoStopAfter: autoStopAfter);
  }

  /// 发送带操作按钮的 Windows Toast 通知
  static Future<void> _sendActionableToast({
    required String title,
    required String body,
    required String phase,
    required String duration,
    required bool soundEnabled,
  }) async {
    try {
      final String scenario = duration == 'persistent'
          ? 'alarm'
          : (duration == 'long' ? 'reminder' : 'default');

      String audioElement = '';
      if (soundEnabled) {
        const String audioSrc = 'ms-winsoundevent:Notification.Looping.Alarm';
        final String loopingAttr = duration != 'short'
            ? ' loop="true"'
            : ' loop="false"';
        audioElement = '<audio src="$audioSrc" $loopingAttr />';
      }

      String actionsXml = '';
      if (phase == 'focus') {
        actionsXml = '''
          <action content="开始休息" arguments="action:start_break" />
          <action content="继续专注" arguments="action:start_focus" />
        ''';
      } else {
        actionsXml = '''
          <action content="开始专注" arguments="action:start_focus" />
          <action content="跳过休息" arguments="action:skip_break" />
        ''';
      }

      final String safeTitle = escapeXml(title);
      final String safeBody = escapeXml(body);
      final String toastXml =
          '''
        <toast scenario="$scenario">
          <visual>
            <binding template="ToastGeneric">
              <text>$safeTitle</text>
              <text>$safeBody</text>
            </binding>
          </visual>
          <actions>
            $actionsXml
          </actions>
          $audioElement
        </toast>
      ''';

      final message = NotificationMessage.fromCustomTemplate(
        'timer_completion',
        group: 'focus_my_time',
      );

      await _winNotifier!.showNotificationCustomTemplate(message, toastXml);
    } catch (e) {
      dev.log('[TimerNotificationService] Windows Actionable Toast 发送失败: $e');
    }
  }

  /// 手动停止铃声
  ///
  /// [clearNotifications] 为 true 时同时清除当前响铃对应的系统通知；
  /// 划掉通知、自动停止等场景传 false，只停音并收起浮条。
  /// 若传入 [onlyNotificationId]，则只清除该指定通知。
  static Future<void> stopAlarm({
    bool clearNotifications = true,
    int? onlyNotificationId,
  }) async {
    dev.log(
      '[TimerNotificationService] 停止铃声${clearNotifications ? '并清除系统通知' : ''}',
    );
    _autoStopTimer?.cancel();
    _autoStopTimer = null;
    _isPlayingAlarm = false;
    _isLoopingAlarm = false;
    activeAlarm.value = null;

    try {
      await _audioPlayer.stop();
    } catch (e) {
      dev.log('[TimerNotificationService] 停止铃声失败: $e');
    }

    if (!clearNotifications) return;

    if (PlatformInfo.isWindows && _winNotifier != null) {
      try {
        _winNotifier!.removeNotificationId('timer_completion', 'focus_my_time');
      } catch (e) {
        dev.log('[TimerNotificationService] 清除 Windows 通知失败: $e');
      }
    } else if (PlatformInfo.isAndroid || PlatformInfo.isMacOS) {
      final int idToRemove =
          onlyNotificationId ?? _currentRingingNotificationId ?? 0;
      try {
        await _localNotifier.cancel(idToRemove);
      } catch (e) {
        dev.log('[TimerNotificationService] 清除通知 $idToRemove 失败: $e');
      }
      if (_currentRingingNotificationId == idToRemove) {
        _currentRingingNotificationId = null;
      }
    }
  }

  /// 释放音频资源
  static Future<void> dispose() async {
    _autoStopTimer?.cancel();
    _autoStopTimer = null;
    await _playerCompleteSubscription?.cancel();
    _playerCompleteSubscription = null;
    await _audioPlayer.dispose();
  }
}

/// 响铃策略：是否播放、是否循环、多久后自动停止
class AlarmPlaybackPlan {
  const AlarmPlaybackPlan({
    required this.shouldPlay,
    required this.loop,
    this.autoStopAfter,
  });

  final bool shouldPlay;
  final bool loop;
  final Duration? autoStopAfter;
}

/// 应用内响铃浮条内容
class ActiveAlarmBanner {
  const ActiveAlarmBanner({
    required this.title,
    required this.body,
    required this.isPersistent,
  });

  final String title;
  final String body;
  final bool isPersistent;
}

class WebReminder {
  const WebReminder({required this.title, required this.body});

  final String title;
  final String body;
}
