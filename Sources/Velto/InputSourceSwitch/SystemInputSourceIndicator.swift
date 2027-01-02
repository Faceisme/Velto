import Foundation

/// macOS 切换输入法时在文本光标旁弹的小气泡。
///
/// 每切一次,系统就在前台 App 进程里新建一个 84×77 的窗口;Chrome 新建标签页卡顿就和它有关。
/// 系统设置里没有开关,只能写全局偏好 TSMLanguageIndicatorEnabled。App 启动时读它,
/// 所以已经打开的 App 要重新打开才生效(2027-01-02 在 macOS 27.3.1 上实测:关掉后不再出现)。
///
/// 和鼠标指针速度一样,值属于系统设置本身:不进 Velto 偏好和配置导出,不受总开关影响,
/// 退出 Velto 也照样生效。
enum SystemInputSourceIndicator {
  private static let key = "TSMLanguageIndicatorEnabled"

  /// `domain` 只在测试时替换,免得测试改到真正的系统设置。
  static func isHidden(in domain: CFString = kCFPreferencesAnyApplication) -> Bool {
    isHidden(stored: CFPreferencesCopyValue(key as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
  }

  /// 恢复显示时删掉这个键,回到系统默认,不留下一个显式的 true。
  static func setHidden(_ hidden: Bool, in domain: CFString = kCFPreferencesAnyApplication) {
    CFPreferencesSetValue(
      key as CFString, hidden ? kCFBooleanFalse : nil, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
  }

  /// 没写过就是显示。用户自己 `defaults write` 时不带 -bool 会存成字符串,也要认。
  static func isHidden(stored: Any?) -> Bool {
    if let number = stored as? NSNumber { return !number.boolValue }
    if let text = stored as? String { return ["0", "no", "false"].contains(text.lowercased()) }
    return false
  }
}
