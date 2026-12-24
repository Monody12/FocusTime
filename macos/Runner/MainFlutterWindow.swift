import Cocoa
import FlutterMacOS
import EventKit
import UserNotifications

/// macOS 主窗口控制器，同时承担 EventKit 日历桥接职责。
///
/// `device_calendar` 插件不提供 macOS 实现，因此通过 FlutterMethodChannel
/// ("com.focusmytime.calendar") 手动桥接 EventKit API，
/// 使 Dart 层的 `MacOsCalendarPlugin` 可以像调用 Android/iOS 插件一样操作 macOS 日历。
///
/// 兼容性说明：
/// - macOS 14.0 (Sonoma)+ 使用 `requestFullAccessToEvents` 新 API
/// - macOS 10.15 ~ 13.x (Ventura 等) 使用 `requestAccess(to: .event)` 旧 API
/// - macOS 10.14 及更早版本无需权限请求，直接返回 true
class MainFlutterWindow: NSWindow {
  /// EventKit 事件存储实例；授权状态变更后会重新创建以避免缓存过期
  var eventStore = EKEventStore()

  /// 通知中心代理包装层，负责把「用户划掉通知」转发给 Dart 层。
  /// 用 AnyObject? 以兼容 @available(macOS 10.14, *) 的类型。
  private var notificationDismissProxy: AnyObject?

  /// 通知划掉回调通道（需要在插件初始化后再次确认代理已安装）
  private var notificationDismissChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.title = "FocusMyTime"
    self.minSize = NSSize(width: 480, height: 540)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // 注册日历 MethodChannel，将所有 EventKit 操作统一分发到 handleCalendarMethodCall
    let channel = FlutterMethodChannel(name: "com.focusmytime.calendar", binaryMessenger: flutterViewController.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else { return }
      self.handleCalendarMethodCall(call: call, result: result)
    }

