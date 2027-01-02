import Foundation
import Testing

@testable import Velto

@Suite("隐藏系统输入法气泡")
struct SystemInputSourceIndicatorTests {
  @Test("没写过、写成 true:显示")
  func shownByDefault() {
    #expect(!SystemInputSourceIndicator.isHidden(stored: nil))
    #expect(!SystemInputSourceIndicator.isHidden(stored: true))
    #expect(!SystemInputSourceIndicator.isHidden(stored: 1))
    #expect(!SystemInputSourceIndicator.isHidden(stored: "YES"))
  }

  @Test("布尔、数字、字符串写法的 false 都认")
  func hiddenInEveryForm() {
    #expect(SystemInputSourceIndicator.isHidden(stored: false))
    #expect(SystemInputSourceIndicator.isHidden(stored: 0))
    for text in ["0", "NO", "no", "false"] {
      #expect(SystemInputSourceIndicator.isHidden(stored: text), "\(text)")
    }
  }

  /// 域给绝对路径,就写到那个文件:放临时目录,不碰真正的系统设置,也不在偏好目录留文件。
  @Test("隐藏后读得回来,恢复时把键删掉")
  func roundTrip() {
    let domain = NSTemporaryDirectory().appending("velto-indicator-\(UUID().uuidString)") as CFString
    func stored() -> CFPropertyList? {
      CFPreferencesCopyValue(
        "TSMLanguageIndicatorEnabled" as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
    SystemInputSourceIndicator.setHidden(true, in: domain)
    #expect(stored() as? Bool == false)
    #expect(SystemInputSourceIndicator.isHidden(in: domain))
    SystemInputSourceIndicator.setHidden(false, in: domain)
    #expect(stored() == nil)
    #expect(!SystemInputSourceIndicator.isHidden(in: domain))
  }
}
