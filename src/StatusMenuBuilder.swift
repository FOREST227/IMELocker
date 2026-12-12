import Cocoa

/// 菜单开启时才附加登录项状态。各视图不再向系统重复询问输入源和前台应用。
struct AppViewState {
  let snapshot: LockSnapshot
  let presentation: StatusBarPresentation
  let launchAtLoginStatus: LaunchAtLoginStatus

  init(snapshot: LockSnapshot, launchAtLoginStatus: LaunchAtLoginStatus) {
    self.snapshot = snapshot
    self.presentation = StatusBarPresentation(snapshot: snapshot)
    self.launchAtLoginStatus = launchAtLoginStatus
  }

  @MainActor
  init(lockService: InputSourceLockService, launchAtLoginStatus: LaunchAtLoginStatus) {
    self.init(snapshot: lockService.sample(), launchAtLoginStatus: launchAtLoginStatus)
  }

  var lockStatus: LockStatus { snapshot.status }
  var currentInputSourceName: String { presentation.currentInputSourceName }
  var frontmostApp: RunningAppInfo? { snapshot.frontmostApp }
  var selectableInputSources: [InputSource] { snapshot.sources }
  var excludedApps: [RunningAppInfo] { snapshot.excludedApps }
  var isFrontmostAppExcluded: Bool {
    excludedApps.contains { $0.bundleIdentifier == frontmostApp?.bundleIdentifier }
  }
  var activeTargetInputSourceID: String? { snapshot.isEnabled ? snapshot.globalTargetID : nil }
  var menuStatusTitle: String { lockStatus.description }

  var selectionHint: String {
    if selectableInputSources.isEmpty { return "请在系统设置中检查输入法，或刷新列表" }
    if isFrontmostAppExcluded { return "当前应用暂停锁定，更改全局目标不会取消暂停" }
    if snapshot.activeAppRule != nil {
      if lockStatus == .ambiguous || lockStatus == .targetUnavailable {
        return "请在下方的应用菜单中重新选择专属输入法"
      }
      return "更改全局目标不会替换当前应用的专属输入法"
    }
    if lockStatus == .targetUnavailable { return "请选择其他输入法，或重新启用原目标" }
    if lockStatus == .ambiguous { return "请从列表确认要锁定的输入模式" }
    if snapshot.globalTargetID == nil, let current = snapshot.source(snapshot.current?.id) {
      return "推荐当前输入法：\(current.name) · 点击后锁定"
    }
    return activeTargetInputSourceID != nil
      ? "再点已选项解锁全部 · 右键图标快速切换" : "点击输入法即可锁定"
  }

  var launchAtLoginTitle: String {
    switch launchAtLoginStatus {
    case .requiresApproval: return "登录时启动 · 待批准"
    case .unsupported: return "登录时启动 · 需要 macOS 13"
    case .notFound: return "登录时启动 · 应用不可用"
    case .enabled, .disabled: return "登录时启动"
    }
  }

  var launchAtLoginStatusText: String { "登录启动：\(launchAtLoginStatus.description)" }

  var launchAtLoginControlState: NSControl.StateValue {
    switch launchAtLoginStatus {
    case .enabled: return .on
    case .requiresApproval: return .mixed
    case .disabled, .notFound, .unsupported: return .off
    }
  }

  var isLaunchAtLoginToggleEnabled: Bool {
    launchAtLoginStatus != .unsupported && launchAtLoginStatus != .notFound
  }

  var shouldShowOpenLoginItemsSettings: Bool { launchAtLoginStatus == .requiresApproval }
}

/// 用菜单打开时的身份执行动作，不把后续观察到的应用误当成操作对象。
struct AppRuleChoice {
  let app: RunningAppInfo
  let targetID: String?
}

@MainActor
struct StatusMenuActionHandlers {
  let target: AnyObject
  let selectTarget: Selector
  let toggleLock: Selector
  let retry: Selector
  let refresh: Selector
  let toggleCurrentAppExclusion: Selector
  let removeExcludedApp: Selector
  let clearExcludedApps: Selector
  let setAppRule: Selector
  let removeAppRule: Selector
  let toggleCompatibility: Selector
  let toggleLaunchAtLogin: Selector
  let openLoginItemsSettings: Selector
  let restart: Selector
  let about: Selector
  let quit: Selector
}

