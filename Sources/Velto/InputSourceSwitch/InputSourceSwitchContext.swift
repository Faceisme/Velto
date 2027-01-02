import AppKit
import ApplicationServices
import Foundation

/// 当前输入上下文。
struct InputSourceContext: Equatable {
  enum Kind: Equatable {
    case app
    case website
    case addressBar
  }
  var kind: Kind
  var bundleID: String
  /// 前台进程。直接激活要把请求发给它。
  var pid: pid_t
  var url: URL?

  /// cache key / 日志用 ID。
  var contextID: String {
    switch kind {
    case .app: return "app:\(bundleID)"
    case .website: return "website:\(bundleID):\(url?.host ?? "")"
    case .addressBar: return "address-bar:\(bundleID)"
    }
  }
}

/// 监听前台 App / 浏览器 Tab 变化,算出 InputSourceContext 后回调。
/// AX 读取全部派发到 AXCallQueue.shared;回调统一跳回主线程。
@MainActor
final class InputSourceContextMonitor {
  /// 上下文变化回调(主线程)。
  var onContextChange: ((InputSourceContext) -> Void)?
  /// 由 Controller 注入:当前是否启用了浏览器规则检测(决定是否跑兜底轮询)。
  var browserDetectionEnabled: () -> Bool = { false }
  /// 由 Controller 注入:某 bundleID 是否被用户勾选为启用浏览器。
  var isBrowserEnabled: (String) -> Bool = { _ in false }

  private var axObserver: AXObserver?
  private var observedPID: pid_t?
  private var pollTimer: Timer?
  private var running = false

  func start() {
    guard !running else { return }
    running = true
    let nc = NSWorkspace.shared.notificationCenter
    nc.addObserver(self, selector: #selector(activeAppChanged(_:)),
                   name: NSWorkspace.didActivateApplicationNotification, object: nil)
    nc.addObserver(self, selector: #selector(activeAppChanged(_:)),
                   name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    evaluate()
  }

  func stop() {
    guard running else { return }
    running = false
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    teardownAXObserver()
    pollTimer?.invalidate()
    pollTimer = nil
  }

  @objc private func activeAppChanged(_ note: Notification) {
    // didActivate 的 userInfo 自带「刚激活的 App」,这是权威答案,必须用它。
    // 通知中心点消息打开 App 这类跨进程激活,didActivate 到达时 frontmostApplication
    // 经常还滞后在旧 App 上 —— 若按旧 App 算上下文会命中"同上下文"静默跳过,这次
    // 激活就被永久漏掉(再无后续事件补救),输入法不切。space 变更通知无此字段,回退。
    let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    evaluate(activatedApp: activated)
  }

  /// 重新计算当前上下文。前台是浏览器则走 AX 读 URL,否则是普通 App。
  /// activatedApp:didActivate 通知里携带的 App,优先于可能滞后的 frontmostApplication。
  func evaluate(activatedApp: NSRunningApplication? = nil) {
    guard running,
          let front = activatedApp ?? NSWorkspace.shared.frontmostApplication,
          let bundleID = front.bundleIdentifier
    else { return }
    if let activatedApp,
       let frontmost = NSWorkspace.shared.frontmostApplication,
       frontmost.processIdentifier != activatedApp.processIdentifier {
      InputSourceSwitchDebugLog.log(
        "didActivate=\(bundleID) 但 frontmost=\(frontmost.bundleIdentifier ?? "?") 滞后,以 didActivate 为准"
      )
    }
    if InputSourceSwitchSelector.isTemporaryWindowApplicationActivation(front) {
      return
    }
    let pid = front.processIdentifier

    if let browser = SupportedBrowserCatalog.browser(forBundleID: bundleID),
       isBrowserEnabled(bundleID) {
      rewireAXObserver(pid: pid)
      reschedulePoll(isBrowserFront: true)
      let engine = browser.engine
      // 走输入法专用通道:与 Switcher 后台扫描隔离,卡死 app 的扫描不拖延本次决策。
      AXCallQueue.shared.scheduleInputSource("input-source-browser:\(pid)") { [weak self] in
        let ctx = BrowserAXReader.readContext(pid: pid, engine: engine)
        DispatchQueue.main.async {
          guard let self, self.running else { return }
          // 这次 AX 读取是异步的(最长可拖到 AXCallQueue 的 1s 超时)。若读取期间用户已切走,
          // 结果就过期了 —— 不能回灌:否则会发出一个已不在前台的浏览器上下文,触发一次错误
          // 切换,还会 cancel 掉新 app 正在跑的切换/校验序列。仅当该浏览器仍在前台才采纳。
          guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
          self.emitBrowserContext(bundleID: bundleID, pid: pid, page: ctx)
        }
      }
    } else {
      teardownAXObserver()
      reschedulePoll(isBrowserFront: false)
      onContextChange?(InputSourceContext(kind: .app, bundleID: bundleID, pid: pid, url: nil))
    }
  }

  private func emitBrowserContext(bundleID: String, pid: pid_t, page: BrowserPageContext) {
    if page.addressBarFocused {
      onContextChange?(InputSourceContext(kind: .addressBar, bundleID: bundleID, pid: pid, url: page.url))
    } else if let url = page.url {
      onContextChange?(InputSourceContext(kind: .website, bundleID: bundleID, pid: pid, url: url))
    } else {
      // 取不到 URL:当成普通 App 处理(不强切)。
      onContextChange?(InputSourceContext(kind: .app, bundleID: bundleID, pid: pid, url: nil))
    }
  }

  // MARK: - AXObserver(浏览器 Tab/焦点/标题变化)

  private func rewireAXObserver(pid: pid_t) {
    if observedPID == pid, axObserver != nil { return }
    teardownAXObserver()

    var observer: AXObserver?
    let callback: AXObserverCallback = { _, _, _, refcon in
      guard let refcon else { return }
      let monitor = Unmanaged<InputSourceContextMonitor>.fromOpaque(refcon).takeUnretainedValue()
      DispatchQueue.main.async { monitor.evaluate() }
    }
    guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
    let appElement = AXClient.application(pid: pid)
    let refcon = Unmanaged.passUnretained(self).toOpaque()
    for note in [
      kAXFocusedWindowChangedNotification,
      kAXFocusedUIElementChangedNotification,
      kAXTitleChangedNotification,
      kAXWindowCreatedNotification,
    ] {
      AXObserverAddNotification(observer, appElement, note as CFString, refcon)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    axObserver = observer
    observedPID = pid
  }

  private func teardownAXObserver() {
    if let axObserver {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(axObserver), .defaultMode)
    }
    axObserver = nil
    observedPID = nil
  }

  // MARK: - 兜底轮询(0.8s,仅浏览器前台 + 启用浏览器检测)

  private func reschedulePoll(isBrowserFront: Bool) {
    pollTimer?.invalidate()
    pollTimer = nil
    guard isBrowserFront, browserDetectionEnabled() else { return }
    pollTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.evaluate() }
    }
  }
}
