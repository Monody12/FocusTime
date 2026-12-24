import Cocoa
import FlutterMacOS
#if canImport(Sparkle)
import Sparkle
#endif

@main
class AppDelegate: FlutterAppDelegate {
  /// 窗口关闭后进程继续留在菜单栏 / Dock，是否真正退出由 DesktopShellBridge 决定
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  /// 用户从 Dock 再点一次图标时把主窗口带回前台
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      DesktopShellBridge.shared.showMainWindow()
    }
    return true
  }

  /// ⌘Q 始终退出。先让 Dart 保存已满 1 分钟的当前专注，再真正终止。
  /// terminateLater 必须用 reply(toApplicationShouldTerminate:) 收尾，
  /// 不能返回 terminateCancel，否则系统会把这次退出当成用户取消。
  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if DesktopShellBridge.shared.shouldTerminateImmediately() {
      return .terminateNow
    }
    if !DesktopShellBridge.shared.isAttached {
      return .terminateNow
    }
    DesktopShellBridge.shared.prepareForTerminate()
    return .terminateLater
  }
}

// MARK: - 圆环进度视图

/// 剩余时间的弧。坐标系是 AppKit 默认的 y 轴向上：0° 在 3 点，90° 在 12 点。
/// 已过的时间从 12 点沿顺时针挖掉，和主界面 `CircleProgressPainter` 一致。
/// 整圆不用 360° 弧，系统会把它当成零长度。
enum CountdownRing {
  static func remainingPath(center: NSPoint, radius: CGFloat, remaining: CGFloat) -> NSBezierPath? {
    let clamped = min(max(remaining, 0), 1)
    if clamped <= 0 || radius <= 0 { return nil }
    if clamped >= 1 {
      return NSBezierPath(ovalIn: NSRect(
        x: center.x - radius,
        y: center.y - radius,
        width: radius * 2,
        height: radius * 2
      ))
    }
    let elapsed = 1 - clamped
    let arc = NSBezierPath()
    arc.appendArc(
      withCenter: center,
      radius: radius,
      startAngle: 90 - 360 * elapsed,
      endAngle: 90,
      clockwise: true
    )
    return arc
  }
}

/// 用剩余比例画圆环。颜色跟随系统外观（labelColor）
class RingProgressView: NSView {
  var progress: CGFloat = 0 {
    didSet { needsDisplay = true }
  }
  var lineWidth: CGFloat = 2
  var ringColor: NSColor = .labelColor

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    let diameter = min(bounds.width, bounds.height) - lineWidth
    if diameter <= 0 { return }
    let ringRect = NSRect(
      x: (bounds.width - diameter) / 2,
      y: (bounds.height - diameter) / 2,
      width: diameter,
      height: diameter
    )
    let track = NSBezierPath(ovalIn: ringRect)
    track.lineWidth = lineWidth
    ringColor.withAlphaComponent(0.22).setStroke()
    track.stroke()

    guard let arc = CountdownRing.remainingPath(
      center: NSPoint(x: bounds.midX, y: bounds.midY),
      radius: diameter / 2,
      remaining: progress
    ) else { return }
    arc.lineWidth = lineWidth
    arc.lineCapStyle = .round
    ringColor.setStroke()
    arc.stroke()
  }
}

// MARK: - 桌面壳层桥接

/// macOS 桌面壳层：菜单栏番茄钟（NSStatusItem + NSPopover）、关闭窗口行为。
/// 与 Dart 的通道名 `com.focusmytime.desktop_shell`。这里只负责展示和转发，
/// 计时逻辑全部在 Dart 的 TimerNotifier 里。
final class DesktopShellBridge: NSObject, NSPopoverDelegate {
  static let shared = DesktopShellBridge()
  static let channelName = "com.focusmytime.desktop_shell"

  private var channel: FlutterMethodChannel?
  private weak var mainWindow: NSWindow?

  private let statusItem: NSStatusItem
  private let popover = NSPopover()
  private let idleStatusImage: NSImage?

  // 面板控件
  private let panelTitleLabel = NSTextField(labelWithString: "")
  private let panelRingView = RingProgressView()
  private let panelTimeLabel = NSTextField(labelWithString: "")
  private let pauseResumeButton = NSButton(title: "", target: nil, action: nil)
  private let stopButton = NSButton(title: "", target: nil, action: nil)
  private let openButton = NSButton(title: "", target: nil, action: nil)

  // Dart 推下来的最新状态
  private var status = "idle"
  private var remainingSeconds = 0
  private var totalSeconds = 0
  private var taskTitle = ""

