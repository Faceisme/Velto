import Carbon
import Foundation
import Synchronization

// The TSM message protocol is adapted from harukawu/MacIMEKit.
// Attribution and MIT license: Resources/ThirdPartyNotices/MacIMEKit.md.

/// 直接激活:请目标 App 自己的文字服务(TSM)切换输入法。
///
/// `TISSelectInputSource` 先改全局状态,目标 App 里的输入法不一定跟着激活,于是菜单栏显示中文、
/// 打出来还是英文。这里把系统内部用的「选中输入源」消息直接发给目标 App,由它自己激活,
/// 不抢焦点,也不合成按键。
///
/// 用到的都是私有接口,一律运行时查找。缺了任何一个,`requestData` 返回 nil,调用方改走 TIS。
enum InputSourceDirectActivation {
  enum Failure: Error, Equatable {
    case cancelled
    /// 键盘焦点一直没到目标 App(比如正开着 Spotlight)。
    case focusElsewhere
    case noPort
    case transport(Int32)
    case malformedReply
    case rejected(Int32)

    /// 请求已经送到、只是没等到回复:目标 App 忙完仍会处理它,这时不能再补一次 TIS 切换。
    var mayStillLand: Bool { self == .transport(kCFMessagePortReceiveTimeout) }

    /// App 刚激活时焦点、端口、TSM 都可能还没就绪,值得等一下再试。
    fileprivate var isWorthRetrying: Bool {
      switch self {
      case .focusElsewhere, .noPort, .rejected: true
      case .cancelled, .transport, .malformedReply: false
      }
    }
  }

  /// 一次请求的取消标记。已经发出去的消息收不回来,取消只保证不再重试、不再回调。
  final class Ticket: Sendable {
    private let cancelled = Mutex(false)
    var isCancelled: Bool { cancelled.withLock { $0 } }
    func cancel() { cancelled.withLock { $0 = true } }
  }

  /// 和系统打交道的三个动作,测试时替换。
  struct Transport: Sendable {
    var focusedPID: @Sendable () -> pid_t?
    var send: @Sendable (Data, pid_t) -> Result<Void, Failure>
    var wait: @Sendable (TimeInterval) -> Void

    static let system = Transport(
      focusedPID: InputSourceDirectActivation.focusedPID,
      send: InputSourceDirectActivation.send,
      wait: { Thread.sleep(forTimeInterval: $0) })
  }

  /// didActivate 通知到达时键盘焦点可能还在旧 App 上,最多等 6 × 50ms。
  static let maxAttempts = 6
  static let retryDelay: TimeInterval = 0.05
  private static let sendTimeout: CFTimeInterval = 0.1
  private static let replyTimeout: CFTimeInterval = 0.4

  /// 并发队列:前一个请求卡在没响应的 App 上时,不能拖住切到下一个 App 的请求。
  private static let queue = DispatchQueue(
    label: "com.face.myapp.input-source-direct-activation", qos: .userInitiated, attributes: .concurrent)

  static var isAvailable: Bool {
    getKeyFocusProcess != nil && getProcessPID != nil
      && createPerProcessRemote != nil && createFlattenedInputSource != nil
  }

  /// 把输入源打包成请求。只能在主线程调(TIS)。
  @MainActor
  static func requestData(for source: TISInputSource) -> Data? {
    guard isAvailable, let createFlattenedInputSource else { return nil }
    var flattened: Unmanaged<CFTypeRef>?
    let succeeded = createFlattenedInputSource(source, &flattened)
    guard let value = flattened?.takeRetainedValue(), succeeded != 0 else { return nil }
    return try? PropertyListSerialization.data(
      fromPropertyList: ["tsmInputSourceSelectedInpSrcKey": value], format: .xml, options: 0)
  }

  /// 在后台发送,结果回主线程。被取消的请求不回调。
  @MainActor
  static func activate(
    _ data: Data, pid: pid_t, completion: @escaping @MainActor (Result<Void, Failure>) -> Void
  ) -> Ticket {
    let ticket = Ticket()
    queue.async {
      let result = run(data, pid: pid, ticket: ticket, transport: .system)
      DispatchQueue.main.async {
        guard !ticket.isCancelled else { return }
        completion(result)
      }
    }
    return ticket
  }

  /// 只发给键盘焦点所在、且正是目标 App 的进程。发错进程会把别的 App 切成中文。
  static func run(_ data: Data, pid: pid_t, ticket: Ticket, transport: Transport) -> Result<Void, Failure> {
    var failure = Failure.focusElsewhere
    for attempt in 1...maxAttempts {
      if ticket.isCancelled { return .failure(.cancelled) }
      if transport.focusedPID() == pid {
        switch transport.send(data, pid) {
        case .success: return .success(())
        case .failure(let error): failure = error
        }
      } else {
        failure = .focusElsewhere
      }
      guard failure.isWorthRetrying else { break }
      if attempt < maxAttempts { transport.wait(retryDelay) }
    }
    return .failure(failure)
  }

  static func parseReply(_ data: Data?) -> Result<Void, Failure> {
    guard let data,
          let reply = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let status = (reply["tsmInputModeReplyToServerErrorKey"] as? NSNumber)?.int32Value
    else { return .failure(.malformedReply) }
    return status == noErr ? .success(()) : .failure(.rejected(status))
  }

  // MARK: - 私有接口

  /// 持有键盘焦点的进程。
  private static func focusedPID() -> pid_t? {
    guard let getKeyFocusProcess, let getProcessPID else { return nil }
    var psn = ProcessSerialNumber()
    var unused: UInt8 = 0
    var pid: pid_t = 0
    guard getKeyFocusProcess(&psn, &unused) == 0, getProcessPID(&psn, &pid) == noErr, pid > 0 else { return nil }
    return pid
  }

  private static func send(_ data: Data, to pid: pid_t) -> Result<Void, Failure> {
    guard let port = createPerProcessRemote?(nil, "com.apple.tsm.portname" as CFString, pid)?.takeRetainedValue()
    else { return .failure(.noPort) }
    var reply: Unmanaged<CFData>?
    let status = CFMessagePortSendRequest(
      port, inputSourceSelectedMessage, data as CFData, sendTimeout, replyTimeout,
      CFRunLoopMode.defaultMode.rawValue, &reply)
    let replyData = reply?.takeRetainedValue()
    guard status == kCFMessagePortSuccess else { return .failure(.transport(status)) }
    return parseReply(replyData as Data?)
  }

  private static let inputSourceSelectedMessage: Int32 = 7

  private static func symbol<Function>(_ name: String) -> Function? {
    SkyLightPrivate.address(of: name).map { unsafeBitCast($0, to: Function.self) }
  }

  private static let getKeyFocusProcess:
    (@Sendable @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32)? =
      symbol("CPSGetKeyFocusProcess")
  private static let getProcessPID:
    (@Sendable @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>) -> OSStatus)? =
      symbol("GetProcessPID")
  private static let createPerProcessRemote:
    (@Sendable @convention(c) (CFAllocator?, CFString, pid_t) -> Unmanaged<CFMessagePort>?)? =
      symbol("CFMessagePortCreatePerProcessRemote")
  private static let createFlattenedInputSource:
    (@Sendable @convention(c) (TISInputSource, UnsafeMutablePointer<Unmanaged<CFTypeRef>?>) -> UInt8)? =
      symbol("_CreateFlattenedInputSource")
}
