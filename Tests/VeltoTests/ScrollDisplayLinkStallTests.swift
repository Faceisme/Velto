import AppKit
import Synchronization
import Testing

@testable import Velto

/// 2026-12-15:开机时只有系统给的虚拟屏,Velto 的平滑滚动 displayLink 绑在它上面;
/// 外接屏接回来、虚拟屏被关,link 再也不回调,可 `submit` 还在吞每个滚轮事件,滚轮全失灵到重启。
///
/// 测试里的 link 装在主线程 runloop 上,测试体同步执行期间不会回调,正好就是一个
/// "在、但不出帧"的 link。`processing(dt:)` 手动调用就是它出了一帧。
@Suite("平滑滚动 displayLink 停摆")
@MainActor
struct ScrollDisplayLinkStallTests {
  private final class Clock: @unchecked Sendable {
    var now: CFTimeInterval = 100
  }

  private func wheel(_ lines: Int32 = -1) throws -> CGEvent {
    let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line,
      wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0))
    event.flags = []
    event.location = CGPoint(x: 100, y: 100)
    event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
    return event
  }

  private func makeAnimator(clock: Clock, link: Bool = true) throws -> MouseSmoothScrollAnimator {
    let animator = MouseSmoothScrollAnimator()
    animator.clock = { clock.now }
    let displayLink = link ? try #require(animator.makeDisplayLink()?.link) : nil
    animator.attach(runLoop: CFRunLoopGetCurrent(), thread: Thread.current, displayLink: displayLink)
    return animator
  }

  private func submit(_ animator: MouseSmoothScrollAnimator, _ event: CGEvent) -> Bool {
    var profile = MouseScrollProfile.defaults
    profile.simulateTrackpad = false
    return animator.submit(event: event, debugID: 0, profile: profile, y: -40, x: 0, speedMultiplier: 1)
  }

  @Test("link 不出帧时放行滚轮,出一帧后恢复平滑,攒下的位移不补发")
  func passesThroughWhileDisplayLinkIsSilent() throws {
    let clock = Clock()
    let animator = try makeAnimator(clock: clock)
    defer { animator.detach() }
    let rebuilds = Mutex(0)
    animator.onDisplayLinkRebuildNeeded = { rebuilds.withLock { $0 += 1 } }
    // 只数有位移的帧:接管时会先发一个 0 位移的 trackingBegin 相位事件。
    var posted = 0
    animator.eventPoster = { event, _ in
      if event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1) != 0 { posted += 1 }
    }
    let event = try wheel()

    #expect(submit(animator, event), "link 刚启动,先接管")
    clock.now += 0.1
    #expect(submit(animator, event), "还没到停摆阈值")
    clock.now += 0.3
    #expect(!submit(animator, event), "0.4 秒一帧没有:停摆,原事件放行")
    #expect(rebuilds.withLock { $0 } == 1)
    clock.now += 0.2
    #expect(!submit(animator, event), "没出帧前一直放行")
    #expect(rebuilds.withLock { $0 } == 1, "一秒内只请求一次重建")
    clock.now += 1.0
    #expect(!submit(animator, event))
    #expect(rebuilds.withLock { $0 } == 2)

    // link 恢复,出了一帧:不补发停摆前攒下的位移,下一个滚轮重新接管。
    animator.processing(dt: 1.0 / 120)
    #expect(posted == 0)
    clock.now += 0.05
    #expect(submit(animator, event))
    for _ in 0..<30 { animator.processing(dt: 1.0 / 120) }
    #expect(posted > 0, "恢复后照常平滑滚动")
  }

  @Test("link 正常出帧时不误判停摆")
  func keepsSmoothScrollingWhileFramesArrive() throws {
    let clock = Clock()
    let animator = try makeAnimator(clock: clock)
    defer { animator.detach() }
    let rebuilds = Mutex(0)
    animator.onDisplayLinkRebuildNeeded = { rebuilds.withLock { $0 += 1 } }
    animator.eventPoster = { _, _ in }
    let event = try wheel()

    #expect(submit(animator, event))
    for _ in 0..<10 {
      clock.now += 0.2
      animator.processing(dt: 1.0 / 120)
      #expect(submit(animator, event))
    }
    #expect(rebuilds.withLock { $0 } == 0)
  }

  @Test("换上新 link 后,它出一帧就恢复接管")
  func recoversAfterDisplayLinkReplacement() throws {
    let clock = Clock()
    let animator = try makeAnimator(clock: clock)
    defer { animator.detach() }
    animator.eventPoster = { _, _ in }
    let event = try wheel()

    #expect(submit(animator, event))
    clock.now += 0.5
    #expect(!submit(animator, event))

    animator.replaceDisplayLink(try #require(animator.makeDisplayLink()?.link), reason: "test")
    clock.now += 0.1
    #expect(!submit(animator, event), "新 link 还没出帧,继续放行")
    animator.processing(dt: 1.0 / 120)
    clock.now += 0.01
    #expect(submit(animator, event))
  }

  @Test("没有 link 时放行,并按节流请求重建")
  func passesThroughWithoutDisplayLink() throws {
    let clock = Clock()
    let animator = try makeAnimator(clock: clock, link: false)
    defer { animator.detach() }
    let rebuilds = Mutex(0)
    animator.onDisplayLinkRebuildNeeded = { rebuilds.withLock { $0 += 1 } }
    var posted = 0
    animator.eventPoster = { _, _ in posted += 1 }
    let event = try wheel()

    #expect(!submit(animator, event))
    clock.now += 0.5
    #expect(!submit(animator, event))
    #expect(rebuilds.withLock { $0 } == 1)
    clock.now += 1.0
    #expect(!submit(animator, event))
    #expect(rebuilds.withLock { $0 } == 2)
    #expect(posted == 0, "放行的事件不能再合成一份,否则滚两次")
  }

  /// 用户看到的就是这一层:滚轮事件要么被平滑接管,要么原样(翻转后)放行,不能被吞掉。
  @Test("停摆时滚轮事件不被吞,方向翻转照常生效")
  func controllerDoesNotSwallowWheelWhenDisplayLinkIsSilent() throws {
    let clock = Clock()
    var preferences = MouseControlPreferences.defaults
    preferences.enabled = true
    preferences.scroll.smooth = true
    preferences.scroll.smoothVertical = true
    preferences.scroll.reverse = true
    preferences.scroll.reverseVertical = true
    preferences.appRules = []
    let mouse = MouseControlController()
    mouse.updatePreferences(preferences)
    mouse.animator.clock = { clock.now }
    mouse.attachScrollRunLoop(CFRunLoopGetCurrent(), thread: Thread.current,
                              displayLink: try #require(mouse.makeScrollDisplayLink()?.link))
    defer { mouse.detachScrollRunLoop() }
    mouse.animator.eventPoster = { _, _ in }

    #expect(mouse.handleScrollWheel(event: try wheel(-1)))
    clock.now += 0.5
    let passed = try wheel(-1)
    #expect(!mouse.handleScrollWheel(event: passed))
    #expect(passed.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 1)
  }

  @Test("displayLink 绑的屏不在线才重建")
  func rebuildDecision() {
    #expect(ScrollDisplayLinkHealth.needsRebuild(boundDisplayID: 4, onlineDisplayIDs: [2]))
    #expect(!ScrollDisplayLinkHealth.needsRebuild(boundDisplayID: 2, onlineDisplayIDs: [2, 3]))
    #expect(ScrollDisplayLinkHealth.needsRebuild(boundDisplayID: nil, onlineDisplayIDs: [2]))
    #expect(!ScrollDisplayLinkHealth.needsRebuild(boundDisplayID: nil, onlineDisplayIDs: []))
  }
}