  /// Dart 侧已经保存完专注记录，随后的 terminate 直接放行
  private var terminateIsPrepared = false
  /// reply(toApplicationShouldTerminate:) 只能调一次
  private var didReplyToTerminate = false
  /// ⌘Q 等待 Dart 保存时的兜底定时器
  private var terminateFallback: DispatchWorkItem?

  var isAttached: Bool { channel != nil }

  private override init() {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let symbol = NSImage(systemSymbolName: "timer", accessibilityDescription: "FocusMyTime")
    symbol?.isTemplate = true
    idleStatusImage = symbol
    super.init()

    if let button = statusItem.button {
      button.target = self
      button.action = #selector(statusItemClicked)
      button.imagePosition = .imageLeft
      button.imageScaling = .scaleProportionallyDown
      button.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    }

    buildPopover()
    applyState()
  }

  func attach(engine: FlutterEngine, window: NSWindow) {
    mainWindow = window
    let channel = FlutterMethodChannel(
      name: DesktopShellBridge.channelName,
      binaryMessenger: engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handleMethodCall(call, result: result)
    }
    self.channel = channel
  }

  // MARK: 面板与菜单栏

  private func buildPopover() {
    panelTitleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
    panelTitleLabel.textColor = .secondaryLabelColor
    panelTitleLabel.lineBreakMode = .byTruncatingTail
    panelTitleLabel.maximumNumberOfLines = 1
    panelTitleLabel.alignment = .center

    panelRingView.lineWidth = 6
    panelRingView.ringColor = .controlAccentColor

    panelTimeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 26, weight: .semibold)
    panelTimeLabel.alignment = .center

