import Cocoa

@MainActor
private final class MenuActionProbe: NSObject {
  var selectedID: String?
  var toggledApp: RunningAppInfo?
  var removedBundleID: String?
  var clearedExclusions = false
  var chosenRule: AppRuleChoice?
  var removedApp: RunningAppInfo?
  var retries = 0
  var toggles = 0
  @objc func select(_ sender: NSMenuItem) { selectedID = sender.representedObject as? String }
  @objc func toggleAppExclusion(_ sender: NSMenuItem) { toggledApp = sender.representedObject as? RunningAppInfo }
  @objc func removeExcludedApp(_ sender: NSMenuItem) { removedBundleID = sender.representedObject as? String }
  @objc func clearExcludedApps() { clearedExclusions = true }
  @objc func setRule(_ sender: NSMenuItem) { chosenRule = sender.representedObject as? AppRuleChoice }
  @objc func removeRule(_ sender: NSMenuItem) { removedApp = sender.representedObject as? RunningAppInfo }
  @objc func retry() { retries += 1 }
  @objc func refresh() {}
  @objc func toggleLock() { toggles += 1 }
  @objc func toggleCompatibility() {}
  @objc func toggle(_ sender: NSMenuItem) {}
  @objc func settings() {}
  @objc func restart() {}
  @objc func about() {}
  @objc func quit() {}
}

