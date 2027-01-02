import Foundation

/// 切换之后的短观察期:刚切过去就被改走时,决定要不要提前补切。
///
/// 激活微信、Telegram 时,Velto 刚切好的中文偶尔马上又变回英文(谁改的没查实)。
/// (2026-10-31 ~ 2027-01-02 日志:切中文 867 次,中招 23 次,多数在切完后 10~60ms 内。)
/// 原来只有 1.2 秒后的落地校验能发现,这段时间打出来的全是英文。
///
/// 只认「输入法变了、而且不是目标」。已经在目标上绝不重选,理由见 `scheduleLandingVerification`。
struct InputSourceLandingWatch {
  /// 观察多久。再往后就可能是用户自己切的,交给 1.2 秒的落地校验。
  static let window: TimeInterval = 0.3
  /// 用 TIS 补切要等多久。**别调短**:App 里的输入法还没收拾完就再选一次,图标会变成中文,
  /// 打出来却一直是英文,而且落地校验看到图标对了就不会再管。
  /// (2027-01-02 模拟被改走,补切后真能打出中文的次数:等 50ms 4/11,300ms 2/5,600ms 25/26,
  /// 800ms 12/12。App 要 500ms 左右才缓过来,留出余量。)
  static let tisDelay: TimeInterval = 0.8
  /// 直接激活由 App 自己切,没有上面的问题,50ms 就补也能打出中文。
  static let directDelay: TimeInterval = 0.05
  /// 最多补几次,防止和一直在改输入法的程序来回拉锯。
  static let maxCorrections = 3

  let targetID: String
  /// 用直接激活补切时的目标进程;nil = 用 TIS 补切。
  let directPID: pid_t?
  private let deadline: TimeInterval
  private var correctionsLeft = Self.maxCorrections
  private var correctionPending = false

  var correctionDelay: TimeInterval { directPID == nil ? Self.tisDelay : Self.directDelay }

  init(targetID: String, directPID: pid_t? = nil, now: TimeInterval) {
    self.targetID = targetID
    self.directPID = directPID
    deadline = now + Self.window
  }

  /// 输入法变了。返回 `true` 表示要排一次补切,调用方补完后必须调 `correctionFinished()`。
  /// 读不到当前输入法时不补:不能断定它被改走了。
  mutating func claimCorrection(currentID: String?, now: TimeInterval) -> Bool {
    guard let currentID, currentID != targetID,
          now <= deadline, correctionsLeft > 0, !correctionPending
    else { return false }
    correctionsLeft -= 1
    correctionPending = true
    return true
  }

  mutating func correctionFinished() {
    correctionPending = false
  }
}
