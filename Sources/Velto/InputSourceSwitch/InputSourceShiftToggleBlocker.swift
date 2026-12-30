import Carbon
import CoreGraphics

/// 屏蔽中文输入法「单独按一下 Shift 切换中英文」。
///
/// 输入法靠「Shift 按下、松开,中间没有别的键」判断要不要切换。这里先扣住按下:接着按了
/// 别的键就把它补发到那个键前面,大写、⇧ 快捷键、⇧ 方向键照常;什么都没按就松开,两个事件
/// 一起吞掉,输入法根本不知道按过 Shift。
///
/// 除 `init` 外全部跑在 tap 线程上,输入法快照和前台 App 由主线程推过来(tap 线程不能碰 TIS)。
///
/// 代价是中文输入法下 App 收不到单独的 Shift,双击 Shift 的快捷键(IDEA「随处搜索」)会失效;
/// 要用的 App 由用户加进白名单。
final class InputSourceShiftToggleBlocker {
  private var active = false
  private var inputSourceIsChinese = false
  private var allowedApps: Set<String> = []
  private var frontmostBundleID: String?
  private var heldShift: CGEvent?

  /// 把事件插到当前正在处理的事件前面。由 `EventTapManager` 接到 tap 上,测试时替换。
  var postBeforeCurrentEvent: (CGEvent) -> Void = { _ in }
  var isLeftMouseDown: () -> Bool = {
    CGEventSource.buttonState(.combinedSessionState, button: .left)
  }

  func setActive(_ newValue: Bool) {
    guard active != newValue else { return }
    active = newValue
    InputSourceSwitchDebugLog.log("屏蔽 Shift 切换 active=\(newValue)")
  }

  func setCurrentInputSourceIsChinese(_ newValue: Bool) {
    guard inputSourceIsChinese != newValue else { return }
    inputSourceIsChinese = newValue
    InputSourceSwitchDebugLog.log("屏蔽 Shift 切换 currentIsChinese=\(newValue)")
  }

  /// 白名单:这些 App 在前台时不屏蔽。
  func setAllowedApps(_ newValue: Set<String>) {
    allowedApps = newValue
  }

  func setFrontmostBundleID(_ newValue: String?) {
    frontmostBundleID = newValue
  }

  private var frontmostIsAllowed: Bool {
    frontmostBundleID.map(allowedApps.contains) ?? false
  }

  /// 扣住的按下还没下发过,不用补抬起。
  func resetTransientState() {
    heldShift = nil
  }

  /// 返回 `true` 表示吞掉。
  func handleFlagsChanged(event: CGEvent) -> Bool {
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let shiftIsDown = event.flags.contains(.maskShift)

    if let held = heldShift {
      // 只看扣没扣住,不看开关、输入法和前台 App:按住期间它们变了,按下和松开也必须成对处理。
      if !shiftIsDown {
        heldShift = nil
        InputSourceSwitchDebugLog.log("屏蔽 Shift 切换:单独按了 Shift,已吞掉")
        return true
      }
      // 又按了别的修饰键(先 ⇧ 后 ⌘)就是组合键。
      if held.getIntegerValueField(.keyboardEventKeycode) != keyCode {
        releaseHeldShift()
        return false
      }
      // 同一个 Shift 再次按下:上次的松开丢了,旧的作废,按新的一次处理。
      heldShift = nil
    }

    guard active, inputSourceIsChinese, !frontmostIsAllowed, shiftIsDown,
          keyCode == Int64(kVK_Shift) || keyCode == Int64(kVK_RightShift),
          // 已经按着别的修饰键(⌘⇧Tab)或正在拖动(按 Shift 锁定方向):App 要立刻看到 Shift。
          event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty,
          !isLeftMouseDown()
    else { return false }

    heldShift = event.copy()
    return heldShift != nil
  }

  /// 按键要放行给 App 之前调用。
  func releaseHeldShift() {
    guard let held = heldShift else { return }
    heldShift = nil
    postBeforeCurrentEvent(held)
  }
}
