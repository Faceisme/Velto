import ApplicationServices
import Cocoa

/// 一次后台 AX 扫描的结果。从后台线程封装好,交给主线程合并到 windows 字典。
///
/// `@unchecked Sendable`:`AXUIElement` 是 CF 类型,线程间传引用是安全的(它
/// 自己有内部锁),Swift 看不出来 —— 我们对这个边界负责。
/// 把单个 AXUIElement 包成可跨线程传递的 Sendable 容器。
/// 我们对线程安全负责:AXUIElement 是 CF 类型,引用传递本身就是线程安全的。
struct SwitcherAxRefBox: @unchecked Sendable {
    let element: AXUIElement
}

struct SwitcherWindowProbe: @unchecked Sendable {
    let axUiElement: AXUIElement
    let wid: CGWindowID
    let title: String?
    let cgTitle: String?
    let subrole: String?
    let role: String?
    let size: CGSize?
    let position: CGPoint?
    let isMinimized: Bool
    let isFullscreen: Bool
    let hasOnlyWindowChromeChildren: Bool
    /// 走 CGWindowList 兜底管线构造(见 SwitcherWindowList.cgFallbackProbe)。
    var isCgOnly: Bool = false
    /// AX 列出了它,属性却一个都没读回来(目标 app 主线程忙,读超时)。判不了是不是
    /// 窗口:不收录,也不算"判成非窗口",去留交给 WindowServer(见 applyProbes)。
    var isUnreadable: Bool = false

    func hasUserVisibleTitle(appLocalizedName: String?) -> Bool {
        if Self.normalizedTitle(cgTitle) != nil { return true }
        guard let title = Self.normalizedTitle(title) else { return false }
        return !Self.isSyntheticWindowTitle(title, appLocalizedName: appLocalizedName)
    }

    func shouldHideSyntheticSwitcherWindow(bundleIdentifier: String?, appLocalizedName: String?) -> Bool {
        guard !isMinimized,
              Self.normalizedTitle(cgTitle) == nil,
              AppQuirks.hidesSyntheticSwitcherWindows(
                bundleIdentifier: bundleIdentifier,
                appName: appLocalizedName
              )
        else {
            return false
        }

        if let title = Self.normalizedTitle(title) {
            return Self.isSyntheticWindowTitle(title, appLocalizedName: appLocalizedName)
        }

        return hasOnlyWindowChromeChildren
    }

    static func hasNoTitle(axTitle: String?, cgTitle: String?) -> Bool {
        normalizedTitle(axTitle) == nil && normalizedTitle(cgTitle) == nil
    }

    static func hasOnlyWindowChromeChildren(_ window: AXUIElement) -> Bool {
        guard let children = AXClient.elements(kAXChildrenAttribute, of: window) else { return false }
        guard !children.isEmpty else { return true }
        return children.allSatisfy(isChromeOnlyChild)
    }

    private static func isChromeOnlyChild(_ child: AXUIElement) -> Bool {
        let attrs = AXClient.values(of: child, [
            kAXRoleAttribute as String,
            kAXSubroleAttribute as String,
            kAXTitleAttribute as String,
            kAXValueAttribute as String,
            kAXSizeAttribute as String,
        ])
        let role = attrs[kAXRoleAttribute as String] as? String
        if role == kAXButtonRole as String,
           let subrole = attrs[kAXSubroleAttribute as String] as? String,
           windowChromeButtonSubroles.contains(subrole)
        {
            return true
        }
        // 微信 4.x 在合成空窗里塞了一个 10x16 的无字 AXStaticText 占位元素。
        // 视为 chrome 一类 —— 真主窗不会出现"全是 chrome + 微型空文本"的组合。
        if role == kAXStaticTextRole as String,
           let raw = attrs[kAXSizeAttribute as String],
           let size = AXClient.size(from: raw),
           size.width < 40, size.height < 40
        {
            let title = (attrs[kAXTitleAttribute as String] as? String) ?? ""
            let valueStr = (attrs[kAXValueAttribute as String] as? String) ?? ""
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedValue = valueStr.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedTitle.isEmpty && trimmedValue.isEmpty
        }
        return false
    }

    private static let windowChromeButtonSubroles: Set<String> = [
        kAXCloseButtonSubrole as String,
        kAXMinimizeButtonSubrole as String,
        kAXZoomButtonSubrole as String,
        "AXFullScreenButton",
        "AXToolbarButton",
    ]

    var isUntitledPlaceholderCandidate: Bool {
        Self.normalizedTitle(title) == nil && Self.normalizedTitle(cgTitle) == nil && !isMinimized
    }

    private static func normalizedTitle(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isSyntheticWindowTitle(_ title: String, appLocalizedName: String?) -> Bool {
        AppQuirks.isSyntheticSwitcherWindowTitle(title, appName: appLocalizedName)
    }
}

/// AX 字符串常量 —— 这两个在某些 SDK 版本里没桥接成 Swift 常量,直接用字符串。
private let kAXFullScreenAttribute = "AXFullScreen"

/// 缺失窗口的删除策略。
///
/// 普通 AX 扫描可能因为目标 app 短暂无响应漏掉窗口,所以保留两次 miss 才删。
/// 但关闭 / 最小化这类明确窗口状态通知已经说明窗口集合或可见性发生变化,
/// 这时继续等第二次扫描会让 Cmd+Tab 列表残留一次。
enum SwitcherWindowMissPolicy {
    case routineScan
    case explicitWindowStateChange

    var removalThreshold: Int {
        switch self {
        case .routineScan:
            return 2
        case .explicitWindowStateChange:
            return 1
        }
    }
}

struct SwitcherWindowMissState {
    private(set) var count: Int

    init(count: Int = 0) {
        self.count = max(0, count)
    }

    mutating func markSeen() {
        count = 0
    }

    mutating func recordMiss(using policy: SwitcherWindowMissPolicy) -> Bool {
        count += 1
        return count >= policy.removalThreshold
    }
}

/// 全局窗口清单。所有读写都在主线程上,AX 调用通过 `AXCallQueue` 后台化。
@MainActor
final class SwitcherWindowList {
    static let shared = SwitcherWindowList()

    /// 跟踪中的 app
    private var apps: [pid_t: SwitcherApp] = [:]

    /// 跟踪中的窗口
    private(set) var windows: [CGWindowID: SwitcherWindow] = [:]

    /// 当前最前台 app 的 pid
    var frontmostPid: pid_t?

    /// 是否维护窗口索引。切换器关闭时置 false —— 跳过 AX 全量扫描与缩略图预热这些重活
    /// (观察者仍在,但回调里直接 return,几乎零开销);重新开启时全量补一次。
    /// 只在主线程(AX 回调 / 偏好变更都在主线程)读写。
    private(set) var maintainsIndex = true

    private var didInitialize = false
    private var lastGhostProbeTime: TimeInterval = 0
    /// 已经派发了 ghost probe 还没回来。AXCallQueue 串行所以不会真并发,
    /// 但 in-flight 期间再派只会让 probe 堆积在队尾 —— 用这个旗子直接挡掉。
    private var ghostProbeInFlight = false

    private init() {}

    // MARK: - 生命周期