    configurePanelButton(pauseResumeButton, symbol: "pause.fill", title: "暂停", action: #selector(pauseResumeClicked))
    configurePanelButton(stopButton, symbol: "stop.fill", title: "结束", action: #selector(stopClicked))
    configurePanelButton(openButton, symbol: "macwindow", title: "打开主窗口", action: #selector(openMainWindowClicked))

    // 三个按钮等宽时，「打开主窗口」会被挤成「打开主...」。
    // 暂停/结束并排，打开主窗口单独占一行。
    let actionRow = NSStackView(views: [pauseResumeButton, stopButton])
    actionRow.orientation = .horizontal
    actionRow.distribution = .fillEqually
    actionRow.spacing = 8

    panelRingView.translatesAutoresizingMaskIntoConstraints = false
    panelTimeLabel.translatesAutoresizingMaskIntoConstraints = false
    let ringContainer = NSView()
    ringContainer.translatesAutoresizingMaskIntoConstraints = false
    ringContainer.addSubview(panelRingView)
    ringContainer.addSubview(panelTimeLabel)

    let stack = NSStackView(views: [panelTitleLabel, ringContainer, actionRow, openButton])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 14
    stack.translatesAutoresizingMaskIntoConstraints = false

    let content = NSView()
    content.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(stack)

    let controller = NSViewController()
    controller.view = content
    popover.contentViewController = controller
    popover.behavior = .transient
    popover.delegate = self

    NSLayoutConstraint.activate([
      ringContainer.widthAnchor.constraint(equalToConstant: 120),
      ringContainer.heightAnchor.constraint(equalToConstant: 120),
      panelRingView.centerXAnchor.constraint(equalTo: ringContainer.centerXAnchor),
      panelRingView.centerYAnchor.constraint(equalTo: ringContainer.centerYAnchor),
      panelRingView.widthAnchor.constraint(equalToConstant: 104),
      panelRingView.heightAnchor.constraint(equalToConstant: 104),
      panelTimeLabel.centerXAnchor.constraint(equalTo: ringContainer.centerXAnchor),
      panelTimeLabel.centerYAnchor.constraint(equalTo: ringContainer.centerYAnchor, constant: -1),

      stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
      stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
      content.widthAnchor.constraint(equalToConstant: 260),
      panelTitleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
      actionRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
      openButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
    ])
  }

  private func configurePanelButton(_ button: NSButton, symbol: String, title: String, action: Selector) {
    button.target = self
    button.action = action
    button.title = title
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
    button.imagePosition = .imageLeading
    button.bezelStyle = .rounded
    button.font = NSFont.systemFont(ofSize: 13)
    button.cell?.usesSingleLineMode = true
  }

  @objc private func pauseResumeClicked() {
    invokeDart(status == "paused" ? "resumeFocus" : "pauseFocus")
  }

  @objc private func stopClicked() {
    invokeDart("resetFocus")
  }

  @objc private func openMainWindowClicked() {
    popover.close()
    showMainWindow()
  }

  @objc private func statusItemClicked() {
    togglePopover()
  }

  private func togglePopover() {
    guard let button = statusItem.button else { return }
    if popover.isShown {
      popover.close()
      return
    }
    applyState()
    popover.contentSize = popover.contentViewController?.view.fittingSize ?? NSSize(width: 260, height: 240)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
  }

  func showMainWindow() {
    guard let window = mainWindow else { return }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  /// 把 Dart 推下来的状态套到菜单栏和面板上
  private func applyState() {
    let isCounting = (status == "running" || status == "paused")
    let isPaused = (status == "paused")
    var remainingFraction: CGFloat = 0
    if totalSeconds > 0 {
      remainingFraction = CGFloat(remainingSeconds) / CGFloat(totalSeconds)
    }
    let remainingText = Self.formatRemaining(remainingSeconds)
    if let button = statusItem.button {
      if isCounting {
        // 暂停时只淡化整个菜单栏按钮。圆环里再乘一次透明度会比旁边的时间更淡。
        button.image = Self.ringStatusImage(fraction: remainingFraction)
        button.title = remainingText
        button.imagePosition = .imageLeft
        button.alphaValue = isPaused ? 0.45 : 1
        button.toolTip = taskTitle.isEmpty ? "未选择任务" : taskTitle
      } else {
        button.image = idleStatusImage
        button.title = ""
        button.imagePosition = .imageOnly
        button.alphaValue = 1
        button.toolTip = "FocusMyTime"
      }
    }

    panelTitleLabel.stringValue = taskTitle.isEmpty ? "未选择任务" : taskTitle
    panelTimeLabel.stringValue = remainingText
    // 一小时以上是 h:mm:ss，26pt 会画出圆环。
    panelTimeLabel.font = NSFont.monospacedDigitSystemFont(
      ofSize: remainingText.count >= 7 ? 18 : 26,
      weight: .semibold
    )
    panelRingView.progress = remainingFraction
    panelRingView.alphaValue = isPaused ? 0.45 : 1
    panelTimeLabel.alphaValue = isPaused ? 0.45 : 1

    pauseResumeButton.title = isPaused ? "继续" : "暂停"
    pauseResumeButton.image = NSImage(
      systemSymbolName: isPaused ? "play.fill" : "pause.fill",
      accessibilityDescription: pauseResumeButton.title
    )
    pauseResumeButton.isEnabled = isCounting
    stopButton.isEnabled = isCounting
  }

  /// 菜单栏用的模板圆环。画成黑色蒙版，系统会按菜单栏外观着色。
  static func ringStatusImage(fraction: CGFloat) -> NSImage {
    let side: CGFloat = 16
    let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
      let lineWidth: CGFloat = 1.6
      let diameter = side - lineWidth
      let ringRect = NSRect(
        x: lineWidth / 2,
        y: lineWidth / 2,
        width: diameter,
        height: diameter
      )
      let track = NSBezierPath(ovalIn: ringRect)
      track.lineWidth = lineWidth
      NSColor.black.withAlphaComponent(0.28).setStroke()
      track.stroke()

      if let arc = CountdownRing.remainingPath(
        center: NSPoint(x: side / 2, y: side / 2),
        radius: diameter / 2,
        remaining: fraction
      ) {
        arc.lineWidth = lineWidth
        arc.lineCapStyle = .round
        NSColor.black.setStroke()
        arc.stroke()
      }
      return true
    }
    image.isTemplate = true
    return image
  }

  static func formatRemaining(_ seconds: Int) -> String {
    let safeSeconds = max(seconds, 0)
    let hours = safeSeconds / 3600
    let minutes = (safeSeconds % 3600) / 60
    let secs = safeSeconds % 60
    if hours > 0 {
      return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%d:%02d", minutes, secs)
  }

  // MARK: 与 Dart 通信

  private func invokeDart(_ method: String) {
    channel?.invokeMethod(method, arguments: nil)
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "updateState":
      let args = call.arguments as? [String: Any] ?? [:]
      status = args["status"] as? String ?? "idle"
      remainingSeconds = args["remainingSeconds"] as? Int ?? 0
      totalSeconds = args["totalSeconds"] as? Int ?? 0
      taskTitle = args["taskTitle"] as? String ?? ""
      applyState()
      result(nil)
    case "showWindow":
      showMainWindow()
      result(nil)
    case "exitApp":
      // Dart 已经保存完专注记录，随后的 terminate 不再回调 Dart
      terminateIsPrepared = true
      result(nil)
      NSApp.terminate(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 窗口的 windowShouldClose 入口：先不关，等 Dart 回话
  func requestClose(_ window: NSWindow) {
    guard isAttached else {
      terminateIsPrepared = true
      NSApp.terminate(nil)
      return
    }
    channel?.invokeMethod("handleWindowClose", arguments: nil) { [weak self] reply in
      guard let self = self else { return }
      if let shouldHide = reply as? Bool, shouldHide {
        window.orderOut(nil)
        return
      }
      // Dart 回复 false（已保存好）或没有正常回复（引擎异常）：直接退出
      self.terminateIsPrepared = true
      NSApp.terminate(nil)
    }
  }

  /// ⌘Q：先让 Dart 保存，再用 reply 结束 terminateLater。Dart 长时间不回应时兜底退出
  func prepareForTerminate() {
    terminateFallback?.cancel()
    let fallback = DispatchWorkItem { [weak self] in
      self?.finishTerminate()
    }
    terminateFallback = fallback
    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: fallback)
    channel?.invokeMethod("prepareForTerminate", arguments: nil) { [weak self] _ in
      self?.finishTerminate()
    }
  }

  private func finishTerminate() {
    if didReplyToTerminate { return }
    didReplyToTerminate = true
    terminateFallback?.cancel()
    terminateIsPrepared = true
    NSApp.reply(toApplicationShouldTerminate: true)
  }

  /// 已经保存过专注记录时放行终止
  func shouldTerminateImmediately() -> Bool {
    if terminateIsPrepared {
      return true
    }
    return false
  }
}

// MARK: - Sparkle 2 自动更新桥接

/// macOS 应用内自动更新桥接（Sparkle 2 + EdDSA 验签）。
/// 通道 `com.focusmytime.updater`。
/// 自动定时检查交给 Dart 层（每日静默一次），这里仅在用户点击「立即更新」时
/// 探测可用 feed（GitHub Releases 优先，失败回退 focus.dluserver.cn）并拉起原生更新器。
final class SparkleUpdaterBridge: NSObject {
  static let shared = SparkleUpdaterBridge()
  static let channelName = "com.focusmytime.updater"

  private var channel: FlutterMethodChannel?
  private var activeFeedURL: URL?

  #if canImport(Sparkle)
  private var updaterController: SPUStandardUpdaterController?
  #endif

  func attach(engine: FlutterEngine) {
    let channel = FlutterMethodChannel(
      name: SparkleUpdaterBridge.channelName,
      binaryMessenger: engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handleMethodCall(call, result: result)
    }
    self.channel = channel
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "startSparkleUpdate":
      guard let args = call.arguments as? [String: Any],
            let rawUrls = args["feedUrls"] as? [String],
            !rawUrls.isEmpty else {
        result(FlutterError(code: "INVALID_ARGS", message: "feedUrls is required", details: nil))
        return
      }
      startUpdate(feedUrlStrings: rawUrls, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startUpdate(feedUrlStrings: [String], result: @escaping FlutterResult) {
    #if canImport(Sparkle)
    let publicKey = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if publicKey.isEmpty {
      result("UNAVAILABLE")
      return
    }

    let candidates = feedUrlStrings.compactMap { URL(string: $0) }
    if candidates.isEmpty {
      result("INVALID_FEED_URL")
      return
    }

    resolveReachableFeed(candidates: candidates, index: 0) { [weak self] selectedUrl in
      DispatchQueue.main.async {
        guard let self = self else { return }
        guard let feedUrl = selectedUrl else {
          result("FEED_UNREACHABLE")
          return
        }
        self.activeFeedURL = feedUrl
        let controller: SPUStandardUpdaterController
        if let existing = self.updaterController {
          controller = existing
        } else {
          controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
          )
          self.updaterController = controller
        }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
        result("STARTED")
      }
    }
    #else
    result("UNAVAILABLE")
    #endif
  }

  private func resolveReachableFeed(
    candidates: [URL],
    index: Int,
    completion: @escaping (URL?) -> Void
  ) {
    if index >= candidates.count {
      completion(nil)
      return
    }
    let url = candidates[index]
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
    request.httpMethod = "HEAD"
    let task = URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
      if error == nil, let http = response as? HTTPURLResponse, (200...399).contains(http.statusCode) {
        completion(url)
        return
      }
      // 某些源不接受 HEAD，回退一次轻量 GET 探测
      var getRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
      getRequest.httpMethod = "GET"
      let getTask = URLSession.shared.dataTask(with: getRequest) { [weak self] data, getResp, getErr in
        if getErr == nil,
           let http = getResp as? HTTPURLResponse,
           (200...299).contains(http.statusCode),
           let data = data,
           !data.isEmpty {
          completion(url)
          return
        }
        self?.resolveReachableFeed(candidates: candidates, index: index + 1, completion: completion)
      }
      getTask.resume()
    }
    task.resume()
  }
}

#if canImport(Sparkle)
extension SparkleUpdaterBridge: SPUUpdaterDelegate {
  func feedURLString(for updater: SPUUpdater) -> String? {
    return activeFeedURL?.absoluteString
  }
}
#endif
