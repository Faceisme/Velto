import AppKit
import ApplicationServices
import Testing

@testable import Velto

/// 回归(2027-01-02):Chrome 平时不暴露网页内容(AXWebArea),只找它就读不到网址,
/// 「浏览器规则」整个不生效。拿测试进程自己的窗口冒充浏览器,走真实的 AX 接口。
@Suite("浏览器网址读取", .serialized)
@MainActor
struct BrowserPageContextTests {
  /// 完成启动后 AppKit 才应答本进程的 AX 请求(不需要辅助功能授权)。
  private static let launched: Void = NSApplication.shared.finishLaunching()

  init() { Self.launched }

  private func makeWindow(document: String?) -> NSWindow {
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
      styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.setAccessibilityDocument(document)
    return window
  }

  private func readURL(focused: NSWindow, main: NSWindow) -> String? {
    NSApplication.shared.setAccessibilityFocusedWindow(focused)
    NSApplication.shared.setAccessibilityMainWindow(main)
    return BrowserAXReader.readContext(pid: getpid(), engine: .chromium).url?.absoluteString
  }

  @Test("没有网页内容时用窗口的 AXDocument,去掉锚点")
  func readsWindowDocument() {
    let page = makeWindow(document: "https://www.google.com/search?q=a#top")
    #expect(readURL(focused: page, main: page) == "https://www.google.com/search?q=a")
  }

  @Test("读到的网址能命中域名后缀规则")
  func matchesDomainSuffixRule() throws {
    let page = makeWindow(document: "https://www.google.com/")
    let url = try #require(readURL(focused: page, main: page).flatMap(URL.init(string:)))
    func hit(_ value: String) -> Bool {
      InputSourceSwitchController.matches(
        rule: InputSourceBrowserRule(type: .domainSuffix, value: value), url: url)
    }
    #expect(hit("google.com"))
    #expect(!hit("baidu.com"))
  }

  @Test("焦点在气泡里(AXDocument 是空串)时用主窗口的网址")
  func fallsBackToMainWindow() {
    let page = makeWindow(document: "https://www.baidu.com/")
    let bubble = makeWindow(document: "")
    #expect(readURL(focused: bubble, main: page) == "https://www.baidu.com/")
  }

  @Test("没有 AXDocument(Safari)时找网页内容的 AXURL")
  func fallsBackToWebArea() {
    let page = makeWindow(document: nil)
    let webArea = NSAccessibilityElement()
    webArea.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXWebArea"))
    webArea.setAccessibilityURL(URL(string: "https://www.apple.com/cn/"))
    webArea.setAccessibilityParent(page)
    page.setAccessibilityChildren([webArea])
    #expect(readURL(focused: page, main: page) == "https://www.apple.com/cn/")
  }

  @Test("扩展自己的页面不算网站")
  func ignoresExtensionPages() {
    let page = makeWindow(document: "chrome-extension://abcdef/options.html")
    #expect(readURL(focused: page, main: page) == nil)
  }
}