    // 注册通知划掉 MethodChannel，让「划掉通知」等同于「关闭铃声」
    let dismissChannel = FlutterMethodChannel(name: "com.focusmytime.notification_dismiss", binaryMessenger: flutterViewController.engine.binaryMessenger)
    notificationDismissChannel = dismissChannel
    dismissChannel.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else { return }
      self.handleNotificationDismissMethodCall(call: call, result: result)
    }
    if #available(macOS 10.14, *) {
      self.installNotificationDismissProxy(channel: dismissChannel)
    }

    super.awakeFromNib()

    // 注册桌面壳层通道（菜单栏番茄钟 + 关闭窗口行为），计时逻辑仍在 Dart
    DesktopShellBridge.shared.attach(engine: flutterViewController.engine, window: self)

    // 注册 Sparkle 2 自动更新桥接通道
    SparkleUpdaterBridge.shared.attach(engine: flutterViewController.engine)
  }

  /// 用户点关闭按钮 / ⌘W 时先问 Dart：按设置决定隐藏窗口还是退出。
  /// ⌘Q 不走这里，由 AppDelegate.applicationShouldTerminate 处理（始终退出）
  override func performClose(_ sender: Any?) {
    DesktopShellBridge.shared.requestClose(self)
  }

  /// 退出流程里系统会再调 close()。这时必须真正关掉窗口，
  /// 否则会再次询问 Dart，退出停住。
  override func close() {
    if DesktopShellBridge.shared.shouldTerminateImmediately() {
      super.close()
      return
    }
    DesktopShellBridge.shared.requestClose(self)
  }

  /// 安装通知中心代理包装层（幂等）
  ///
  /// flutter_local_notifications 在插件注册时把 center.delegate 设为它自己，
  /// 这里在它外面包一层：点击/按钮继续交给插件处理，划掉通知额外通知 Dart 层。
  @available(macOS 10.14, *)
  private func installNotificationDismissProxy(channel: FlutterMethodChannel) {
    let center = UNUserNotificationCenter.current()
    if center.delegate is NotificationDismissProxy {
      return
    }
    let proxy = NotificationDismissProxy(wrappedDelegate: center.delegate, channel: channel)
    notificationDismissProxy = proxy
    center.delegate = proxy
  }

  /// 通知划掉通道的方法分发
  func handleNotificationDismissMethodCall(call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "installDismissProxy":
      if #available(macOS 10.14, *), let channel = notificationDismissChannel {
        installNotificationDismissProxy(channel: channel)
      }
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 日历 MethodChannel 统一分发器
  func handleCalendarMethodCall(call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    // MARK: - 权限相关

    /// 检查当前应用是否已获得日历完整访问权限
    /// macOS 14+ 必须区分 fullAccess 与 writeOnly：
    /// writeOnly 无法读取日历列表和已有事件，会导致重复建日历且无法更新/删除。
    case "hasPermissions":
      result(hasFullCalendarAccess())

    /// 返回详细的日历权限与目标日历状态，供设置页展示
    case "getCalendarStatus":
      let authStatus = EKEventStore.authorizationStatus(for: .event)
      let fullAccess = hasFullCalendarAccess()
      var isWriteOnly = false
      if #available(macOS 14.0, *) {
        isWriteOnly = (authStatus == .writeOnly)
      }
      var statusPayload: [String: Any] = [
        "supported": true,
        "hasFullAccess": fullAccess,
        "isWriteOnly": isWriteOnly,
        "status": calendarAuthStatusLabel(authStatus),
        "writable": false
      ]
      if fullAccess {
        let targetName = (call.arguments as? [String: Any])?["calendarName"] as? String ?? "FocusMyTime 提醒"
        let calendars = eventStore.calendars(for: .event)
        if let existing = calendars.first(where: { $0.title == targetName }) {
          statusPayload["calendarId"] = existing.calendarIdentifier
          statusPayload["calendarName"] = existing.title
          statusPayload["sourceTitle"] = existing.source?.title ?? ""
          statusPayload["sourceType"] = calendarSourceTypeLabel(existing.source?.sourceType)
          statusPayload["writable"] = existing.allowsContentModifications
        } else if let defaultCal = eventStore.defaultCalendarForNewEvents {
          statusPayload["calendarName"] = targetName
          statusPayload["sourceTitle"] = preferredCalendarSource()?.title ?? defaultCal.source?.title ?? ""
          statusPayload["sourceType"] = calendarSourceTypeLabel(preferredCalendarSource()?.sourceType ?? defaultCal.source?.sourceType)
          statusPayload["writable"] = false
        }
      }
      result(statusPayload)

    /// 打开系统「日历」应用，方便用户直接核对写入结果
    case "openCalendarApp":
      if let appUrl = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") {
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.openApplication(at: appUrl, configuration: config) { _, error in
          DispatchQueue.main.async {
            if let error = error {
              result(FlutterError(code: "OPEN_FAILED", message: error.localizedDescription, details: nil))
            } else {
              result(true)
            }
          }
        }
      } else {
        result(false)
      }

    /// 请求日历访问权限，按 macOS 版本选择对应 API
    /// 注意：权限回调在后台线程，必须切回主线程才能调用 FlutterResult，
    /// 且授权完成后重建 EKEventStore 以避开授权前缓存的空 sources/calendars。
    case "requestPermissions":
      if #available(macOS 14.0, *) {
        // macOS 14+ Sonoma: 使用新的 Full Access API（替代已废弃的 requestAccess）
        eventStore.requestFullAccessToEvents { [weak self] granted, error in
          DispatchQueue.main.async {
            self?.refreshEventStore()
            if let error = error {
              result(FlutterError(code: "PERMISSION_FAILED", message: error.localizedDescription, details: nil))
            } else {
              result(granted)
            }
          }
        }
      } else if #available(macOS 10.15, *) {
        // macOS 10.15 ~ 13.x: 使用旧版 API（Ventura 等系统走这里）
        eventStore.requestAccess(to: .event) { [weak self] granted, error in
          DispatchQueue.main.async {
            self?.refreshEventStore()
            if let error = error {
              result(FlutterError(code: "PERMISSION_FAILED", message: error.localizedDescription, details: nil))
            } else {
              result(granted)
            }
          }
        }
      } else {
        // macOS 10.14 及更早：无需权限
        result(true)
      }

    // MARK: - 日历管理

    /// 获取设备上所有日历列表，返回 [{id, name, isReadOnly, sourceTitle, sourceType}]
    case "retrieveCalendars":
      let calendars = eventStore.calendars(for: .event)
      let list = calendars.map { cal -> [String: Any] in
        return [
          "id": cal.calendarIdentifier,
          "name": cal.title,
          "isReadOnly": !cal.allowsContentModifications,
          "sourceTitle": cal.source?.title ?? "",
          "sourceType": calendarSourceTypeLabel(cal.source?.sourceType)
        ]
      }
      result(list)

    /// 创建新日历，优先使用本地 (Local) 源（「我的 Mac 上」），其次回退到默认源或 CalDAV 源
    case "createCalendar":
      guard let args = call.arguments as? [String: Any],
            let name = args["name"] as? String else {
        result(FlutterError(code: "INVALID_ARGS", message: "Invalid arguments", details: nil))
        return
      }
      let calendar = EKCalendar(for: .event, eventStore: eventStore)
      calendar.title = name

      if let source = preferredCalendarSource() {
        calendar.source = source
      } else {
        result(FlutterError(code: "NO_CALENDAR_SOURCE", message: "No writable calendar source available", details: nil))
        return
      }
      calendar.cgColor = NSColor(
        srgbRed: CGFloat(0x1F) / 255.0,
        green: CGFloat(0x9D) / 255.0,
        blue: CGFloat(0x55) / 255.0,
        alpha: 1.0
      ).cgColor

      do {
        try eventStore.saveCalendar(calendar, commit: true)
        result(calendar.calendarIdentifier)
      } catch {
        result(FlutterError(code: "SAVE_FAILED", message: error.localizedDescription, details: nil))
      }

    // MARK: - 事件操作

    /// 创建或更新日历事件（有 eventId 则更新，无则创建）
    /// 传入参数：calendarId, eventId, title, description, start(毫秒时间戳), end(毫秒时间戳), status?, reminders?
    /// 返回：保存后的 eventId
    case "createOrUpdateEvent":
      guard let args = call.arguments as? [String: Any],
            let title = args["title"] as? String,
            let startMs = int64Arg(args["start"]),
            let endMs = int64Arg(args["end"]) else {
        result(FlutterError(code: "INVALID_ARGS", message: "Invalid arguments", details: nil))
        return
      }

      if !hasFullCalendarAccess() {
        result(FlutterError(code: "PERMISSION_DENIED", message: "Full calendar access is required", details: nil))
        return
      }

      let calendarId = args["calendarId"] as? String
      let eventId = args["eventId"] as? String
      let description = args["description"] as? String
      let status = args["status"] as? String

      // 有 eventId → 复用已有事件（UPDATE），无 → 创建新事件（INSERT）
      var event: EKEvent!
      if let eId = eventId, let existing = eventStore.event(withIdentifier: eId) {
        event = existing
      } else {
        event = EKEvent(eventStore: eventStore)
      }

      // 指定日历且可写 → 使用指定的；否则回退默认可写日历
      if let cId = calendarId, let cal = eventStore.calendar(withIdentifier: cId), cal.allowsContentModifications {
        event.calendar = cal
      } else if event.calendar == nil || !event.calendar.allowsContentModifications {
        if let defaultCal = eventStore.defaultCalendarForNewEvents, defaultCal.allowsContentModifications {
          event.calendar = defaultCal
        } else {
          result(FlutterError(code: "CALENDAR_READ_ONLY", message: "No writable calendar available", details: nil))
          return
        }
      }

      event.title = title
      event.notes = description
      // Dart 传入的是毫秒时间戳，需要转换为秒
      event.startDate = Date(timeIntervalSince1970: TimeInterval(startMs) / 1000.0)
      event.endDate = Date(timeIntervalSince1970: TimeInterval(endMs) / 1000.0)

      // 与 Dart 传入的 reminders / status 保持一致；已完成或取消时不挂闹钟。
      if status == "Canceled" {
        event.alarms = nil
      } else if let rawReminders = args["reminders"] as? [Any] {
        var alarms: [EKAlarm] = []
        for item in rawReminders {
          if let minutes = int64Arg(item) {
            alarms.append(EKAlarm(relativeOffset: TimeInterval(-minutes * 60)))
          }
        }
        event.alarms = alarms.isEmpty ? nil : alarms
      } else {
        // 兼容旧调用方未传 reminders 的情况
        event.alarms = [EKAlarm(relativeOffset: 0)]
      }

      do {
        try eventStore.save(event, span: .thisEvent, commit: true)
        if let identifier = event.eventIdentifier {
          result(identifier)
        } else {
          result(FlutterError(code: "SAVE_FAILED", message: "Event saved without identifier", details: nil))
        }
      } catch {
        result(FlutterError(code: "SAVE_FAILED", message: error.localizedDescription, details: nil))
      }

    /// 删除指定事件，事件不存在时视为成功（幂等）
    case "deleteEvent":
      guard let args = call.arguments as? [String: Any],
            let eventId = args["eventId"] as? String else {
        result(FlutterError(code: "INVALID_ARGS", message: "Invalid arguments", details: nil))
        return
      }

      if let event = eventStore.event(withIdentifier: eventId) {
        do {
          try eventStore.remove(event, span: .thisEvent, commit: true)
          result(true)
        } catch {
          result(FlutterError(code: "DELETE_FAILED", message: error.localizedDescription, details: nil))
        }
      } else {
        // 事件不存在也算删除成功（防止因手动删除导致的报错）
        result(true)
      }

    /// 删除整个日历及其所有事件，日历不存在时视为成功
    case "deleteCalendar":
      guard let args = call.arguments as? [String: Any],
            let calendarId = args["calendarId"] as? String else {
        result(FlutterError(code: "INVALID_ARGS", message: "Invalid arguments", details: nil))
        return
      }
      if let cal = eventStore.calendar(withIdentifier: calendarId) {
        do {
          try eventStore.removeCalendar(cal, commit: true)
          result(true)
        } catch {
          result(FlutterError(code: "DELETE_FAILED", message: error.localizedDescription, details: nil))
        }
      } else {
        result(true)
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 授权状态变化后重建 EKEventStore，避免 macOS 缓存授权前的空日历列表
  private func refreshEventStore() {
    eventStore.reset()
    eventStore = EKEventStore()
  }

  /// 仅完整访问权限视为可用，排除 macOS 14+ 的 writeOnly
  private func hasFullCalendarAccess() -> Bool {
    let status = EKEventStore.authorizationStatus(for: .event)
    if #available(macOS 14.0, *) {
      return status == .fullAccess || status == .authorized
    }
    return status == .authorized
  }

  /// 选择新建日历的目标源：优先本地（「我的 Mac 上」），其次默认日历源，最后可用 CalDAV 源
  private func preferredCalendarSource() -> EKSource? {
    let sources = eventStore.sources.filter { $0.sourceType == .local || $0.sourceType == .calDAV }
    return sources.first(where: { $0.sourceType == .local })
      ?? eventStore.defaultCalendarForNewEvents?.source
      ?? sources.first
  }

  private func calendarAuthStatusLabel(_ status: EKAuthorizationStatus) -> String {
    if #available(macOS 14.0, *) {
      switch status {
      case .fullAccess:
        return "fullAccess"
      case .writeOnly:
        return "writeOnly"
      case .authorized:
        return "authorized"
      case .denied:
        return "denied"
      case .restricted:
        return "restricted"
      case .notDetermined:
        return "notDetermined"
      @unknown default:
        return "unknown"
      }
    }
    switch status {
    case .authorized:
      return "authorized"
    case .denied:
      return "denied"
    case .restricted:
      return "restricted"
    case .notDetermined:
      return "notDetermined"
    default:
      return "unknown"
    }
  }

  private func calendarSourceTypeLabel(_ type: EKSourceType?) -> String {
    guard let type = type else { return "unknown" }
    switch type {
    case .local:
      return "local"
    case .exchange:
      return "exchange"
    case .calDAV:
      return "calDAV"
    case .mobileMe:
      return "iCloud"
    case .subscribed:
      return "subscribed"
    case .birthdays:
      return "birthdays"
    @unknown default:
      return "unknown"
    }
  }

  /// 将 Dart 传入的 Any? 类型安全转换为 Int64
  /// Flutter MethodChannel 在不同平台可能传入 Int、Int64 或 NSNumber 类型
  private func int64Arg(_ value: Any?) -> Int64? {
    if let value = value as? Int64 {
      return value
    }
    if let value = value as? Int {
      return Int64(value)
    }
    if let value = value as? NSNumber {
      return value.int64Value
    }
    return nil
  }
}

