import Foundation
import Testing

@testable import Velto

/// 回归(2027-01-02):切到微信 / Telegram 后十几毫秒输入法又被 App 改回英文,
/// 要等 1.2 秒的落地校验才补回来,这段时间打出来的全是英文。
@Suite("切换后短观察期")
struct InputSourceLandingWatchTests {
  private let us = "com.apple.keylayout.US"
  private let pinyin = "com.tencent.inputmethod.chatterfly.pinyin::com.tencent.inputmethod.chatterfly.pinyin"

  /// `#expect` 里不能直接调 mutating 方法。
  private func claim(_ watch: inout InputSourceLandingWatch, currentID: String?, now: TimeInterval) -> Bool {
    watch.claimCorrection(currentID: currentID, now: now)
  }

  @Test("切完 20ms 被改回英文:排一次补切")
  func revertedRightAfterSwitch() {
    var watch = InputSourceLandingWatch(targetID: pinyin, now: 100)
    #expect(claim(&watch, currentID: us, now: 100.02))
  }

  /// 已经在目标上再选一次,会把豆包顶进英文子模式。切换本身和补切都会引来这种通知。
  @Test("已经在目标上:绝不重选")
  func alreadyOnTarget() {
    var watch = InputSourceLandingWatch(targetID: pinyin, now: 100)
    #expect(!claim(&watch, currentID: pinyin, now: 100.01))
  }

  @Test("读不到当前输入法:不补")
  func unknownCurrent() {
    var watch = InputSourceLandingWatch(targetID: pinyin, now: 100)
    #expect(!claim(&watch, currentID: nil, now: 100.01))
  }

  @Test("观察期过后可能是用户自己切的:不补")
  func afterWindow() {
    var watch = InputSourceLandingWatch(targetID: pinyin, now: 100)
    #expect(!claim(&watch, currentID: us, now: 100 + InputSourceLandingWatch.window + 0.01))
  }

  @Test("一次补切还没执行,又来一条通知:不重复排")
  func oneCorrectionAtATime() {
    var watch = InputSourceLandingWatch(targetID: pinyin, now: 100)
    #expect(claim(&watch, currentID: us, now: 100.02))
    #expect(!claim(&watch, currentID: us, now: 100.03))
    watch.correctionFinished()
    #expect(claim(&watch, currentID: us, now: 100.09))
  }

  @Test("补切次数有上限")
  func correctionsAreBounded() {
    var watch = InputSourceLandingWatch(targetID: pinyin, now: 100)
    for _ in 0..<InputSourceLandingWatch.maxCorrections {
      #expect(claim(&watch, currentID: us, now: 100.02))
      watch.correctionFinished()
    }
    #expect(!claim(&watch, currentID: us, now: 100.02))
  }

  /// 被改走的那条通知必须落在 Controller 的 0.6 秒抑制期内,否则会被记成用户手动切换。
  @Test("观察期在抑制期之内")
  func windowFitsSuppression() {
    #expect(InputSourceLandingWatch.window < 0.6)
  }

  /// 实测:TIS 补切早于 500ms,图标是中文、打出来是英文,而且不会自己恢复。
  @Test("TIS 补切不能太早,直接激活可以马上补")
  func correctionDelayDependsOnMethod() {
    #expect(InputSourceLandingWatch(targetID: pinyin, now: 100).correctionDelay >= 0.5)
    #expect(InputSourceLandingWatch(targetID: pinyin, directPID: 501, now: 100).correctionDelay <= 0.1)
  }
}
