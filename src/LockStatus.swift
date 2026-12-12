enum LockStatus: Equatable, Sendable {
  case disabled, noTarget, targetUnavailable, paused, pausedForApp, restoring, locked
  case waiting, verifying, unknown, ambiguous, failed

  var description: String {
    switch self {
    case .disabled: return "已解锁"
    case .noTarget: return "请选择要锁定的输入法"
    case .targetUnavailable: return "目标暂不可选"
    case .paused: return "已暂停 · 安全输入"
    case .pausedForApp: return "已暂停 · 当前应用例外"
    case .restoring: return "正在恢复输入法"
    case .locked: return "已锁定"
    case .waiting: return "等待恢复"
    case .verifying: return "正在确认切换"
    case .unknown: return "环境未确认 · 已暂停切换"
    case .ambiguous: return "输入模式待确认"
    case .failed: return "未能恢复输入法"
    }
  }
}

extension LockSnapshot {
  func source(_ id: String?) -> InputSource? {
    guard let id else { return nil }
    return sources.first { $0.id == id }
  }

  var activeAppRule: AppRule? {
    guard let frontmostApp else { return nil }
    return rules.first { $0.app.bundleIdentifier == frontmostApp.bundleIdentifier }
  }

  enum QuickCommand: Equatable, Sendable { case choose, unlock, resume }

  var quickCommand: QuickCommand {
    if !isEnabled { return canResume ? .resume : .choose }
    if status == .noTarget, targetID == nil, globalTargetID == nil, rules.isEmpty { return .choose }
    return .unlock
  }

  var canResume: Bool {
    !isEnabled && source(targetID) != nil
  }
}

/// 只依赖同一次观察。目标是否可选、是否匹配、是否正在恢复是三件事。
struct StatusBarPresentation: Equatable, Sendable {
  let lockStatus: LockStatus
  let currentInputSourceName: String
  let targetInputSourceName: String?
  let match: SourceMatch
  let usesAppRule: Bool
  let quickCommand: LockSnapshot.QuickCommand

  var isCurrentMatchingTarget: Bool { match == .exact }

  init(snapshot: LockSnapshot) {
    lockStatus = snapshot.status
    currentInputSourceName = snapshot.current?.name ?? AppConstants.unknownInputSourceName
    targetInputSourceName = snapshot.source(snapshot.targetID)?.name
    match = snapshot.match
    usesAppRule = snapshot.activeAppRule != nil
    quickCommand = snapshot.quickCommand
  }

  @MainActor
  init(lockService: InputSourceLockService) {
    self.init(snapshot: lockService.sample())
  }

  var statusLine: String {
    let title = lockStatus.description
    guard targetInputSourceName != nil else { return title }
    switch lockStatus {
    case .targetUnavailable, .noTarget, .unknown, .ambiguous: return title
    default: break
    }
    switch match {
    case .exact:
      return title + (lockStatus == .locked ? " · 当前正是锁定目标" : " · 当前与目标一致")
    case .different: return title + " · 当前非锁定目标"
    case .ambiguous: return title + " · 输入模式待确认"
    case .unknown: return title + " · 匹配情况未知"
    }
  }

  var inputSourceDetailLine: String {
    let current = "当前：\(currentInputSourceName)"
    guard let targetInputSourceName, !isCurrentMatchingTarget || usesAppRule else { return current }
    let label = usesAppRule ? "应用目标" : (lockStatus == .disabled ? "上次锁定目标" : "锁定目标")
    return "\(current) · \(label)：\(targetInputSourceName)"
  }

  var toolTip: String {
    let action = quickCommand == .choose ? "点击图标选择输入法" : "左键打开菜单 · 右键快捷切换"
    return "\(statusLine)\n\(inputSourceDetailLine)\n\(action)"
  }

  var accessibilityLabel: String {
    "\(statusLine)，\(inputSourceDetailLine)"
  }
}