/// UNUserNotificationCenter 代理包装层
///
/// flutter_local_notifications 不处理「用户划掉通知」（UNNotificationDismissActionIdentifier），
/// 这里拦截该动作并通过 MethodChannel 通知 Dart 层停止铃声，其余动作原样转发给插件。
@available(macOS 10.14, *)
final class NotificationDismissProxy: NSObject, UNUserNotificationCenterDelegate {
  private let wrappedDelegate: UNUserNotificationCenterDelegate?
  private let channel: FlutterMethodChannel

  private let willPresentSelector = #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))
  private let didReceiveSelector = #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))

  init(wrappedDelegate: UNUserNotificationCenterDelegate?, channel: FlutterMethodChannel) {
    self.wrappedDelegate = wrappedDelegate
    self.channel = channel
    super.init()
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    if let delegate = wrappedDelegate, delegate.responds(to: willPresentSelector) {
      delegate.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
    } else {
      completionHandler([])
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
    if response.actionIdentifier == UNNotificationDismissActionIdentifier {
      let request = response.notification.request
      var arguments: [String: Any] = [:]
      if let notificationId = Int(request.identifier) {
        arguments["notificationId"] = notificationId
      }
      if let payload = request.content.userInfo["payload"] as? String {
        arguments["payload"] = payload
      }
      DispatchQueue.main.async {
        self.channel.invokeMethod("onNotificationDismissed", arguments: arguments)
      }
    }

    if let delegate = wrappedDelegate, delegate.responds(to: didReceiveSelector) {
      delegate.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
    } else {
      completionHandler()
    }
  }
}