    func start() {
        guard !didInitialize else { return }
        didInitialize = true

        for app in NSWorkspace.shared.runningApplications {
            addApp(app)
        }

        let wsc = NSWorkspace.shared.notificationCenter
        wsc.addObserver(self, selector: #selector(workspaceDidLaunchApp(_:)),
                        name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        wsc.addObserver(self, selector: #selector(workspaceDidTerminateApp(_:)),
                        name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        wsc.addObserver(self, selector: #selector(workspaceDidActivateApp(_:)),
                        name: NSWorkspace.didActivateApplicationNotification, object: nil)

        frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    @objc private func workspaceDidLaunchApp(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        addApp(app)
    }

    @objc private func workspaceDidTerminateApp(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        removeApp(pid: app.processIdentifier)
    }

    @objc private func workspaceDidActivateApp(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        frontmostPid = app.processIdentifier
        // AX 激活通知不可靠:iPhone 镜像这类没有 AX 服务的 app、观察者注册失败的
        // app 根本收不到 —— 这里补一次焦点读取,读不到时 applyFocusedWindow 按
        // app 粒度兜底提升(同 key 节流,AX 通知那路先到时这次只是空跑)。
        updateFocusedWindowMRU(pid: app.processIdentifier)
        syncWindowsForApp(pid: app.processIdentifier)
    }

    // MARK: - App 管理

    private func addApp(_ runningApplication: NSRunningApplication) {
        let pid = runningApplication.processIdentifier
        guard apps[pid] == nil else { return }
        let app = SwitcherApp(runningApplication)
        guard app.isEligibleForTracking else { return }
        apps[pid] = app
        app.startObserving(Self.axObserverCallback, Unmanaged.passUnretained(self).toOpaque())
        // 首次发现这个 app:跑一次暴力枚举,把它在所有 Space 上的窗口一次性收齐。
        syncWindowsForApp(pid: pid, includeBruteForce: true)
    }

    private func removeApp(pid: pid_t) {
        guard let app = apps.removeValue(forKey: pid) else { return }
        // 先反订阅这个 app 所有窗口的窗口级通知,再让 app 自己 stopObserving
        // (后者会移除 AX runloop source,observer 整体析构)
        for w in windows.values where w.application.pid == pid {
            unsubscribeWindowNotifications(w)
        }
        app.stopObserving()
        let removedWids = windows.values.filter { $0.application.pid == pid }.map(\.cgWindowId)
        for wid in removedWids { windows.removeValue(forKey: wid) }
        if !removedWids.isEmpty {
            compactMRUOrdering()
        }
    }

    // MARK: - 窗口同步

    /// 由 SwitcherController 按"切换器是否启用"驱动。关闭时停掉后台扫描/缩略图预热;
    /// 重新开启时全量补一次(把禁用期间漏掉的窗口变化补回来)。主线程调用。
    func setMaintainsIndex(_ enabled: Bool) {
        guard maintainsIndex != enabled else { return }
        maintainsIndex = enabled
        if enabled {
            for pid in apps.keys {
                syncWindowsForApp(pid: pid, includeBruteForce: true)
            }
        }
    }

    private func syncWindowsForApp(
        pid: pid_t,
        includeBruteForce: Bool = false,
        missingWindowPolicy: SwitcherWindowMissPolicy = .routineScan
    ) {
        guard maintainsIndex else { return }
        guard let app = apps[pid] else { return }
        AXCallQueue.shared.schedule("sync-\(pid)") { [weak self] in
            let traceApp = SwitcherDebugLog.shouldTrace(
                bundleIdentifier: app.bundleIdentifier,
                appName: app.localizedName
            )
            guard let axWindows = app.copyAxWindows(includeBruteForce: includeBruteForce) else {
                // AX 完全不响应(标准调用失败 + 暴力枚举也空)。注意这条路径**不会**
                // 走下面的 CGWindowList 兜底 —— 兜底只接"AX 成功但返回空"。
                if traceApp {
                    SwitcherDebugLog.log("sync pid=\(pid) app=\(app.localizedName ?? "?") copyAxWindows=nil(AX 不响应)→ 整轮跳过,CG 兜底没机会跑")
                }
                return
            }
            var probes: [SwitcherWindowProbe] = axWindows.compactMap { ax in
                guard let wid = AXClient.windowID(of: ax) else {
                    if traceApp {
                        let t = AXClient.values(of: ax, [kAXTitleAttribute as String, kAXSubroleAttribute as String])
                        SwitcherDebugLog.log("  sync DROP: _AXUIElementGetWindow 拿不到 wid title=\"\(t[kAXTitleAttribute as String] as? String ?? "-")\" subrole=\(t[kAXSubroleAttribute as String] as? String ?? "-")")
                    }
                    return nil
                }
                let attrs = AXClient.values(of: ax, [
                    kAXTitleAttribute as String,
                    kAXSubroleAttribute as String,
                    kAXRoleAttribute as String,
                    kAXSizeAttribute as String,
                    kAXPositionAttribute as String,
                    kAXMinimizedAttribute as String,
                    kAXFullScreenAttribute,
                ])
                let size: CGSize? = attrs[kAXSizeAttribute as String].flatMap(AXClient.size(from:))
                let position: CGPoint? = attrs[kAXPositionAttribute as String].flatMap(AXClient.point(from:))
                let axTitle = attrs[kAXTitleAttribute as String] as? String
                let cgTitle = SwitcherAxRead.cgTitle(for: wid)
                let hasOnlyWindowChromeChildren: Bool
                if AppQuirks.hidesSyntheticSwitcherWindows(
                    bundleIdentifier: app.bundleIdentifier,
                    appName: app.localizedName
                ),
                   SwitcherWindowProbe.hasNoTitle(axTitle: axTitle, cgTitle: cgTitle)
                {
                    hasOnlyWindowChromeChildren = SwitcherWindowProbe.hasOnlyWindowChromeChildren(ax)
                } else {
                    hasOnlyWindowChromeChildren = false
                }
                return SwitcherWindowProbe(
                    axUiElement: ax,
                    wid: wid,
                    title: axTitle,
                    cgTitle: cgTitle,
                    subrole: attrs[kAXSubroleAttribute as String] as? String,
                    role: attrs[kAXRoleAttribute as String] as? String,
                    size: size,
                    position: position,
                    isMinimized: (attrs[kAXMinimizedAttribute as String] as? Bool) ?? false,
                    isFullscreen: (attrs[kAXFullScreenAttribute] as? Bool) ?? false,
                    hasOnlyWindowChromeChildren: hasOnlyWindowChromeChildren,
                    isUnreadable: attrs.isEmpty
                )
            }
            // AX 兜底:富途牛牛这类 app 对 Accessibility 零窗口暴露(kAXWindows
            // 与私有暴力枚举都返回空),AX 管线永远看不见它们的窗口 —— 改用
            // CGWindowList 兜底,它对所有进程的窗口一视同仁。
            if probes.isEmpty {
                probes = Self.cgFallbackProbes(pid: pid, appElement: app.axUiElement)
                if traceApp {
                    SwitcherDebugLog.log("sync pid=\(pid) app=\(app.localizedName ?? "?") AX 探针为空 → CG 兜底捞到 \(probes.count) 个")
                }
            } else if traceApp {
                SwitcherDebugLog.log("sync pid=\(pid) app=\(app.localizedName ?? "?") axWindows=\(axWindows.count) probes=\(probes.count)(有 AX 探针,不走 CG 兜底)")
            }
            let spaceMap = SwitcherSpaces.spaces(forWindowIds: probes.map(\.wid))
            Task { @MainActor [weak self] in
                self?.applyProbes(
                    probes,
                    for: pid,
                    spaceMap: spaceMap,
                    missingWindowPolicy: missingWindowPolicy
                )
            }
        }
    }

    /// CGWindowList 兜底管线。对 AX 空窗的 app 才调,后台 AX 队列上执行。
    /// 构造的探针标记 isCgOnly:不订阅窗口级 AX 通知(没有真窗口 element 可订),
    /// 用 app 元素占位 axUiElement —— raise 走 SLPS 只需 pid+wid,AX raise 那步落在
    /// app 元素上无害空转。
    /// ponytail: 每次全量扫一遍系统窗口;只对 AX 空窗 app 触发、频率低,够用;
    /// 真成热点再按 pid 做缓存。
    nonisolated static func cgFallbackProbes(pid: pid_t, appElement: AXUIElement) -> [SwitcherWindowProbe] {
        WindowSnapshot.all().windows.compactMap { cgFallbackProbe(window: $0, pid: pid, appElement: appElement) }
    }

    /// 单行 CGWindowList 记录 → 探针的纯函数(便于单测)。保留条件:属于本 app、
    /// 普通或置顶浮动窗口(排除菜单/程序坞等高层)、alpha 可见、有非空标题(排除工具条/
    /// 无名浮层,也是 tile 标签来源)、尺寸过关(与 AX 判别同阈值)。
    nonisolated static func cgFallbackProbe(window: WindowInfo, pid: pid_t, appElement: AXUIElement) -> SwitcherWindowProbe? {
        guard window.pid == pid, window.isAppWindow, let rawName = window.name else { return nil }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, window.alpha > 0.1 else { return nil }
        let bounds = window.bounds
        guard bounds.width > 100, bounds.height > 50 else { return nil }
        return SwitcherWindowProbe(
            axUiElement: appElement,
            wid: window.id,
            title: name,
            cgTitle: name,
            subrole: kAXStandardWindowSubrole as String,
            role: kAXWindowRole as String,
            size: bounds.size,
            position: bounds.origin,
            isMinimized: false,
            isFullscreen: false,
            hasOnlyWindowChromeChildren: false,
            isCgOnly: true
        )
    }

    private func applyProbes(
        _ probes: [SwitcherWindowProbe],
        for pid: pid_t,
        spaceMap: [CGWindowID: [CGSSpaceID]],
        missingWindowPolicy: SwitcherWindowMissPolicy = .routineScan
    ) {
        guard let app = apps[pid] else { return }
        // 窗口集合变化(新增 / 删除)—— 仅这种情况需要重排 lastFocusOrder。
        // 字段更新(title/size/...)不影响 MRU 序,不触发 compact。
        var setChanged = false
        var seenWids = Set<CGWindowID>()
        // AX 读到了、但判成非窗口(尺寸 / subrole / 合成窗 / 无标题占位)的 wid:照走
        // miss 策略。其余没看见的删之前先问 WindowServer(见下方删除循环)。
        var rejectedWids = Set<CGWindowID>()
        let traceApp = SwitcherDebugLog.shouldTrace(bundleIdentifier: app.bundleIdentifier, appName: app.localizedName)
        let actualProbes = probes.filter { probe in
            if probe.isUnreadable {
                if traceApp { SwitcherDebugLog.log("  applyProbes SKIP wid=\(probe.wid) reason=属性读不回(AX 超时)") }
                return false
            }
            let keep = SwitcherWindowDiscriminator.isActualWindow(
                bundleIdentifier: app.bundleIdentifier,
                wid: probe.wid,
                title: probe.title,
                subrole: probe.subrole,
                role: probe.role,
                size: probe.size
            )
            if !keep {
                rejectedWids.insert(probe.wid)
                if traceApp {
                    SwitcherDebugLog.log("  applyProbes DROP wid=\(probe.wid) reason=isActualWindow=false subrole=\(probe.subrole ?? "-") size=\(probe.size.map { "\(Int($0.width))x\(Int($0.height))" } ?? "-")")
                }
            }
            return keep
        }
        let appHasTitledWindow = actualProbes.contains { $0.hasUserVisibleTitle(appLocalizedName: app.localizedName) }
        if traceApp {
            SwitcherDebugLog.log("  applyProbes pid=\(pid) actualCount=\(actualProbes.count) appHasTitledWindow=\(appHasTitledWindow)")
        }
        for probe in actualProbes {
            if probe.shouldHideSyntheticSwitcherWindow(
                bundleIdentifier: app.bundleIdentifier,
                appLocalizedName: app.localizedName
            ) {
                rejectedWids.insert(probe.wid)
                if traceApp { SwitcherDebugLog.log("    DROP wid=\(probe.wid) reason=shouldHideSyntheticSwitcherWindow") }
                continue
            }
            if appHasTitledWindow && probe.isUntitledPlaceholderCandidate {
                rejectedWids.insert(probe.wid)
                if traceApp { SwitcherDebugLog.log("    DROP wid=\(probe.wid) reason=untitledPlaceholderCandidate") }
                continue
            }
            if traceApp { SwitcherDebugLog.log("    KEEP wid=\(probe.wid) axTitle=\"\(probe.title ?? "<nil>")\" cgTitle=\"\(probe.cgTitle ?? "<nil>")\"") }
            seenWids.insert(probe.wid)
            let resolvedTitle = SwitcherAxRead.bestEffortTitle(
                axTitle: probe.title,
                cgTitle: probe.cgTitle,
                appLocalizedName: app.localizedName
            )
            if let existing = windows[probe.wid] {
                var missState = SwitcherWindowMissState(count: existing.missCount)
                missState.markSeen()
                existing.missCount = missState.count   // 本轮扫描到了 → 清零移除计数
                // app 重建 AX 树后(微信 4.x 周期性干这事),同一个 wid 会带着
                // 全新的 element 回来 —— 旧句柄已死,raise / 通知订阅都会失效,
                // 必须换新并重挂窗口级通知。
                if !probe.isCgOnly, !CFEqual(existing.axUiElement, probe.axUiElement) {
                    unsubscribeWindowNotifications(existing)
                    existing.axUiElement = probe.axUiElement
                    subscribeWindowNotifications(existing)
                    SwitcherDebugLog.log("refresh AX element wid=\(probe.wid) app=\(app.localizedName ?? "?")")
                }
                if existing.title != resolvedTitle { existing.title = resolvedTitle }
                if existing.isMinimized != probe.isMinimized { existing.isMinimized = probe.isMinimized }
                if existing.isFullscreen != probe.isFullscreen { existing.isFullscreen = probe.isFullscreen }
                if existing.position != probe.position { existing.position = probe.position }
                if existing.size != probe.size { existing.size = probe.size }
                let newSpaces = spaceMap[probe.wid] ?? []
                if existing.spaceIds != newSpaces { existing.spaceIds = newSpaces }
            } else {
                let win = SwitcherWindow(
                    application: app,
                    cgWindowId: probe.wid,
                    axUiElement: probe.axUiElement,
                    title: resolvedTitle,
                    isMinimized: probe.isMinimized,
                    isFullscreen: probe.isFullscreen,
                    spaceIds: spaceMap[probe.wid] ?? [],
                    position: probe.position,
                    size: probe.size,
                    isCgOnly: probe.isCgOnly
                )
                // 初始 MRU 位见 initialFocusOrder:焦点先到的补位、删又加的恢复
                // 原位、前台 app 的第一个窗口排首位,其余排末尾等 focus 通知上调
                win.lastFocusOrder = initialFocusOrder(forNew: probe.wid, pid: pid)
                windows[probe.wid] = win
                // 订阅窗口级 AX 通知(destroy / minimize / title)
                subscribeWindowNotifications(win)
                // 预热抓取 —— 后台立刻抓这个新窗口的缩略图存进 win.thumbnail。
                // Cmd+Tab 召唤时这张图已经就位,用户感觉不到延迟。
                SwitcherThumbnails.shared.warmThumbnail(for: win)
                setChanged = true
            }
        }
        // 移除策略:
        // - 例行扫描:连续两次 miss 才删,防 AX 瞬时漏报。
        // - 明确窗口状态变化:一次 miss 就删,防关闭/最小化后 Cmd+Tab 列表残留。
        // - 整个 app 一个窗口都没扫到、但清单里明明有它的窗口:可疑扫描
        //   (微信 4.x 每隔几秒就抖一次 actualCount=0,一两百毫秒后恢复),
        //   强制降级到例行阈值,不允许一次 miss 就删。
        let missed = windows.values.filter { $0.application.pid == pid && !seenWids.contains($0.cgWindowId) }
        var effectivePolicy = missingWindowPolicy
        if seenWids.isEmpty && !missed.isEmpty && effectivePolicy == .explicitWindowStateChange {
            SwitcherDebugLog.log("  applyProbes pid=\(pid) 空扫描但仍跟踪 \(missed.count) 个窗口 — miss 阈值降级为例行扫描")
            effectivePolicy = .routineScan
        }
        // AX 没列出 ≠ 窗口没了:kAXWindows 只给当前桌面的窗口(macOS 27 实测),目标
        // app 主线程忙时属性读超时,暴力枚举预算内也可能没扫到。这些先问 WindowServer,
        // 还摆着就算本轮看见(2026-12-02:Claude 渲染长会话时读超时,在屏主窗被删,
        // ⌘Tab 里整个 app 消失)。判成非窗口的不问,照走 miss 策略。
        let unlisted = missed.map(\.cgWindowId).filter { !rejectedWids.contains($0) }
        let stillShown: Set<CGWindowID> = unlisted.isEmpty ? [] : Self.windowsStillShown(unlisted)
        let shownSpaces = stillShown.isEmpty ? [:] : SwitcherSpaces.spaces(forWindowIds: Array(stillShown))
        if !stillShown.isEmpty {
            SwitcherDebugLog.log("  applyProbes pid=\(pid) AX 没列出但 WindowServer 还摆着 → 保留 \(stillShown.sorted())")
        }
        for w in missed {
            if stillShown.contains(w.cgWindowId) {
                w.missCount = 0
                // 挪去别的桌面的窗口靠这里更新归属,「只显示当前桌面」过滤才不会错
                if let spaces = shownSpaces[w.cgWindowId], spaces != w.spaceIds { w.spaceIds = spaces }
                continue
            }
            var missState = SwitcherWindowMissState(count: w.missCount)
            if missState.recordMiss(using: effectivePolicy) {
                removeWindow(w, compact: false)
                setChanged = true
            } else {
                w.missCount = missState.count
            }
        }
        if setChanged {
            compactMRUOrdering()
        }
    }

    /// 给单个 SwitcherWindow 订阅窗口级别的 AX 通知。
    private func subscribeWindowNotifications(_ window: SwitcherWindow) {
        // CG 兜底窗口没有真窗口 AX element(axUiElement 只是 app 元素占位),
        // 订不了窗口级通知 —— 直接跳过。生命周期靠 CGWindowList 重扫维护。
        guard !window.isCgOnly else { return }
        guard let observer = window.application.axObserver else { return }
        let subscription = SwitcherAXNotificationSubscription(
            observer: observer,
            element: window.axUiElement,
            notifications: SwitcherWindow.observedNotifications,
            refcon: Unmanaged.passUnretained(self).toOpaque()
        )
        AXCallQueue.shared.submit {
            subscription.register()
        }
    }

    /// 反订阅 —— 窗口移除前按序提交,避免泄漏到 runloop 里。
    private func unsubscribeWindowNotifications(_ window: SwitcherWindow) {
        guard !window.isCgOnly else { return }
        guard let observer = window.application.axObserver else { return }
        let subscription = SwitcherAXNotificationSubscription(
            observer: observer,
            element: window.axUiElement,
            notifications: SwitcherWindow.observedNotifications,
            refcon: nil
        )
        AXCallQueue.shared.submit {
            subscription.unregister()
        }
    }

    /// 找到通知元素对应的被跟踪窗口,在主线程回调(找不到给 nil)。窗口级通知带的就是订阅时
    /// 那个窗口元素,先本地比,比得上当场回调;对不上才问 wid —— 那是一次 RPC,目标 App 忙时
    /// 会一直等,所以放后台问,问完再回主线程。
    private func withWindow(
        matching element: AXUIElement,
        _ body: @escaping @MainActor (SwitcherWindow?) -> Void
    ) {
        if let window = Self.trackedWindow(matching: element, in: windows.values) {
            body(window)
            return
        }
        let elementBox = SwitcherAxRefBox(element: element)
        AXCallQueue.shared.submit { [weak self] in
            let wid = AXClient.windowID(of: elementBox.element)
            Task { @MainActor [weak self] in
                guard let self else { return }
                body(wid.flatMap { self.windows[$0] })
            }
        }
    }

    /// 按 AX 元素本身找被跟踪的窗口。CFEqual 只比元素里的 pid + 元素 id,在本进程内
    /// 完成,不向目标 App 发 RPC;`AXClient.windowID` 则要等目标 App 主线程应答。
    static func trackedWindow(
        matching element: AXUIElement,
        in windows: some Sequence<SwitcherWindow>
    ) -> SwitcherWindow? {
        windows.first { CFEqual($0.axUiElement, element) }
    }

    @discardableResult
    private func removeWindow(_ window: SwitcherWindow, compact: Bool = true) -> Bool {
        guard windows[window.cgWindowId] === window else { return false }
        SwitcherDebugLog.log("removeWindow wid=\(window.cgWindowId) app=\(window.application.localizedName ?? "?") title=\"\(window.title)\" mru=\(window.lastFocusOrder)")
        rememberRemovedOrder(of: window)
        unsubscribeWindowNotifications(window)
        windows.removeValue(forKey: window.cgWindowId)
        if compact {
            compactMRUOrdering()
        }
        return true
    }

    // MARK: - 误删窗口的 MRU 位记忆

    /// 最近被移除窗口的 MRU 位。AX 抖动(扫描瞬时漏窗 / element 重建)导致的
    /// 误删,窗口几百毫秒内就会被扫回来 —— 如果按新窗口排到 MRU 末尾,
    /// "刚聚焦过"的位置就丢了,之后几轮 ⌘Tab 顺序全乱。加回来时命中这份
    /// 记忆就恢复原位。TTL 之外的记录当真关闭处理,不恢复。
    private var recentlyRemovedOrders: [CGWindowID: (order: Int, removedAt: TimeInterval)] = [:]
    private static let removedOrderTTL: TimeInterval = 10

    private func rememberRemovedOrder(of window: SwitcherWindow) {
        let now = CFAbsoluteTimeGetCurrent()
        // 顺手清掉过期记录,字典不会无界增长
        recentlyRemovedOrders = recentlyRemovedOrders.filter { now - $0.value.removedAt <= Self.removedOrderTTL }
        recentlyRemovedOrders[window.cgWindowId] = (window.lastFocusOrder, now)
    }

    /// 焦点先于入列落地的欠账:wid → (pid, 焦点发生时的 MRU 首位, 时间)。
    /// app 刚启动 / 刚开新窗口时,focus 读(一次 AX 调用)几乎总比 sync(枚举 +
    /// 逐窗口读属性)先回来 —— 以前这次提升直接丢掉,窗口永远沉在 MRU 末尾,
    /// ⌘Tab 首选落到别的 app 上(2026-10 App Store 事故,alt-tab #5785 同款)。
    private var pendingFocus: [CGWindowID: (pid: pid_t, anchor: CGWindowID?, at: TimeInterval)] = [:]
    private static let pendingFocusTTL: TimeInterval = 10

    /// 新窗口入列时的初始 MRU 位,优先级:
    ///   1. 焦点先于入列落地的 → 补到焦点发生那一刻的位置。比 2 新鲜:欠账只在
    ///      wid 不在清单时才记,两份都有说明焦点发生在误删之后
    ///   2. 短期内删又加的(AX 抖动误删)→ 恢复原位
    ///   3. 前台 app 的第一个窗口(刚启动 / 窗口全关后新开)→ 首位;焦点通知
    ///      没赶上(观察者还没注册完、熔断期)也不至于沉底
    ///   4. 其余 → 末尾,等真实 focus 通知再上调
    private func initialFocusOrder(forNew wid: CGWindowID, pid: pid_t) -> Int {
        let now = CFAbsoluteTimeGetCurrent()
        let pending = pendingFocus.removeValue(forKey: wid)
        let memory = recentlyRemovedOrders.removeValue(forKey: wid)
        let order: Int
        if let pending, pending.pid == pid, now - pending.at <= Self.pendingFocusTTL {
            // 焦点之后被聚焦过的窗口都已排到 anchor 前面 —— 插在 anchor 现在的
            // 位置上,正好落在它们之后、anchor 之前。anchor 已不在就当最近处理
            order = pending.anchor.flatMap { windows[$0]?.lastFocusOrder } ?? 0
            SwitcherDebugLog.log("index wid=\(wid) 补上入列前丢的焦点提升 → MRU 位 \(order)")
        } else if let memory, now - memory.removedAt <= Self.removedOrderTTL {
            SwitcherDebugLog.log("re-add wid=\(wid) 恢复原 MRU 位 \(memory.order)(短期删又加,判为 AX 抖动误删)")
            order = memory.order
        } else if pid == frontmostPid, !windows.values.contains(where: { $0.application.pid == pid }) {
            SwitcherDebugLog.log("index wid=\(wid) 前台 app 的第一个窗口 → MRU 首位")
            order = 0
        } else {
            return windows.count
        }
        // 给它腾出位置,后面的整体后移一格;compact 随后会压实
        for (_, w) in windows where w.lastFocusOrder >= order {
            w.lastFocusOrder += 1
        }
        return order
    }

    /// 认不出是哪个窗口时退化到整 app 重扫。
    private func updateMinimizedState(for element: AXUIElement, isMinimized: Bool) {
        let elementPid = pidOfElement(element)
        withWindow(matching: element) { [weak self] window in
            guard let self else { return }
            guard let window else {
                if let pid = elementPid ?? self.frontmostPid {
                    self.syncWindowsForApp(pid: pid, missingWindowPolicy: .explicitWindowStateChange)
                }
                return
            }
            window.missCount = 0
            if window.isMinimized != isMinimized {
                window.isMinimized = isMinimized
            }
        }
    }

    /// 删除窗口后,把 lastFocusOrder 压回 [0..<count] 紧凑序列。
    /// 否则会出现 0, 2, 3, ... 这种洞 —— 排序不受影响,但 MRU 数字本身看着奇怪。
    private func compactMRUOrdering() {
        let sorted = windows.values.sorted { $0.lastFocusOrder < $1.lastFocusOrder }
        for (i, w) in sorted.enumerated() {
            w.lastFocusOrder = i
        }
    }

    // MARK: - AX 事件回调

    private static let axObserverCallback: AXObserverCallback = { _, element, notification, refcon in
        guard let refcon else { return }
        let list = Unmanaged<SwitcherWindowList>.fromOpaque(refcon).takeUnretainedValue()
        let type = notification as String
        // notification 在 main runloop 上触发 — 已经在主线程
        list.handleAxNotification(type, element: element)
    }

    /// 取触发通知的 AX element 所属进程 pid。AXObserver 是按 app 装的,element 归属
    /// 哪个 app 是确定的 —— 用它而不是 frontmostPid,后台 app 建/删窗口才不会同步错对象。
    /// `AXUIElementGetPid` 只读 element 内部 token,不向 app 发消息,销毁的 element 也能拿到。
    private func pidOfElement(_ element: AXUIElement) -> pid_t? {
        AXClient.pid(of: element)
    }

    private func handleAxNotification(_ type: String, element: AXUIElement) {
        // 只处理 SwitcherApp.observedNotifications / SwitcherWindow.observedNotifications
        // 里明确订阅的通知,其他都不可能到这。不写 default 分支,免得未来加新订阅
        // 时忘了在这补 case 还以为有兜底。
        switch type {
        // ---- 窗口级别通知 ----
        case kAXWindowMiniaturizedNotification:
            updateMinimizedState(for: element, isMinimized: true)
        case kAXWindowDeminiaturizedNotification:
            updateMinimizedState(for: element, isMinimized: false)
        case kAXUIElementDestroyedNotification:
            // 销毁的 element 可能拿不到 wid(它已经从 CGS 里消失),退化到全量 sync
            let elementPid = pidOfElement(element)
            withWindow(matching: element) { [weak self] window in
                guard let self else { return }
                if let window {
                    self.handleWindowElementDestroyed(window)
                } else if let pid = elementPid ?? self.frontmostPid {
                    self.syncWindowsForApp(pid: pid, missingWindowPolicy: .explicitWindowStateChange)
                }
            }
        case kAXTitleChangedNotification:
            // 标题更新 —— Chrome / Slack / Xcode 改一个 tab 的标题就触发,频率
            // 极高。走轻量路径:只读这一个窗口的 title,不走全量 sync(就不会
            // 触发 100ms 暴力枚举 + 全 app 窗口属性读取)。
            updateTitleForWindow(element)

        // ---- 应用级别通知 ----
        case kAXFocusedWindowChangedNotification, kAXApplicationActivatedNotification:
            // MRU 更新也用事件来源的 pid —— frontmostPid 靠 NSWorkspace 通知更新,
            // AX 激活通知先到时它还是旧 app,拿它去读焦点窗口会把旧窗口再提升
            // 一次,新前台窗口反而漏掉提升。
            if let pid = pidOfElement(element) ?? frontmostPid {
                updateFocusedWindowMRU(pid: pid)
                syncWindowsForApp(pid: pid)
            }
        case kAXApplicationHiddenNotification, kAXApplicationShownNotification:
            refreshAppHiddenStates()
        case kAXWindowCreatedNotification:
            // 新窗口有可能直接开在别的 Space 上(用户从菜单栏新建窗口时常见),
            // 标准 AX 路径只拿当前 Space —— 这种 case 必须叠上暴力枚举才能抓到。
            // 用事件来源 app 的 pid:后台 app 新建窗口也能同步到正确的 app。
            if let pid = pidOfElement(element) ?? frontmostPid {
                syncForCreatedWindow(element, pid: pid)
            }

        default:
            break
        }
    }

    /// 新建的是不是窗口,先在后台问一次尺寸再决定扫不扫。输入法指示气泡(切输入法时
    /// macOS 在光标旁弹的小窗,开在目标 App 进程里,AX 报 AXDialog 84×77)、工具提示
    /// 这类小浮层也发 kAXWindowCreated,applyProbes 反正会按尺寸丢掉它们,却要先付一轮
    /// 全量同步 + 暴力枚举 —— 对目标 App 主线程连发几十毫秒 AX 请求,正撞在它刚新建
    /// 东西的时候(2026-11-04:Chrome 每次新建标签页都因此卡一下)。
    /// 读不到尺寸(超时 / 元素已销毁)照旧扫:宁可多扫一次,不能漏掉真窗口。
    private func syncForCreatedWindow(_ element: AXUIElement, pid: pid_t) {
        let box = SwitcherAxRefBox(element: element)
        // 不用 schedule(key:):同 key 会被后来者顶掉,真窗口和气泡前后脚到时真窗口那次会被吞。
        AXCallQueue.shared.submit { [weak self] in
            let size = AXClient.value(kAXSizeAttribute, of: box.element).flatMap(AXClient.size(from:))
            if let size, !SwitcherWindowDiscriminator.isWindowSized(size) {
                SwitcherDebugLog.log("window created pid=\(pid) size=\(Int(size.width))x\(Int(size.height)) 太小不是窗口 → 不扫")
                return
            }
            Task { @MainActor [weak self] in
                self?.syncWindowsForApp(pid: pid, includeBruteForce: true)
            }
        }
    }

    /// AX element 销毁 ≠ 窗口关闭。微信 4.x 会周期性重建整棵 AX 树:主窗口的
    /// element 被销毁时 CG 窗口(wid)还活得好好的。直接删会把**当前前台窗口**
    /// 踢出清单 —— compact 后别的 app 顶到 index 0,下一次 ⌘Tab 的 index 1 落在
    /// 第三个 app 上,表现为"A↔B 交替切换偶发切到 C"。
    /// 所以先问 WindowServer 这个 wid 是否还在:还在 → 保留条目、触发重扫换上
    /// 新的 AX element(applyProbes 会做 element 替换);真没了 → 照删。
    private func handleWindowElementDestroyed(_ window: SwitcherWindow) {
        guard Self.windowServerKnowsWindow(window.cgWindowId) else {
            removeWindow(window)
            return
        }
        SwitcherDebugLog.log("destroyed AX element wid=\(window.cgWindowId) app=\(window.application.localizedName ?? "?") 仍被 WindowServer 认可 — 保留条目并重扫")
        syncWindowsForApp(pid: window.application.pid, includeBruteForce: true)
        // 上面的重扫若 miss(真关闭,只是撞上了关闭动画期 CGS 还认 wid),
        // miss=1 停在阈值 2 之下,之后可能再没有事件触发扫描 —— 0.8s 后补一次,
        // 把真关闭的窗口 miss 推到阈值删掉。微信 churn 场景 element 会重建回来,
        // 两次扫描都能看到窗口,无害。
        let pid = window.application.pid
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            self?.syncWindowsForApp(pid: pid)
        }
    }

    /// 召唤瞬间与 WindowServer 的权威对账:一次批量 CGS 查询(单 IPC,主线程
    /// 廉价)拿到每个 wid 的存活 + 在屏状态,三件事同步做完:
    ///
    ///   1. CGS 不认识的 wid → 删。窗口真关闭时 AX destroy 常撞上关闭动画
    ///      (那一刻 CGS 还认 wid,destroy 处理走"保留 + 重扫",重扫 miss=1 <
    ///      阈值 2,之后可能再没有事件触发第二次扫描),条目会永远残留。
    ///   2. 在屏的窗口 → 同步清 isInvisible。微信这类"关窗=隐藏"的 app 重开
    ///      窗口后,异步 ghost 探针没落地前第一次召唤会看不到它。
    ///   3. 不在屏、又没有最小化 / Cmd+H / 他 Space 这些合法理由的可疑窗口 →
    ///      再付一次 CGS visible 桶查询,复用 SwitcherGhostDetector 的同一套
    ///      规则同步标 isInvisible。微信关窗只是 orderOut(wid 一直活着,
    ///      AX element 也在),第 1 步的"认不认识"拦不住它,异步探针 500ms
    ///      节流 + 后台跑,首次召唤必残留 —— 这里当场判掉。
    ///
    /// 微信 AX 树重建时 CG wid 一直活着且在屏,不会被误删/误隐 —— 与 churn
    /// 防护一致。常态(没有刚关的窗口)下第 3 步不触发,零额外开销。
    private func reconcileWindowsWithWindowServer(visibleSpaces: Set<CGSSpaceID>) {
        guard !windows.isEmpty else { return }
        let onscreenByWid = Self.windowServerOnscreenStates(Array(windows.keys))
        // 保险丝:批量查询返回空(API 失败 / 编码回归)绝不删 —— 所有被跟踪窗口
        // "同时全部关闭"在召唤瞬间不可能,空结果只能是查询本身坏了。宁可残留,
        // 不能把整张清单清空(2026-07-22 的 NSNumber 编码事故就是这么让切换器
        // 彻底失效的)。
        guard !onscreenByWid.isEmpty else { return }
        let stale = windows.values.filter { onscreenByWid[$0.cgWindowId] == nil }
        if !stale.isEmpty {
            for w in stale {
                SwitcherDebugLog.log("prune wid=\(w.cgWindowId) app=\(w.application.localizedName ?? "?") reason=WindowServer 已不认")
                removeWindow(w, compact: false)
            }
            compactMRUOrdering()
        }
        var suspects: [SwitcherWindow] = []
        for w in windows.values {
            guard let isOnscreen = onscreenByWid[w.cgWindowId] else { continue }
            if isOnscreen {
                // 在屏 = 必定可见,不用等异步探针
                if w.isInvisible {
                    SwitcherDebugLog.log("un-ghost wid=\(w.cgWindowId) app=\(w.application.localizedName ?? "?") reason=已在屏")
                    w.isInvisible = false
                }
            } else if !w.isInvisible, !w.isMinimized, !w.isAppHidden,
                      w.spaceIds.isEmpty || w.spaceIds.contains(where: { visibleSpaces.contains($0) })
            {
                // 不在屏且没有合法理由(最小化 / Cmd+H / 纯他-Space 窗口)——
                // 候选交给 detector 终审。他-Space 窗口在这里就放行,常态下
                // suspects 为空,不付下面那次 visible 桶查询。
                suspects.append(w)
            }
        }
        guard !suspects.isEmpty else { return }
        // 与异步 ghost 探针同一套判定:visible 桶现查,allWids 用上面批量查询
        // 的结果(能进 suspects 的必然被 CGS 认识,规则 1 恒不触发)。
        let probe = WindowVisibilityProbe(
            visibleWids: Set(SwitcherSpaces.windowsInSpaces(SwitcherSpaces.allSpaceIds(), includeInvisible: false)),
            allWids: Set(onscreenByWid.keys)
        )
        for w in suspects {
            let ghost = SwitcherGhostDetector.isInvisible(
                wid: w.cgWindowId,
                isMinimized: w.isMinimized,
                isAppHidden: w.isAppHidden,
                isTabbed: false,
                isFocused: isFocusedWindow(w),
                windowSpaceIds: w.spaceIds,
                visibleSpaceIds: visibleSpaces,
                probe: probe
            )
            if ghost {
                SwitcherDebugLog.log("ghost wid=\(w.cgWindowId) app=\(w.application.localizedName ?? "?") reason=不在屏且无 Space 归属(orderOut 隐藏,召唤时同步判)")
                w.isInvisible = true
            }
        }
    }

    /// 返回 WindowServer 认识的每个 wid 的在屏状态(不在返回里 = CGS 不认识)。
    /// 此前 windowServerKnowsWindow 用 NSNumber 调 API 恒 false,微信 churn 的第一道防护
    /// (destroy 先问 WindowServer)从未真正生效,一直靠 re-add 恢复 MRU 兜底。
    static func windowServerOnscreenStates(_ wids: [CGWindowID]) -> [CGWindowID: Bool] {
        Dictionary(
            WindowSnapshot.windows(wids).map { ($0.id, $0.isOnscreen) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// AX 没列出、WindowServer 却还摆着的窗口。别的桌面上的窗口 CG 不算在屏,要看
    /// CGS 可见桶。与召唤对账同级的几次 IPC,主线程实测 < 0.1ms。
    static func windowsStillShown(_ wids: [CGWindowID]) -> Set<CGWindowID> {
        let visible = SwitcherSpaces.visibleSpaceIds()
        let otherSpaces = SwitcherSpaces.allSpaceIds().filter { !visible.contains($0) }
        return stillShown(
            wids,
            windowServer: WindowSnapshot.windows(wids),
            shownOnOtherSpaces: Set(SwitcherSpaces.windowsInSpaces(otherSpaces, includeInvisible: false))
        )
    }

    /// windowsStillShown 的判定:当前桌面在屏且不透明,或在别的桌面的可见桶里。
    /// orderOut 藏起来的(微信关窗)、alpha=0 的浮层、已关闭的都不算。
    nonisolated static func stillShown(
        _ wids: [CGWindowID],
        windowServer: [WindowInfo],
        shownOnOtherSpaces: Set<CGWindowID>
    ) -> Set<CGWindowID> {
        let onscreen = windowServer.filter { $0.isOnscreen && $0.alpha > 0 }.map(\.id)
        return Set(wids).intersection(shownOnOtherSpaces.union(onscreen))
    }

    /// WindowServer 认识的 wid 集合 —— windowServerOnscreenStates 的键集。
    static func windowServerKnownWids(_ wids: [CGWindowID]) -> Set<CGWindowID> {
        Set(windowServerOnscreenStates(wids).keys)
    }

    /// WindowServer 是否还认识这个 wid。只有真正关闭的窗口才会消失。
    private static func windowServerKnowsWindow(_ wid: CGWindowID) -> Bool {
        !windowServerKnownWids([wid]).isEmpty
    }

    /// kAXTitleChangedNotification 专用的轻量更新路径。
    /// 后台只对单个 AXUIElement 读 title,完了主线程写回。
    /// 跟 syncWindowsForApp 比省掉了:全量窗口枚举、N 个 multiAttributes 读、
    /// brute force 100ms。
    ///
    /// 认窗口不能在主线程问 wid:`_AXUIElementGetWindow` 是到目标 App 的 RPC,标题恰恰在
    /// 它最忙时变(Chrome 新建标签页那一下要等 40~50ms,一次新建两三次,主线程累计
    /// 卡 100ms 以上,2026-11-04 实测)。通知带的就是订阅时的窗口元素,本地 CFEqual 即可;
    /// 对不上(App 重建了 AX 树之类)才去后台问 wid。
    private func updateTitleForWindow(_ element: AXUIElement) {
        if let existing = Self.trackedWindow(matching: element, in: windows.values) {
            scheduleTitleRead(element, for: existing)
            return
        }
        let elementBox = SwitcherAxRefBox(element: element)
        AXCallQueue.shared.submit { [weak self] in
            guard let wid = AXClient.windowID(of: elementBox.element) else { return }
            Task { @MainActor [weak self] in
                guard let self, let existing = self.windows[wid] else { return }
                self.scheduleTitleRead(elementBox.element, for: existing)
            }
        }
    }

    private func scheduleTitleRead(_ element: AXUIElement, for existing: SwitcherWindow) {
        let wid = existing.cgWindowId
        let appLocalizedName = existing.application.localizedName
        let elementBox = SwitcherAxRefBox(element: element)
        AXCallQueue.shared.schedule("title-\(wid)") { [weak self] in
            let axTitle = AXClient.string(kAXTitleAttribute, of: elementBox.element)
            let cgTitle = SwitcherAxRead.cgTitle(for: wid)
            let resolved = SwitcherAxRead.bestEffortTitle(
                axTitle: axTitle,
                cgTitle: cgTitle,
                appLocalizedName: appLocalizedName
            )
            Task { @MainActor [weak self] in
                guard let self, let w = self.windows[wid], w === existing else { return }
                if w.title != resolved { w.title = resolved }
            }
        }
    }

    private func updateFocusedWindowMRU(pid: pid_t) {
        guard let app = apps[pid] else { return }
        let axBox = SwitcherAxRefBox(element: app.axUiElement)
        AXCallQueue.shared.schedule("focus-\(pid)") { [weak self] in
            let wid = AXClient.element(kAXFocusedWindowAttribute, of: axBox.element).flatMap(AXClient.windowID(of:))
            Task { @MainActor [weak self, wid] in
                self?.applyFocusedWindow(wid, pid: pid)
            }
        }
    }

    /// 焦点读数落地。以前只有"wid 已入列"这一条路,另外两种情况提升直接丢掉:
    ///   - wid 还没入列 → 记欠账,入列时由 initialFocusOrder 补位。顺手再排一次
    ///     sync:正在跑的那轮可能在窗口出现前就枚举完了
    ///   - 读不到焦点窗口(没有 AX 服务 / 零 AX 窗口 / CG 兜底的 app)→ 它若真
    ///     是前台就按 app 粒度提升,否则点击切过去的这类 app 永远沉在后面
    private func applyFocusedWindow(_ wid: CGWindowID?, pid: pid_t) {
        if let wid {
            if windows[wid] != nil {
                promoteToMostRecent(wid: wid)
                return
            }
            let now = CFAbsoluteTimeGetCurrent()
            pendingFocus = pendingFocus.filter { now - $0.value.at <= Self.pendingFocusTTL }
            let anchor = windows.values.min(by: { $0.lastFocusOrder < $1.lastFocusOrder })?.cgWindowId
            pendingFocus[wid] = (pid, anchor, now)
            SwitcherDebugLog.log("focus before index wid=\(wid) pid=\(pid) — 记欠账,入列时补位")
            syncWindowsForApp(pid: pid)
        } else if pid == NSWorkspace.shared.frontmostApplication?.processIdentifier {
            promoteAppToTop(pid: pid, reason: "focus unreadable")
        }
    }

    private func promoteToMostRecent(wid: CGWindowID) {
        guard let promoted = windows[wid] else { return }
        if promoted.lastFocusOrder == 0 { return }
        let oldOrder = promoted.lastFocusOrder
        for (_, w) in windows where w.lastFocusOrder < oldOrder {
            w.lastFocusOrder += 1
        }
        promoted.lastFocusOrder = 0
        // 焦点窗口刚活跃过,内容大概率变了 —— 重新预热它的缩略图
        // (背景优先级,不抢 UI 主线程)
        SwitcherThumbnails.shared.warmThumbnail(for: promoted)
    }

    /// 切换器**确认切换**到某窗口时由 Controller 同步调用 —— 立刻把它顶到 MRU
    /// 最前并更新 frontmostPid,**不等**异步的 AX activate 通知。
    ///
    /// 为什么必须同步:`SwitcherFocus.raise` 只做 SLPS/AX 抬窗,MRU 重排全靠
    /// 异步 `kAXApplicationActivatedNotification` → `updateFocusedWindowMRU`
    /// (还依赖 `frontmostPid` 这条 NSWorkspace 通知,两条通知谁先到是竞态的)。
    /// 快速连切时,下一次 trigger 的 snapshot 往往在通知到达前就取了,MRU 还是
    /// 旧序 —— 刚切到的窗口仍排在 index 1,于是 `initialSelection = 1` 又选中它,
    /// 表现为"切了等于没切,总停在当前 app"。这里乐观地先把 MRU 改对。
    /// 万一 raise 实际失败,后续真实的 activate 通知会再纠正,可自愈。
    func promoteForConfirmedSwitch(window: SwitcherWindow) {
        frontmostPid = window.application.pid
        promoteToMostRecent(wid: window.cgWindowId)
    }

    /// 召唤切换器前的同步校正 —— 以 NSWorkspace 的前台 app 为权威。
    ///
    /// 鼠标点击 / Dock 切换焦点后,MRU 提升要走"AX 通知 → AXCallQueue 后台读
    /// 焦点窗口 → 回主线程"的异步链,共享队列被无响应 app 的扫描头阻塞时能拖
    /// 到秒级。这个窗口内快速触发切换器,快照 index 0 还是上一个前台窗口、
    /// index 1 是当前窗口,initialSelection=1 选中的就是"你正在用的窗口",
    /// 确认后表现为"切了等于没切"。这里同步把真实前台 app 最靠前的窗口顶到
    /// MRU 首位;app 内部哪个窗口才是焦点,随后由异步链自愈(同 app 内的
    /// 相对序不影响 initialSelection 落在下一个 app 上)。
    func reconcileFrontmostWithSystem() {
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        frontmostPid = front.processIdentifier
        promoteAppToTop(pid: front.processIdentifier, reason: "reconcile front")
    }

    /// 把 pid 最靠前的窗口顶到 MRU 首位 —— 仅当首位还不是这个 app 的窗口;
    /// app 内部的相对序不动(那归窗口级焦点通知管)。
    private func promoteAppToTop(pid: pid_t, reason: String) {
        guard let top = windows.values.min(by: { $0.lastFocusOrder < $1.lastFocusOrder }),
              top.application.pid != pid,
              let candidate = windows.values
                  .filter({ $0.application.pid == pid })
                  .min(by: { $0.lastFocusOrder < $1.lastFocusOrder })
        else { return }
        SwitcherDebugLog.log("\(reason) pid=\(pid) app=\(candidate.application.localizedName ?? "?") promote wid=\(candidate.cgWindowId) (MRU top was \(top.application.localizedName ?? "?"))")
        promoteToMostRecent(wid: candidate.cgWindowId)
    }

    private func refreshAppHiddenStates() {
        for (_, app) in apps {
            app.isHidden = app.runningApplication.isHidden
        }
    }

    // MARK: - 快照(给 UI 用)

    /// 应用完整 SwitcherPreferences 的快照 —— 过滤 + 排序一站式完成。
    /// Controller 真正调的就是这个版本。
    ///
    /// `panelScreen`:切换器面板即将弹出的屏幕。仅当 `screensToShow == .onlySwitcherScreen`
    /// 时用到 —— 过滤出在这个屏幕上的窗口。Controller 调用前算好传进来。
    func snapshot(applying prefs: SwitcherPreferences, panelScreen: NSScreen? = nil) -> [SwitcherWindow] {
        let visibleSpaces = SwitcherSpaces.visibleSpaceIds()
        reconcileWindowsWithWindowServer(visibleSpaces: visibleSpaces)
        runGhostProbeIfDue()
        let frontPid = frontmostPid
        var currentOnScreenWindowIds: Set<CGWindowID>?

        func isCurrentlyOnScreen(_ wid: CGWindowID) -> Bool {
            if currentOnScreenWindowIds == nil {
                currentOnScreenWindowIds = Self.currentOnScreenWindowIds()
            }
            return currentOnScreenWindowIds?.contains(wid) ?? false
        }

        let filtered = windows.values.filter { w in
            let traceWin = SwitcherDebugLog.shouldTrace(
                bundleIdentifier: w.application.bundleIdentifier,
                appName: w.application.localizedName
            )
            // ghost 永远不显示
            if w.isInvisible {
                if traceWin { SwitcherDebugLog.log("snapshot DROP wid=\(w.cgWindowId) title=\"\(w.title)\" reason=isInvisible") }
                return false
            }
            // 部分 App 会留下 AX 能枚举到、但 WindowServer 已不再认为可见的
            // 合成标题窗口。选中它会把透明/空白壳激活出来,所以在快照时再查一次。
            if AppQuirks.hidesSyntheticSwitcherWindows(
                bundleIdentifier: w.application.bundleIdentifier,
                appName: w.application.localizedName
            ),
               AppQuirks.isSyntheticSwitcherWindowTitle(w.title, appName: w.application.localizedName),
               !w.isMinimized,
               !isCurrentlyOnScreen(w.cgWindowId)
            {
                if traceWin { SwitcherDebugLog.log("snapshot DROP wid=\(w.cgWindowId) title=\"\(w.title)\" reason=syntheticOffscreen") }
                return false
            }
            if traceWin {
                let posStr = w.position.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "-"
                let sizeStr = w.size.map { "\(Int($0.width))x\(Int($0.height))" } ?? "-"
                let onScreen = isCurrentlyOnScreen(w.cgWindowId)
                let isSynthetic = AppQuirks.isSyntheticSwitcherWindowTitle(w.title, appName: w.application.localizedName)
                SwitcherDebugLog.log("snapshot KEEP-candidate wid=\(w.cgWindowId) title=\"\(w.title)\" pos=\(posStr) size=\(sizeStr) minimized=\(w.isMinimized) fullscreen=\(w.isFullscreen) onScreen=\(onScreen) isSyntheticTitle=\(isSynthetic) spaces=\(w.spaceIds)")
            }
            // 隐藏 app
            if prefs.hiddenWindows == .hide && w.isAppHidden { return false }
            // 最小化
            if prefs.minimizedWindows == .hide && w.isMinimized { return false }
            // 全屏
            if prefs.fullscreenWindows == .hide && w.isFullscreen { return false }
            // 应用范围(前台/非前台)
            switch prefs.appsToShow {
            case .all: break
            case .onlyActive:
                if w.application.pid != frontPid { return false }
            case .onlyNonActive:
                if w.application.pid == frontPid { return false }
            }
            // Space 范围
            switch prefs.spacesToShow {
            case .all: break
            case .visible:
                if w.spaceIds.allSatisfy({ !visibleSpaces.contains($0) }) { return false }
            case .nonVisible:
                if w.spaceIds.contains(where: { visibleSpaces.contains($0) }) { return false }
            }
            // 屏幕范围
            switch prefs.screensToShow {
            case .all: break
            case .onlySwitcherScreen:
                if let panelScreen, !w.isOnScreen(panelScreen) { return false }
            }
            return true
        }

        // 主排序后做 showAtEnd 分桶 —— hide 已经在 filter 里剔除,这里只需把
        // showAtEnd 状态的窗口推到末尾(在它们自己的 sort 顺序内保持)。
        let sorted = Self.sort(Array(filtered), by: prefs.sortBy)
        let partitioned = Self.partitionShowAtEnd(sorted, prefs: prefs)
        let collapsed = Self.collapsePerApp(partitioned, mode: prefs.groupBy)
        return Self.dropCurrent(collapsed, sortBy: prefs.sortBy, frontPid: frontPid)
    }

    /// 把"你正在用的这个"从候选里去掉 —— 候选框只列**能切过去的目标**,第一格
    /// 就是最近用过的上一个 app。
    ///
    /// ⌘Tab 永远不会切到自己,留着那一格只会让人在列表里找不到目标(先是压在
    /// 末尾看不见,挪到首位又占着最该给上一个 app 的位置)。想留在原地按 Esc。
    ///
    /// 两种分组都只需去掉首位,因为 collapsePerApp 已经跑在前面:
    ///   - perApp:前台 app 只剩一个代表条目,且必在首位 → 整个 app 从候选消失
    ///   - perWindow:首位是 MRU=0 的当前聚焦窗口 → 只去掉它,同 app 的其他窗口
    ///     仍然是合法目标(appsToShow=.onlyActive 的 app 内切窗口正靠这个)
    ///
    /// 只对 recentlyFocused 生效 —— 字母序/Space 序没有"首位=当前"的语义。
    /// 首位不是前台 app 时(onlyNonActive 等过滤已把它剔了)不动。只剩一个窗口
    /// 时也不动:宁可显示一格"自己",也不给用户一个空面板 + beep。
    private static func dropCurrent(
        _ windows: [SwitcherWindow],
        sortBy: SwitcherSortOrder,
        frontPid: pid_t?
    ) -> [SwitcherWindow] {
        guard sortBy == .recentlyFocused, windows.count > 1,
              let current = windows.first,
              current.application.pid == frontPid
        else { return windows }
        return Array(windows.dropFirst())
    }

    /// perApp 模式:每个 app 在结果里只保留第一个出现的窗口(也就是排序后
    /// 该 app 最靠前的那个)。perWindow 模式原样返回。
    /// 选中后激活那个代表窗口,macOS 自然会带出整个 app。
    private static func collapsePerApp(_ windows: [SwitcherWindow], mode: SwitcherGroupingMode) -> [SwitcherWindow] {
        guard mode == .perApp else { return windows }
        var seen = Set<pid_t>()
        var result: [SwitcherWindow] = []
        result.reserveCapacity(windows.count)
        for w in windows where seen.insert(w.application.pid).inserted {
            result.append(w)
        }
        return result
    }

    private static func currentOnScreenWindowIds() -> Set<CGWindowID> {
        Set(WindowSnapshot.onScreen().windows.map(\.id))
    }

    /// showAtEnd 三档实现:任何匹配 showAtEnd 条件的窗口移到列表末尾。
    /// 多个类型同时配 showAtEnd 时,共用一个"末尾桶",顺序仍按 sortBy 维持。
    private static func partitionShowAtEnd(_ windows: [SwitcherWindow], prefs: SwitcherPreferences) -> [SwitcherWindow] {
        func atEnd(_ w: SwitcherWindow) -> Bool {
            if prefs.minimizedWindows == .showAtEnd && w.isMinimized { return true }
            if prefs.hiddenWindows == .showAtEnd && w.isAppHidden { return true }
            if prefs.fullscreenWindows == .showAtEnd && w.isFullscreen { return true }
            // windowlessApps 目前没有对应的窗口类型
            return false
        }
        var normal: [SwitcherWindow] = []
        var ending: [SwitcherWindow] = []
        for w in windows {
            if atEnd(w) { ending.append(w) } else { normal.append(w) }
        }
        return normal + ending
    }

    /// 根据 sort order 排序。lastFocusOrder 是 tie-breaker。
    private static func sort(_ windows: [SwitcherWindow], by order: SwitcherSortOrder) -> [SwitcherWindow] {
        switch order {
        case .recentlyFocused:
            return windows.sorted { $0.lastFocusOrder < $1.lastFocusOrder }
        case .recentlyCreated:
            // SwitcherWindow 没有 creationOrder 字段,用 wid 倒序代替
            // (wid 单调递增,新窗口 wid 大)
            return windows.sorted { $0.cgWindowId > $1.cgWindowId }
        case .alphabetical:
            return windows.sorted { a, b in
                let an = a.application.localizedName ?? ""
                let bn = b.application.localizedName ?? ""
                let c = an.localizedStandardCompare(bn)
                if c != .orderedSame { return c == .orderedAscending }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
        case .bySpace:
            return windows.sorted { a, b in
                let aSpace = a.spaceIds.first ?? CGSSpaceID.max
                let bSpace = b.spaceIds.first ?? CGSSpaceID.max
                if aSpace != bSpace { return aSpace < bSpace }
                return a.lastFocusOrder < b.lastFocusOrder
            }
        }
    }

    /// 不看节流立刻派发一次探针。snapshot 路径用 runGhostProbeIfDue 包了 500ms 节流。
    private func runGhostProbeNow() {
        guard !ghostProbeInFlight else { return }
        ghostProbeInFlight = true
        let snapshotWindows = Array(windows.values)
        // ghost probe 走的是 CGS API(SwitcherSpaces),不是 AX,跟 AXCallQueue
        // 的串行锁没冲突。放进 detached task,不要白白堵 AX 队列后面的 title /
        // sync 工作。in-flight 旗子已经保证不会并发多个 probe。
        Task.detached(priority: .userInitiated) { [weak self] in
            let allSpaces = SwitcherSpaces.allSpaceIds()
            let visibleSpaces = SwitcherSpaces.visibleSpaceIds()
            let probe = SwitcherGhostDetector.probe(across: allSpaces)
            await MainActor.run { [weak self] in
                self?.applyGhostProbe(probe, visibleSpaces: visibleSpaces, against: snapshotWindows)
            }
        }
    }

    private func applyGhostProbe(_ probe: WindowVisibilityProbe, visibleSpaces: Set<CGSSpaceID>, against snapshotWindows: [SwitcherWindow]) {
        // probe 真正回来才记时间戳 —— 节流以"上次完成"为锚,卡死的 probe 不会
        // 让我们一直派新的。
        lastGhostProbeTime = CFAbsoluteTimeGetCurrent()
        ghostProbeInFlight = false
        for w in snapshotWindows {
            guard windows[w.cgWindowId] === w else { continue }
            let newValue = SwitcherGhostDetector.isInvisible(
                wid: w.cgWindowId,
                isMinimized: w.isMinimized,
                isAppHidden: w.isAppHidden,
                isTabbed: false,
                isFocused: isFocusedWindow(w),
                windowSpaceIds: w.spaceIds,
                visibleSpaceIds: visibleSpaces,
                probe: probe
            )
            if w.isInvisible != newValue {
                w.isInvisible = newValue
            }
        }
    }

    /// 把缩略图缓存压到 top-keep 个 MRU 窗口以内。session 结束 N 分钟后由
    /// controller 调,避免 500+ 窗口场景下 thumbnail 永久驻留把内存撑到 100MB+。
    /// 被裁掉的窗口下次进入 switcher 时,SwitcherThumbnails 会重新抓。
    func trimThumbnails(keepTop: Int) {
        let ranked = windows.values.sorted { $0.lastFocusOrder < $1.lastFocusOrder }
        guard ranked.count > keepTop else { return }
        for w in ranked.dropFirst(keepTop) where w.thumbnail != nil {
            w.setThumbnail(nil)
        }
    }

    /// 这个窗口是不是用户此刻正看着的那个:全局 MRU 第一名 + 它的 app 在前台。
    /// 只喂给 ghost 判定的第 5 步 —— Electron app 从 Dock 唤回后 CGS 的
    /// invisible 标记要滞后好几秒,这几秒里不能把用户眼前的窗口判成 ghost。
    /// 纯内存判断,不付 IPC。
    private func isFocusedWindow(_ w: SwitcherWindow) -> Bool {
        w.lastFocusOrder == 0 && w.application.pid == frontmostPid
    }

    private func runGhostProbeIfDue() {
        guard !ghostProbeInFlight else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastGhostProbeTime > 0.5 else { return }
        runGhostProbeNow()
    }
}
