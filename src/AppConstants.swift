import Cocoa

enum StatusIconTone: Equatable {
  /// 已锁定且当前正是目标输入法（绿色）
  case matched
  /// 已锁定但当前偏离目标，正在尝试恢复（橙红色）
  case mismatch
  /// 未选择目标或目标不可用（红色）
  case warning
  /// 锁定已暂停：安全输入或例外应用（黄色）
  case paused
  /// 已解锁：跟随系统菜单栏明暗外观（默认黑白模板）
  case neutral
}

/// SF Symbol 降级加载器。
/// 每个符号维护一条回退链：首选（SF Symbols 3+/4+）→ 简化版 → 基础版（SF Symbols 1）。
/// macOS 12+ 对应 SF Symbols 3，但早期 12.0 构建可能存在个别缺失，
/// 因此所有链的最后一项均为 SF Symbols 1 就有的符号。
@MainActor
enum SFSymbol {
  // MARK: - 锁定状态图标（状态栏 + 菜单共用）

  static let statusLockEnabled = ["lock.shield.fill", "lock.shield", "lock.fill", "lock"]
  static let statusLockUnlocked = ["lock.open", "lock.slash", "lock"]
  static let statusLockPaused = ["pause.circle.fill", "pause.circle", "pause"]
  static let statusLockWarning = [
    "exclamationmark.shield.fill", "exclamationmark.shield",
    "exclamationmark.triangle.fill", "exclamationmark.triangle", "lock",
  ]
  static let statusLockRestoring = [
    "arrow.triangle.2.circlepath", "arrow.clockwise.circle", "arrow.clockwise",
  ]

  static func statusCandidates(for status: LockStatus) -> [String] {
    switch status {
    case .locked: return statusLockEnabled
    case .disabled: return statusLockUnlocked
    case .paused, .pausedForApp: return statusLockPaused
    case .targetUnavailable: return statusLockWarning
    case .noTarget: return ["keyboard", "plus.circle", "plus"]
    case .restoring: return statusLockRestoring
    case .waiting: return ["hourglass", "clock"]
    case .verifying: return ["magnifyingglass.circle", "magnifyingglass"]
    case .unknown: return ["questionmark.diamond", "questionmark.circle"]
    case .ambiguous: return ["square.stack.3d.up", "square.on.square"]
    case .failed: return ["xmark.octagon.fill", "xmark.circle.fill", "xmark"]
    }
  }

  static func statusTone(for status: LockStatus) -> StatusIconTone {
    switch status {
    case .locked: return .matched
    case .restoring, .verifying: return .mismatch
    case .targetUnavailable, .noTarget, .failed, .unknown, .ambiguous: return .warning
    case .paused, .pausedForApp, .waiting: return .paused
    case .disabled: return .neutral
    }
  }

  private static let statusOrangeRedColor = NSColor(name: nil) { appearance in
    let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    return isDark
      ? NSColor(srgbRed: 1.0, green: 0.44, blue: 0.20, alpha: 1.0)
      : NSColor(srgbRed: 0.90, green: 0.32, blue: 0.08, alpha: 1.0)
  }

  private static let statusYellowColor = NSColor(name: nil) { appearance in
    let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    return isDark
      ? NSColor(srgbRed: 1.0, green: 0.84, blue: 0.04, alpha: 1.0)
      : NSColor(srgbRed: 0.74, green: 0.53, blue: 0.0, alpha: 1.0)
  }

  static func statusColor(for status: LockStatus) -> NSColor? {
    switch statusTone(for: status) {
    case .matched: return .systemGreen
    case .mismatch: return statusOrangeRedColor
    case .warning: return .systemRed
    case .paused: return statusYellowColor
    case .neutral: return nil
    }
  }

