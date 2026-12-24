import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:focus_my_time/core/platform/platform_info.dart';
import 'package:focus_my_time/core/utils/debug_error_reporter.dart';
import 'package:focus_my_time/features/timer/providers/timer_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 点击窗口关闭按钮时的行为（设备本地偏好，不进同步的 settings 表）
enum WindowCloseBehavior {
  quit('quit'),
  hide('hide'),
  hideWhenTiming('hideWhenTiming');

  const WindowCloseBehavior(this.value);

  /// shared_preferences 中存储的字符串
  final String value;

  static WindowCloseBehavior fromValue(String? value) {
    for (final behavior in WindowCloseBehavior.values) {
      if (behavior.value == value) {
        return behavior;
      }
    }
    return WindowCloseBehavior.hideWhenTiming;
  }
}

/// 菜单栏 / 托盘要显示的剩余时间：不足 1 小时显示 m:ss，否则 h:mm:ss
String formatMenuBarRemainingTime(int remainingSeconds) {
  final safeSeconds = remainingSeconds < 0 ? 0 : remainingSeconds;
  final hours = safeSeconds ~/ 3600;
  final minutes = (safeSeconds % 3600) ~/ 60;
  final seconds = safeSeconds % 60;
  final twoDigitSeconds = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    final twoDigitMinutes = minutes.toString().padLeft(2, '0');
    return '$hours:$twoDigitMinutes:$twoDigitSeconds';
  }
  return '$minutes:$twoDigitSeconds';
}

/// completed / idle 视为不在计时
bool isTimerCounting(TimerStatus status) {
  return status == TimerStatus.running || status == TimerStatus.paused;
}

/// 点窗口关闭按钮时是否只隐藏窗口。false 表示应当退出
bool shouldHideWindowOnClose(
  TimerStatus status,
  WindowCloseBehavior closeBehavior,
) {
  switch (closeBehavior) {
    case WindowCloseBehavior.quit:
      return false;
    case WindowCloseBehavior.hide:
      return true;
    case WindowCloseBehavior.hideWhenTiming:
      return isTimerCounting(status);
  }
}

/// 推送给原生的状态快照（纯函数，便于单测）
Map<String, dynamic> buildDesktopShellState(
  TimerState timerState,
  WindowCloseBehavior closeBehavior,
) {
  final counting = isTimerCounting(timerState.timerStatus);
  final remainingSeconds = timerState.remainingSeconds;
  final taskTitle = timerState.currentTask.trim();
  return {
    'status': timerState.timerStatus.name,
    'remainingSeconds': remainingSeconds,
    'totalSeconds': timerState.totalSeconds,
    'taskTitle': taskTitle,
    'closeBehavior': closeBehavior.value,
    'trayTooltip': counting ? formatMenuBarRemainingTime(remainingSeconds) : '',
  };
}

/// 桌面壳层服务：把计时状态推给 macOS 菜单栏 / Windows 托盘，
/// 并接收原生的「暂停 / 继续 / 结束 / 关闭窗口」回调。
///
/// 通道 `com.focusmytime.desktop_shell`。Web / Android / iOS 上全部空操作。
class DesktopShellService {
  static const MethodChannel _channel = MethodChannel(
    'com.focusmytime.desktop_shell',
  );
  static const String closeBehaviorPrefKey = 'windowCloseBehavior';

  static WindowCloseBehavior _closeBehavior =
      WindowCloseBehavior.hideWhenTiming;

  /// 当前关闭行为。设置页读取它显示选中项
  static WindowCloseBehavior get closeBehavior => _closeBehavior;

  /// 读取计时器的回调，由持有 ProviderScope 的位置注入
  static TimerState Function()? _readTimerState;
  static TimerNotifier Function()? _readTimerNotifier;

  static bool get isSupported =>
      !kIsWeb && (PlatformInfo.isMacOS || PlatformInfo.isWindows);

  /// 最近一次成功推送的快照，避免每秒重复推同样的内容之外再多推
  static String _lastPushedSignature = '';