@MainActor
final class StatusMenuBuilder {
  private enum ID {
    static let inputSource = NSUserInterfaceItemIdentifier("inputSource")
    static let selectionHint = NSUserInterfaceItemIdentifier("selectionHint")
    static let currentAppExclusion = NSUserInterfaceItemIdentifier("currentAppExclusion")
    static let currentAppRule = NSUserInterfaceItemIdentifier("currentAppRule")
    static let toggle = NSUserInterfaceItemIdentifier("toggle")
    static let retry = NSUserInterfaceItemIdentifier("retry")
    static let refresh = NSUserInterfaceItemIdentifier("refresh")
  }

  func rebuild(menu: NSMenu, using state: AppViewState, actions: StatusMenuActionHandlers) {
    menu.removeAllItems()
    menu.autoenablesItems = false
    menu.minimumWidth = 320
    let header = NSMenuItem(title: state.menuStatusTitle, action: nil, keyEquivalent: "")
    header.view = MenuStatusView(state: state)
    menu.addItem(header)
    let retry = item("重试恢复", actions.retry, actions, image: SFSymbol.restart)
    retry.identifier = ID.retry
    menu.addItem(retry)
    let refresh = item("刷新输入法列表", actions.refresh, actions, image: SFSymbol.restart)
    refresh.identifier = ID.refresh
    menu.addItem(refresh)
    let toggle = item("解锁全部应用", actions.toggleLock, actions)
    toggle.identifier = ID.toggle
    menu.addItem(toggle)
    updateCommands(menu: menu, state: state)
    menu.addItem(.separator())

    addInformation("全局输入法", heading: true, to: menu)
    if state.selectableInputSources.isEmpty {
      addInformation(AppConstants.noSelectableInputSourcesText, to: menu)
    }
    for source in state.selectableInputSources {
      let label = sourceLabel(source, in: state)
      let row = item(label, actions.selectTarget, actions, value: source.id)
      row.identifier = ID.inputSource
      applyCircularSelection(to: row, selected: source.id == state.activeTargetInputSourceID)
      menu.addItem(row)
    }
    addInformation(state.selectionHint, id: ID.selectionHint, to: menu)
    menu.addItem(.separator())

    // ── 区域 3：应用例外与快捷操作 ──
    if let app = state.frontmostApp {
      addAppActions(for: app, to: menu, state: state, actions: actions)
    }
    addSavedRules(to: menu, state: state, actions: actions)
    #if !IMELOCKER_PUBLIC_ONLY
    let compatibility = item("中文输入法兼容模式", actions.toggleCompatibility, actions)
    compatibility.toolTip = "使用实验性切换路径，可能不适用于所有 macOS 版本。默认关闭。"
    applyCircularSelection(to: compatibility, selected: state.snapshot.useCompatibility)
    menu.addItem(compatibility)
    #endif

    let launchItem = item(state.launchAtLoginTitle, actions.toggleLaunchAtLogin, actions)
    applyCircularSelection(to: launchItem, selected: false)
    launchItem.state = state.launchAtLoginControlState
    launchItem.isEnabled = state.isLaunchAtLoginToggleEnabled
    launchItem.toolTip = state.launchAtLoginStatusText
    menu.addItem(launchItem)
    if state.shouldShowOpenLoginItemsSettings {
      menu.addItem(item("打开系统登录项设置…", actions.openLoginItemsSettings, actions, image: SFSymbol.openExternal))
    }

    // ── 区域 4：应用操作 ──
    menu.addItem(.separator())
    menu.addItem(item("重启应用", actions.restart, actions, image: SFSymbol.restart))
    menu.addItem(item("关于「输入法锁定」", actions.about, actions, image: SFSymbol.info))
    menu.addItem(.separator())
    let quit = item("退出", actions.quit, actions, image: SFSymbol.quit)
    quit.keyEquivalent = "q"
    menu.addItem(quit)
  }