  /// 构建带语义色的状态图标。
  /// 彩色状态通过动态绘制闭包着色，保留原生 SF Symbol 镂空细节并在深浅色切换时自动刷新；
  /// 中性状态（已解锁）保持模板模式，由系统随菜单栏明暗自动着色。
  static func statusImage(
    for status: LockStatus,
    pointSize: CGFloat = 15,
    weight: NSFont.Weight = .regular,
    description: String? = AppConstants.statusImageAccessibilityDescription
  ) -> NSImage? {
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
    guard let configured = image(statusCandidates(for: status), description: description)?
      .withSymbolConfiguration(config) else {
      return nil
    }
    guard let color = statusColor(for: status) else {
      configured.isTemplate = true
      return configured
    }
    let tinted = NSImage(size: configured.size, flipped: false) { rect in
      configured.draw(in: rect)
      color.set()
      rect.fill(using: .sourceAtop)
      return true
    }
    tinted.alignmentRect = configured.alignmentRect
    tinted.accessibilityDescription = description
    tinted.isTemplate = false
    return tinted
  }

  // MARK: - 菜单操作

  static let restart = ["arrow.clockwise", "arrow.2.circlepath"]
  static let quit = ["xmark.circle", "xmark.square", "xmark"]
  static let info = ["info.circle", "info"]
  static let openExternal = ["arrow.up.right.square", "arrow.up.right", "arrow.right"]
  static let excludedApps = ["nosign", "minus.circle"]
  static let clearAll = ["trash", "xmark.circle"]

  // MARK: - 选择状态

  static let inputSourceSelected = ["checkmark.circle.fill", "checkmark.circle", "checkmark"]
  static let inputSourceUnselected = ["circle", "minus"]
  static let pendingApproval = ["minus.circle.fill", "minus.circle", "minus"]

  // MARK: - 加载

  /// 按优先级尝试加载 SF Symbol，返回第一个成功匹配的 NSImage。
  /// 所有候选均失败时返回 nil（调用方自行兜底）。
  static func image(_ candidates: [String], description: String? = nil) -> NSImage? {
    for name in candidates {
      if let img = NSImage(systemSymbolName: name, accessibilityDescription: description) {
        return img
      }
    }
    return nil
  }
}

enum AppConstants {
  static let displayName = "输入法锁定"
  static let legacyDisplayName = "微信输入法锁定"
  static let legacyBundleIdentifier = "com.example.InputSourceLock"
  static let loggerSubsystem = "com.forest227.IMELocker"
  static let relaunchArgument = "--relaunch"
  static let statusImageAccessibilityDescription = "输入法锁定"
  static let unknownInputSourceName = "未知"
  static let noSelectableInputSourcesText = "（未发现可选输入法）"
  static let latestReleasePageURL = URL(string: "https://github.com/FOREST227/IMELocker/releases/latest")!
  static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/FOREST227/IMELocker/releases/latest")!
}

@MainActor
enum AlertPresenter {
  static func show(title: String, message: String) {
    NSApp.activate(ignoringOtherApps: true)

    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: "好")
    alert.runModal()
  }
}

@MainActor
enum SingleInstanceGuard {
  static func shouldExit(
    arguments: [String] = CommandLine.arguments,
    bundleIdentifier: String? = Bundle.main.bundleIdentifier,
    currentPID: Int32 = ProcessInfo.processInfo.processIdentifier,
    otherActivePIDs: (String) -> [Int32] = { bundleID in
      NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { !$0.isTerminated }
        .map(\.processIdentifier)
    }
  ) -> Bool {
    guard !arguments.contains(AppConstants.relaunchArgument) else { return false }
    guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return false }
    return otherActivePIDs(bundleIdentifier).contains { $0 != currentPID }
  }
}

enum StatusBarClickAction: Equatable {
  case openMenu
  case toggleLock

  static func resolve(
    eventType: NSEvent.EventType?,
    modifierFlags: NSEvent.ModifierFlags
  ) -> StatusBarClickAction {
    guard let eventType else { return .openMenu }
    let isRightClick = eventType == .rightMouseUp
      || (eventType == .leftMouseUp && modifierFlags.contains(.control))
    let isOptionClick = eventType == .leftMouseUp && modifierFlags.contains(.option)
    return (isRightClick || isOptionClick) ? .toggleLock : .openMenu
  }
}
