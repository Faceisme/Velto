import Carbon
import Foundation
import Synchronization
import Testing

@testable import Velto

/// 直接激活的发送逻辑。不碰系统:焦点、发送、等待都用替身,不会真的切输入法。
@Suite("输入法直接激活")
struct InputSourceDirectActivationTests {
  private typealias Direct = InputSourceDirectActivation
  private let app: pid_t = 501
  private let otherApp: pid_t = 777

  /// 按顺序给出每次查询的焦点进程和发送结果,用完后重复最后一个。
  private final class Script: Sendable {
    private let focus: Mutex<[pid_t?]>
    private let replies: Mutex<[Result<Void, Direct.Failure>]>
    let sentTo = Mutex<[pid_t]>([])
    let waits = Mutex(0)

    init(focus: [pid_t?], replies: [Result<Void, Direct.Failure>] = [.success(())]) {
      self.focus = Mutex(focus)
      self.replies = Mutex(replies)
    }

    private static func next<T>(_ list: inout [T]) -> T { list.count > 1 ? list.removeFirst() : list[0] }

    func transport(onWait: @escaping @Sendable () -> Void = {}) -> Direct.Transport {
      Direct.Transport(
        focusedPID: { self.focus.withLock { Self.next(&$0) } },
        send: { _, pid in
          self.sentTo.withLock { $0.append(pid) }
          return self.replies.withLock { Self.next(&$0) }
        },
        wait: { _ in
          self.waits.withLock { $0 += 1 }
          onWait()
        })
    }
  }

  private func run(_ script: Script, ticket: Direct.Ticket = .init()) -> Result<Void, Direct.Failure> {
    Direct.run(Data(), pid: app, ticket: ticket, transport: script.transport())
  }

  @Test("焦点就在目标 App:发一次就成,不等待")
  func sendsOnce() {
    let script = Script(focus: [app])
    #expect(run(script) == .success(()))
    #expect(script.sentTo.withLock { $0 } == [app])
    #expect(script.waits.withLock { $0 } == 0)
  }

  @Test("焦点还在旧 App 上:等它过来再发,绝不发给旧 App")
  func waitsForFocus() {
    let script = Script(focus: [otherApp, nil, app])
    #expect(run(script) == .success(()))
    #expect(script.sentTo.withLock { $0 } == [app])
    #expect(script.waits.withLock { $0 } == 2)
  }

  @Test("焦点一直在别处:一条都不发")
  func neverSendsElsewhere() {
    let script = Script(focus: [otherApp])
    #expect(run(script) == .failure(.focusElsewhere))
    #expect(script.sentTo.withLock { $0 }.isEmpty)
    #expect(script.waits.withLock { $0 } == Direct.maxAttempts - 1)
  }

  @Test("App 刚激活时端口没就绪或拒绝:重试")
  func retriesTransientFailures() {
    let script = Script(focus: [app], replies: [.failure(.noPort), .failure(.rejected(-1)), .success(())])
    #expect(run(script) == .success(()))
    #expect(script.sentTo.withLock { $0.count } == 3)
  }

  /// 请求可能已经送到,重发会让 App 激活两次。
  @Test("等回复超时:不重发,也不该再用 TIS 补")
  func doesNotRetryReceiveTimeout() {
    let timeout = Direct.Failure.transport(kCFMessagePortReceiveTimeout)
    let script = Script(focus: [app], replies: [.failure(timeout)])
    #expect(run(script) == .failure(timeout))
    #expect(script.sentTo.withLock { $0.count } == 1)
    #expect(timeout.mayStillLand)
    #expect(!Direct.Failure.transport(kCFMessagePortSendTimeout).mayStillLand)
    #expect(!Direct.Failure.focusElsewhere.mayStillLand)
  }

  @Test("等待期间切走了:不再发送")
  func cancelStopsRetrying() {
    let script = Script(focus: [otherApp, app])
    let ticket = Direct.Ticket()
    let result = Direct.run(Data(), pid: app, ticket: ticket, transport: script.transport { ticket.cancel() })
    #expect(result == .failure(.cancelled))
    #expect(script.sentTo.withLock { $0 }.isEmpty)
  }

  @Test("解析回复")
  func parsesReply() throws {
    func reply(_ value: [String: Any]) throws -> Data {
      try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }
    #expect(Direct.parseReply(try reply(["tsmInputModeReplyToServerErrorKey": 0])) == .success(()))
    #expect(Direct.parseReply(try reply(["tsmInputModeReplyToServerErrorKey": -50])) == .failure(.rejected(-50)))
    #expect(Direct.parseReply(try reply(["other": 0])) == .failure(.malformedReply))
    #expect(Direct.parseReply(Data("x".utf8)) == .failure(.malformedReply))
    #expect(Direct.parseReply(nil) == .failure(.malformedReply))
  }

  /// 系统升级后这条先红,就知道私有接口没了。
  @Test("当前系统上私有接口齐全,能打包请求")
  @MainActor
  func privateAPIsArePresent() throws {
    #expect(Direct.isAvailable)
    let source = try #require(TISCopyCurrentKeyboardInputSource()?.takeRetainedValue())
    let data = try #require(Direct.requestData(for: source))
    let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    #expect(plist?["tsmInputSourceSelectedInpSrcKey"] != nil)
  }

  @Test("默认不启用,旧配置读进来也不变")
  func offByDefault() throws {
    let fresh = InputSourceSwitchPreferences.defaults
    #expect(!fresh.cjkFixEnabled)
    #expect(fresh.cjkFixStrategy == .previousInputSourceShortcut)
    let old = Data(#"{"enabled":true,"cjkFixEnabled":false,"cjkFixStrategy":"previousInputSourceShortcut"}"#.utf8)
    let decoded = try JSONDecoder().decode(InputSourceSwitchPreferences.self, from: old)
    #expect(!decoded.cjkFixEnabled)
    #expect(decoded.cjkFixStrategy == .previousInputSourceShortcut)
  }
}

extension Result where Success == Void, Failure == InputSourceDirectActivation.Failure {
  fileprivate static func == (lhs: Self, rhs: Self) -> Bool {
    switch (lhs, rhs) {
    case (.success, .success): true
    case (.failure(let l), .failure(let r)): l == r
    default: false
    }
  }
}