@MainActor
func runMenuTests(lockService: InputSourceLockService) {
  func require(_ condition: Bool, _ message: String) {
    if !condition { fatalError("FAIL: \(message)") }
  }

  NSApplication.shared.setActivationPolicy(.prohibited)
  let probe = MenuActionProbe()
  let actions = StatusMenuActionHandlers(
    target: probe,
    selectTarget: #selector(MenuActionProbe.select(_:)),
    toggleLock: #selector(MenuActionProbe.toggleLock),
    retry: #selector(MenuActionProbe.retry),
    refresh: #selector(MenuActionProbe.refresh),
    toggleCurrentAppExclusion: #selector(MenuActionProbe.toggleAppExclusion(_:)),
    removeExcludedApp: #selector(MenuActionProbe.removeExcludedApp(_:)),
    clearExcludedApps: #selector(MenuActionProbe.clearExcludedApps),
    setAppRule: #selector(MenuActionProbe.setRule(_:)),
    removeAppRule: #selector(MenuActionProbe.removeRule(_:)),
    toggleCompatibility: #selector(MenuActionProbe.toggleCompatibility),
    toggleLaunchAtLogin: #selector(MenuActionProbe.toggle(_:)),
    openLoginItemsSettings: #selector(MenuActionProbe.settings),
    restart: #selector(MenuActionProbe.restart),
    about: #selector(MenuActionProbe.about),
    quit: #selector(MenuActionProbe.quit)
  )
  let builder = StatusMenuBuilder()
  let initial = lockService.sample()
  for status: LaunchAtLoginStatus in [.enabled, .disabled, .requiresApproval, .unsupported, .notFound] {
    let state = AppViewState(snapshot: initial, launchAtLoginStatus: status)
    let menu = NSMenu()
    builder.rebuild(menu: menu, using: state, actions: actions)
    require(menu.items.first?.view is MenuStatusView, "status uses readable information view")
    let toggle = menu.items.first { $0.action == actions.toggleLaunchAtLogin }!
    require(toggle.title.contains("登录时启动"), "login wording")
    require(toggle.image == nil && toggle.onStateImage != nil && toggle.offStateImage != nil,
            "single circular indicator preserves native state")
    require(toggle.isEnabled == (status != .unsupported && status != .notFound), "unsupported login stays disabled")
    if status == .requiresApproval {
      require(status.isRegistered && !status.isEffectivelyEnabled, "pending registration is not approved")
      require(toggle.state == .mixed && toggle.title.contains("待批准"), "approval is visible")
      require(menu.items.contains { $0.action == actions.openLoginItemsSettings }, "approval settings action")
    }
    #if IMELOCKER_PUBLIC_ONLY
    require(!menu.items.contains { $0.action == actions.toggleCompatibility }, "public build has no compatibility control")
    #else
    require(menu.items.contains { $0.action == actions.toggleCompatibility }, "optional compatibility switch")
    #endif
    require(menu.items.last?.keyEquivalent == "q", "quit shortcut preserved")
  }

  let terminal = RunningAppInfo(bundleIdentifier: "com.apple.Terminal", localizedName: "Terminal")
  let safari = RunningAppInfo(bundleIdentifier: "com.apple.Safari", localizedName: "Safari")
  let longName = String(repeating: "超长输入法名称", count: 10)
  let ime = InputSource(id: "test.ime", name: longName)
  let abc = InputSource(id: "test.abc", name: "ABC")
  func view(_ status: LockStatus, app: RunningAppInfo, exclusions: [RunningAppInfo] = [],
            rules: [AppRule] = [], globalID: String? = "test.ime") -> AppViewState {
    let effective = rules.first { $0.app.bundleIdentifier == app.bundleIdentifier }?.targetID ?? globalID
    let current: InputSource? = switch status {
    case .unknown: nil
    case .locked, .targetUnavailable: ime
    default: abc
    }
    let match: SourceMatch
    if status == .ambiguous { match = .ambiguous }
    else if current == nil || effective == nil { match = .unknown }
    else { match = current?.id == effective ? .exact : .different }
    let snapshot = LockSnapshot(
      isEnabled: status != .disabled,
      targetID: effective, globalTargetID: globalID,
      current: current, sources: status == .targetUnavailable ? [abc] : [ime, abc],
      frontmostApp: app, excludedApps: exclusions, rules: rules,
      status: status, match: match, useCompatibility: false, diagnostics: .init()
    )
    return AppViewState(snapshot: snapshot, launchAtLoginStatus: .disabled)
  }

  require(Set(SFSymbol.statusCandidates(for: .restoring)).isDisjoint(with: SFSymbol.statusCandidates(for: .targetUnavailable)),
          "recovery and warning symbols remain distinct without color, even after fallback")
  for name in [NSAppearance.Name.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
    guard let appearance = NSAppearance(named: name) else { continue }
    appearance.performAsCurrentDrawingAppearance {
      require(SFSymbol.statusImage(for: .failed) != nil && SFSymbol.statusImage(for: .waiting) != nil,
              "high-contrast appearances retain failure and wait symbols")
    }
  }

  var previews: [(String, AppViewState)] = []
  let statuses: [LockStatus] = [.locked, .paused, .pausedForApp, .restoring, .targetUnavailable, .noTarget,
                                .disabled, .waiting, .verifying, .unknown, .ambiguous, .failed]
  for status in statuses {
    let excluded = status == .pausedForApp ? [terminal] : []
    let state = view(status, app: terminal, exclusions: excluded, globalID: status == .noTarget ? nil : ime.id)
    let menu = NSMenu()
    builder.rebuild(menu: menu, using: state, actions: actions)
    require(SFSymbol.statusImage(for: status) != nil, "missing status image: \(status)")
    require(state.presentation.toolTip.contains(state.menuStatusTitle), "menu, VoiceOver and tooltip share one title")
    if [.unknown, .targetUnavailable, .ambiguous].contains(status) {
      require(!state.presentation.accessibilityLabel.contains("非锁定目标"), "no invented mismatch")
      require(!state.presentation.toolTip.contains("非锁定目标"), "no invented tooltip mismatch")
    }
    if status == .targetUnavailable {
      require(state.snapshot.match == .exact, "target disappears before current reading changes")
      require(menu.items.first { $0.action == actions.refresh }?.isHidden == false, "refresh is available")
    }
    if status == .noTarget {
      require(state.snapshot.quickCommand == .choose, "first right-click opens source picker")
      require(menu.items.first { $0.action == actions.toggleLock }?.isHidden == true, "no empty lock toggle")
      require(!state.snapshot.canResume && state.selectionHint.contains("推荐当前输入法：ABC"), "unconfirmed recommendation")
    }
    if [.paused, .pausedForApp, .targetUnavailable].contains(status) {
      require(state.snapshot.quickCommand == .unlock, "manual unlock remains available")
    }
    let activeSource = menu.items.first { $0.representedObject as? String == "test.ime" }
    if status == .targetUnavailable {
      require(activeSource == nil, "removed target not actionable")
    } else {
      let source = activeSource!
      require(source.image == nil && source.onStateImage != nil, "no duplicated checkmark")
      require(source.state == (state.activeTargetInputSourceID == ime.id ? .on : .off), "unlocked item not checked")
      require(source.title.count < longName.count && source.toolTip == longName,
              "long names stay compact with a full-name tooltip")
      require(source.accessibilityLabel() == longName, "accessibility keeps full source name")
      require(source.action == actions.selectTarget && source.isEnabled, "long name remains selectable")
      probe.selectedID = nil
      menu.performActionForItem(at: menu.index(of: source))
      require(probe.selectedID == "test.ime", "native menu selection delivers the source ID")
    }
    let retry = menu.items.first { $0.action == actions.retry }!
    require(retry.isHidden == (status != .failed), "retry only after failure")
    if status == .failed {
      menu.performActionForItem(at: menu.index(of: retry))
      let unlock = menu.items.first { $0.action == actions.toggleLock }!
      require(!unlock.isHidden && unlock.title.contains("解锁"), "failure has an escape hatch")
      menu.performActionForItem(at: menu.index(of: unlock))
      require(probe.retries == 1 && probe.toggles == 1, "native retry and unlock actions")
    }
    let excludeItem = menu.items.first { $0.action == actions.toggleCurrentAppExclusion }!
    require(excludeItem.state == (status == .pausedForApp ? .on : .off), "app exclusion toggle reflects current app")
    let submenu = menu.items.first { $0.title.hasPrefix("例外应用") }?.submenu
    require((submenu != nil) == (status == .pausedForApp), "excluded apps submenu appears only when non-empty")
    if let submenu {
      let removeItem = submenu.items.first { $0.action == actions.removeExcludedApp }!
      submenu.performActionForItem(at: submenu.index(of: removeItem))
      require(probe.removedBundleID == terminal.bundleIdentifier, "submenu removes excluded bundle ID")
    }
    let header = menu.items.first!.view as! MenuStatusView
    let labels = header.subviews.compactMap { $0 as? NSTextField }
    require(labels.allSatisfy { $0.isEnabled && $0.frame.maxX <= header.bounds.width }, "readable labels fit header")
    require(labels.first?.stringValue == state.menuStatusTitle, "correct status text")
    require(labels.last?.stringValue == state.presentation.inputSourceDetailLine, "shared source detail")
    let updated = view(.disabled, app: terminal, exclusions: excluded)
    builder.updateInformation(menu: menu, using: updated)
    if let source = activeSource {
      require(source.state == .off, "unlocking clears active menu item state")
      require(menu.items.contains { $0 === source }, "refresh preserves native action items")
    }
    require(excludeItem.state == (status == .pausedForApp ? .on : .off), "open-menu update preserves app exclusion state")
    require(labels.first?.stringValue == updated.menuStatusTitle && menu.items.first?.title == updated.menuStatusTitle,
            "open-menu header refreshes")
    previews.append((state.menuStatusTitle, state))
  }

  // R10: a new frontmost application cannot silently retarget a live menu command.
  let pinnedMenu = NSMenu()
  let safariState = view(.locked, app: safari, exclusions: [terminal])
  builder.rebuild(menu: pinnedMenu, using: safariState, actions: actions)
  let pausedTerminal = view(.pausedForApp, app: terminal, exclusions: [terminal])
  builder.updateInformation(menu: pinnedMenu, using: pausedTerminal)
  let pinned = pinnedMenu.items.first { $0.action == actions.toggleCurrentAppExclusion }!
  require(pinned.title.contains("Safari") && pinned.accessibilityLabel()?.contains("Safari") == true,
          "pinned title and VoiceOver identify Safari")
  require(pinned.representedObject as? RunningAppInfo == safari && !pinned.isEnabled && pinned.state == .off,
          "never display Terminal's exclusion against Safari")
  let branch = pinnedMenu.items.first { $0.identifier?.rawValue == "currentAppRule" }!
  require(!branch.isEnabled && branch.submenu!.items.filter { $0.action == actions.setAppRule }.allSatisfy { !$0.isEnabled },
          "stale app submenu commands disabled too")

  let staleMenu = NSMenu()
  builder.rebuild(menu: staleMenu, using: safariState, actions: actions)
  let staleSource = staleMenu.items.first { $0.representedObject as? String == ime.id }!
  let staleBranch = staleMenu.items.first { $0.identifier?.rawValue == "currentAppRule" }!
  let staleChoice = staleBranch.submenu!.items.first { ($0.representedObject as? AppRuleChoice)?.targetID == ime.id }!
  builder.updateInformation(menu: staleMenu, using: view(.targetUnavailable, app: safari))
  require(!staleSource.isEnabled && !staleChoice.isEnabled, "removed source disabled globally and per app")

  let rules = [AppRule(app: terminal, targetID: ime.id), AppRule(app: safari, targetID: abc.id)]
  let pausedRule = view(.pausedForApp, app: terminal, exclusions: [terminal], rules: rules)
  require(pausedRule.selectionHint.contains("暂停"), "app exclusion takes precedence over stored app target")
  let pausedMenu = NSMenu()
  builder.rebuild(menu: pausedMenu, using: pausedRule, actions: actions)
  let pausedOptions = pausedMenu.items.first { $0.identifier?.rawValue == "currentAppRule" }!.submenu!
  require(pausedOptions.items.filter { $0.action == actions.setAppRule }.allSatisfy { $0.state == .off },
          "paused application must not check the stored app target as active")
  let custom = view(.restoring, app: terminal, rules: rules, globalID: abc.id)
  let customMenu = NSMenu()
  builder.rebuild(menu: customMenu, using: custom, actions: actions)
  require(custom.activeTargetInputSourceID == abc.id && custom.presentation.targetInputSourceName == ime.name,
          "global selection and effective app target remain distinct")
  let options = customMenu.items.first { $0.identifier?.rawValue == "currentAppRule" }!.submenu!
  let choice = options.items.first { ($0.representedObject as? AppRuleChoice)?.targetID == ime.id }!
  require(choice.state == .on, "app-specific target checked")
  options.performActionForItem(at: options.index(of: choice))
  require(probe.chosenRule?.app == terminal && probe.chosenRule?.targetID == ime.id, "app-specific target delivered")
  options.performActionForItem(at: 0)
  require(probe.chosenRule?.app == terminal && probe.chosenRule?.targetID == nil, "restore global action")
  let savedRules = customMenu.items.first { $0.title.hasPrefix("专属输入法") }!.submenu!
  let remove = savedRules.items.first { $0.representedObject as? RunningAppInfo == safari }!
  savedRules.performActionForItem(at: savedRules.index(of: remove))
  require(probe.removedApp == safari, "other app rules independently removable")
  let appOnly = view(.disabled, app: safari, rules: rules, globalID: nil)
  require(appOnly.snapshot.quickCommand == .resume, "valid app-specific target can resume without a global target")
  require(view(.disabled, app: safari, globalID: "missing").snapshot.quickCommand == .choose,
          "missing saved target opens menu rather than activating a broken lock")

  if let directory = ProcessInfo.processInfo.environment["IMELOCKER_MENU_PREVIEW_DIR"] {
    try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
      let appearance = NSAppearance(named: appearanceName)!
      appearance.performAsCurrentDrawingAppearance {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: previews.count * 90))
        host.appearance = appearance
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        for (index, entry) in previews.enumerated() {
          let header = MenuStatusView(state: entry.1)
          header.frame.origin.y = CGFloat((previews.count - index - 1) * 90)
          host.addSubview(header)
        }
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to:
          URL(fileURLWithPath: directory).appendingPathComponent("menu-status-\(name).png"))
      }
    }
  }
  print("PASS: 12 menu states, shared snapshot, pinned app identity, rules, retry, login, native actions")
}