  private func sourceLabel(_ source: InputSource, in state: AppViewState) -> String {
    let duplicate = state.selectableInputSources.contains { $0.name == source.name && $0.id != source.id }
    return duplicate ? "\(source.name)（\(source.id)）" : source.name
  }

  private func addAppActions(for app: RunningAppInfo, to menu: NSMenu, state: AppViewState,
                             actions: StatusMenuActionHandlers) {
    let appLabel = "\(app.localizedName) (\(app.bundleIdentifier))"
    let pause = item("在「\(app.localizedName)」中暂停", actions.toggleCurrentAppExclusion, actions, value: app)
    pause.identifier = ID.currentAppExclusion
    pause.toolTip = appLabel
    applyCircularSelection(to: pause, selected: state.isFrontmostAppExcluded)
    menu.addItem(pause)

    let branch = submenu("「\(app.localizedName)」的输入法", in: menu)
    branch.identifier = ID.currentAppRule
    branch.representedObject = app
    branch.toolTip = appLabel
    guard let choices = branch.submenu else { return }
    let followTitle = state.isFrontmostAppExcluded ? "取消暂停并使用全局输入法" : "使用全局输入法"
    let follow = item(followTitle, actions.setAppRule, actions, value: AppRuleChoice(app: app, targetID: nil))
    let selectedID = state.snapshot.activeAppRule?.targetID
    applyCircularSelection(to: follow, selected: selectedID == nil && !state.isFrontmostAppExcluded)
    choices.addItem(follow)
    choices.addItem(.separator())
    if state.isFrontmostAppExcluded {
      addInformation("选择后取消此应用暂停", heading: true, to: choices)
    } else {
      addInformation(state.snapshot.isEnabled ? "仅此应用锁定到" : "仅此应用 · 恢复锁定后生效", heading: true, to: choices)
    }
    if let selectedID, state.snapshot.source(selectedID) == nil {
      addInformation("已保存的应用目标暂不可选", to: choices)
    }
    for source in state.selectableInputSources {
      let choice = AppRuleChoice(app: app, targetID: source.id)
      let row = item(sourceLabel(source, in: state), actions.setAppRule, actions, value: choice)
      applyCircularSelection(to: row, selected: !state.isFrontmostAppExcluded && selectedID == source.id)
      choices.addItem(row)
    }
  }

  private func addSavedRules(to menu: NSMenu, state: AppViewState, actions: StatusMenuActionHandlers) {
    if !state.excludedApps.isEmpty,
       let list = submenu("例外应用（\(state.excludedApps.count)）", in: menu).submenu {
      for app in state.excludedApps {
        let remove = item("移除「\(app.localizedName)」", actions.removeExcludedApp, actions, value: app.bundleIdentifier)
        remove.toolTip = "\(app.localizedName) (\(app.bundleIdentifier))"
        list.addItem(remove)
      }
      list.addItem(.separator())
      list.addItem(item("清空全部例外", actions.clearExcludedApps, actions, image: SFSymbol.clearAll))
    }
    if !state.snapshot.rules.isEmpty,
       let list = submenu("专属输入法（\(state.snapshot.rules.count)）", in: menu).submenu {
      for rule in state.snapshot.rules {
        let target = state.snapshot.source(rule.targetID)?.name ?? "暂不可选"
        let title = "移除「\(rule.app.localizedName)」· \(target)"
        let remove = item(title, actions.removeAppRule, actions, value: rule.app)
        remove.toolTip = "\(title) (\(rule.app.bundleIdentifier))"
        list.addItem(remove)
      }
    }
  }

  private func updateCommands(menu: NSMenu, state: AppViewState) {
    for row in menu.items {
      switch row.identifier {
      case ID.retry: row.isHidden = state.lockStatus != .failed
      case ID.refresh: row.isHidden = ![.unknown, .targetUnavailable, .ambiguous].contains(state.lockStatus)
      case ID.toggle:
        row.title = state.snapshot.isEnabled ? "解锁全部应用" : "恢复锁定"
        row.setAccessibilityLabel(row.title)
        row.toolTip = row.title
        row.isHidden = state.snapshot.quickCommand == .choose
      default: break
      }
    }
  }

