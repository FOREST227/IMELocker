enum LockStatus: Equatable {
  case disabled, noTarget, targetUnavailable, paused, pausedForApp, restoring, locked

  var description: String {
    switch self {
    case .disabled: return "输入法已解锁"
    case .noTarget: return "请选择目标输入法"
    case .targetUnavailable: return "目标输入法不可用"
    case .paused: return "锁定已暂停（安全输入）"
    case .pausedForApp: return "锁定已暂停（当前应用例外）"
    case .restoring: return "正在尝试恢复目标输入法"
    case .locked: return "输入法已锁定"
    }
  }
}

struct StatusBarPresentation: Equatable {
  let lockStatus: LockStatus
  let currentInputSourceName: String
  let targetInputSourceName: String?
  let isCurrentMatchingTarget: Bool

  init(
    lockStatus: LockStatus,
    currentInputSourceName: String,
    targetInputSourceName: String?,
    isCurrentMatchingTarget: Bool
  ) {
    self.lockStatus = lockStatus
    self.currentInputSourceName = currentInputSourceName
    self.targetInputSourceName = targetInputSourceName
    self.isCurrentMatchingTarget = isCurrentMatchingTarget
  }

  init(lockService: InputSourceLockService) {
    let available = lockService.selectableInputSources()
    let current = lockService.currentInputSource()
    let targetID = lockService.targetInputSourceID
    let target = targetID.flatMap { id in available.first(where: { $0.id == id }) }

    self.lockStatus = lockService.lockStatus(current: current, selectableSources: available)
    self.currentInputSourceName = current?.name ?? AppConstants.unknownInputSourceName
    self.targetInputSourceName = target?.name
    self.isCurrentMatchingTarget = lockService.isCurrentInputSourceMatchingTarget(current: current)
  }

  var statusLine: String {
    switch lockStatus {
    case .locked:
      return "\(lockStatus.description) · 当前正是锁定目标"
    case .restoring, .targetUnavailable:
      return "\(lockStatus.description) · 当前非锁定目标"
    case .paused, .pausedForApp:
      let matchText = isCurrentMatchingTarget ? "当前与目标一致" : "当前非锁定目标"
      return "\(lockStatus.description) · \(matchText)"
    case .disabled:
      guard targetInputSourceName != nil else { return lockStatus.description }
      let matchText = isCurrentMatchingTarget ? "当前与目标一致" : "当前非锁定目标"
      return "\(lockStatus.description) · \(matchText)"
    case .noTarget:
      return lockStatus.description
    }
  }

  var inputSourceDetailLine: String {
    if !isCurrentMatchingTarget, let targetInputSourceName {
      return "当前：\(currentInputSourceName) · 锁定目标：\(targetInputSourceName)"
    }
    return "当前：\(currentInputSourceName)"
  }

  var toolTip: String {
    "\(statusLine)\n\(inputSourceDetailLine)\n左键打开菜单 · 右键快捷切换"
  }

  var accessibilityLabel: String {
    "\(statusLine)，\(inputSourceDetailLine)"
  }
}