  static Future<void> initialize({
    required TimerState Function() readTimerState,
    required TimerNotifier Function() readTimerNotifier,
  }) async {
    if (!isSupported) return;
    _readTimerState = readTimerState;
    _readTimerNotifier = readTimerNotifier;
    try {
      final prefs = await SharedPreferences.getInstance();
      _closeBehavior = WindowCloseBehavior.fromValue(
        prefs.getString(closeBehaviorPrefKey),
      );
      _channel.setMethodCallHandler(_handleNativeCall);
      await pushTimerState();
    } catch (e, stackTrace) {
      // 原生壳层只是增强功能，初始化失败不能打断启动
      reportDebugError('DesktopShellService init failed: $e\n$stackTrace');
    }
  }

  static Future<void> setCloseBehavior(WindowCloseBehavior behavior) async {
    _closeBehavior = behavior;
    if (!isSupported) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(closeBehaviorPrefKey, behavior.value);
    await pushTimerState();
  }

  /// 计时状态每秒变化时调用；Web / 移动端直接返回
  static Future<void> pushTimerState() async {
    if (!isSupported) return;
    final readTimerState = _readTimerState;
    if (readTimerState == null) return;
    final stateMap = buildDesktopShellState(readTimerState(), _closeBehavior);
    final signature = stateMap.toString();
    if (signature == _lastPushedSignature) return;
    _lastPushedSignature = signature;
    try {
      await _channel.invokeMethod<void>('updateState', stateMap);
    } on MissingPluginException {
      // 原生端尚未注册通道（例如测试环境），忽略
    } catch (e) {
      reportDebugError('DesktopShellService pushTimerState failed: $e');
    }
  }

  /// 退出前保存已满 1 分钟的当前专注：和 resetFocus 走同一条保存逻辑
  static TimerState? _readCurrentTimerState() {
    final readTimerState = _readTimerState;
    if (readTimerState == null) return null;
    return readTimerState();
  }

  /// 退出前保存已满 1 分钟的当前专注：和 resetFocus 同一套保存条件，
  /// 但会等写库完成
  /// 已经为本次退出保存过专注记录。原生退出流程可能触发两次回调，
  /// 不能重复写入同一段专注
  static bool _hasSavedForExit = false;

  static Future<void> saveBeforeExit() async {
    if (_hasSavedForExit) return;
    final readTimerNotifier = _readTimerNotifier;
    if (readTimerNotifier == null) return;
    final timerState = _readCurrentTimerState();
    if (timerState == null) return;
    if (!isTimerCounting(timerState.timerStatus)) return;
    _hasSavedForExit = true;
    await readTimerNotifier().prepareForExit();
  }

  /// 自动更新安装前主动保存并退出桌面端进程（释放可执行文件与 DLL 占用）。
  static Future<void> exitAppForUpdate() async {
    if (!isSupported) return;
    await saveBeforeExit();
    try {
      await _channel.invokeMethod<void>('exitApp');
    } on MissingPluginException {
      // 测试环境或尚未注册原生通道时忽略
    } catch (e) {
      reportDebugError('DesktopShellService exitAppForUpdate failed: $e');
    }
  }

  static Future<Object?> _handleNativeCall(MethodCall call) async {
    final readTimerNotifier = _readTimerNotifier;
    if (readTimerNotifier == null) return null;
    final timerNotifier = readTimerNotifier();
    final currentStatus = _readCurrentTimerState()?.timerStatus;
    switch (call.method) {
      case 'pauseFocus':
        if (currentStatus == TimerStatus.running) {
          timerNotifier.pauseFocus();
        }
      case 'resumeFocus':
        if (currentStatus == TimerStatus.paused) {
          timerNotifier.resumeFocus();
        }
      case 'resetFocus':
        timerNotifier.resetFocus();
      case 'handleWindowClose':
        // 原生收到关闭按钮点击：返回 true 表示只隐藏，false 表示由原生退出
        final timerState = _readCurrentTimerState();
        final shouldHide = shouldHideWindowOnClose(
          timerState?.timerStatus ?? TimerStatus.idle,
          _closeBehavior,
        );
        if (!shouldHide) {
          await saveBeforeExit();
        }
        return shouldHide;
      case 'prepareForTerminate':
        // ⌘Q / Alt+F4：始终退出，退出前保存
        await saveBeforeExit();
        return true;
      case 'showWindow':
        // 主窗口由原生直接显示，这里没有 Dart 侧工作
        return true;
    }
    return null;
  }
}