  func updateInformation(menu: NSMenu, using state: AppViewState) {
    menu.items.first?.title = state.menuStatusTitle
    (menu.items.first?.view as? MenuStatusView)?.update(using: state)
    updateCommands(menu: menu, state: state)
    for row in menu.items {
      switch row.identifier {
      case ID.inputSource:
        let id = row.representedObject as? String
        row.state = id == state.activeTargetInputSourceID ? .on : .off
        row.isEnabled = state.snapshot.source(id) != nil
      case ID.currentAppExclusion, ID.currentAppRule:
        // 原生菜单正在追踪指针：绝不在用户手下把 A 换成 B，失效的命令须重新开菜单。
        guard let pinned = row.representedObject as? RunningAppInfo else { continue }
        let valid = pinned.bundleIdentifier == state.frontmostApp?.bundleIdentifier
        row.isEnabled = valid
        let excluded = state.excludedApps.contains { $0.bundleIdentifier == pinned.bundleIdentifier }
        if row.identifier == ID.currentAppExclusion {
          row.state = excluded ? .on : .off
        }
        let rule = state.snapshot.rules.first { $0.app.bundleIdentifier == pinned.bundleIdentifier }
        for choice in row.submenu?.items ?? [] {
          guard let action = choice.representedObject as? AppRuleChoice else { continue }
          choice.isEnabled = valid && (action.targetID == nil || state.snapshot.source(action.targetID) != nil)
          choice.state = !excluded && action.targetID == rule?.targetID ? .on : .off
        }
      case ID.selectionHint:
        row.title = state.selectionHint
        (row.view as? MenuInformationView)?.update(text: state.selectionHint)
      default: break
      }
    }
  }

  /// Use the native state column for one circular indicator, preserving menu
  /// selection semantics and accessibility without a second decorative icon.
  private func applyCircularSelection(to item: NSMenuItem, selected: Bool) {
    item.onStateImage = SFSymbol.image(SFSymbol.inputSourceSelected, description: "已选中")
    item.offStateImage = SFSymbol.image(SFSymbol.inputSourceUnselected, description: "未选中")
    item.mixedStateImage = SFSymbol.image(SFSymbol.pendingApproval, description: "等待批准")
    item.state = selected ? .on : .off
  }

  private func addInformation(_ title: String, heading: Bool = false,
                              id: NSUserInterfaceItemIdentifier? = nil, to menu: NSMenu) {
    let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    row.view = MenuInformationView(text: title, isHeading: heading)
    row.identifier = id
    menu.addItem(row)
  }

  private func abbreviatedMenuText(_ text: String) -> String {
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0)]
    guard (text as NSString).size(withAttributes: attributes).width > 256 else { return text }
    var prefix = text
    while !prefix.isEmpty && ((prefix + "…") as NSString).size(withAttributes: attributes).width > 256 {
      prefix.removeLast()
    }
    return prefix + "…"
  }

  private func submenu(_ title: String, in menu: NSMenu) -> NSMenuItem {
    let row = NSMenuItem(title: abbreviatedMenuText(title), action: nil, keyEquivalent: "")
    row.setAccessibilityLabel(title)
    let list = NSMenu(title: title)
    list.autoenablesItems = false
    row.submenu = list
    menu.addItem(row)
    return row
  }

  /// 可点击操作项
  private func item(_ title: String, _ action: Selector, _ actions: StatusMenuActionHandlers,
                    value: Any? = nil, image: [String]? = nil) -> NSMenuItem {
    let row = NSMenuItem(title: abbreviatedMenuText(title), action: action, keyEquivalent: "")
    row.target = actions.target
    row.representedObject = value
    row.toolTip = title
    row.setAccessibilityLabel(title)
    if let image { row.image = SFSymbol.image(image, description: title) }
    return row
  }
}
