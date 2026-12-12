import Cocoa

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private let lockService = InputSourceLockService()
  private let launchAtLoginService = LaunchAtLoginService()
  private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  private let menu = NSMenu()
  private let updateChecker = UpdateChecker()
  private var displayedPresentation: StatusBarPresentation?
  private var menuLoginStatus: LaunchAtLoginStatus?
  private var isRestarting = false
  private let menuBuilder = StatusMenuBuilder()
  private var menuActions: StatusMenuActionHandlers {
    StatusMenuActionHandlers(
      target: self,
      selectTarget: #selector(selectTarget(_:)),
      toggleLock: #selector(toggleLockQuickly),
      retry: #selector(retry),
      refresh: #selector(refresh),
      toggleCurrentAppExclusion: #selector(toggleCurrentAppExclusion(_:)),
      removeExcludedApp: #selector(removeExcludedApp(_:)),
      clearExcludedApps: #selector(clearExcludedApps),
      setAppRule: #selector(setAppRule(_:)),
      removeAppRule: #selector(removeAppRule(_:)),
      toggleCompatibility: #selector(toggleCompatibility),
      toggleLaunchAtLogin: #selector(toggleLaunchAtLogin(_:)),
      openLoginItemsSettings: #selector(openLoginItemsSettings),
      restart: #selector(restart),
      about: #selector(about),
      quit: #selector(quit)
    )
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    menu.delegate = self
    menu.autoenablesItems = false
    if let button = statusItem.button {
      button.target = self
      button.action = #selector(handleStatusBarButtonClick(_:))
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    _ = lockService.observe { [weak self] snapshot in
      self?.render(snapshot)
    }
    lockService.start()
    render(lockService.snapshot)
  }

  func applicationWillTerminate(_ notification: Notification) {
    lockService.stop()
  }

  func menuWillOpen(_ menu: NSMenu) {
    let snapshot = lockService.refresh()
    let login = launchAtLoginService.status
    menuLoginStatus = login
    let state = AppViewState(snapshot: snapshot, launchAtLoginStatus: login)
    updateStatusButton(using: state.presentation)
    menuBuilder.rebuild(menu: menu, using: state, actions: menuActions)
  }

  func menuDidClose(_ menu: NSMenu) {
    menuLoginStatus = nil
    statusItem.menu = nil
  }

  private func render(_ snapshot: LockSnapshot) {
    if let login = menuLoginStatus {
      let state = AppViewState(snapshot: snapshot, launchAtLoginStatus: login)
      updateStatusButton(using: state.presentation)
      menuBuilder.updateInformation(menu: menu, using: state)
    } else {
      updateStatusButton(using: StatusBarPresentation(snapshot: snapshot))
    }
  }

  private func updateStatusButton(using presentation: StatusBarPresentation) {
    guard let button = statusItem.button, displayedPresentation != presentation else { return }
    let needsImageUpdate = displayedPresentation?.lockStatus != presentation.lockStatus
    displayedPresentation = presentation
    button.toolTip = presentation.toolTip
    button.setAccessibilityLabel(presentation.accessibilityLabel)
    if needsImageUpdate {
      // 极端兜底：如果所有 SF Symbol 均不可用，用应用图标（非模板）。
      button.image = SFSymbol.statusImage(for: presentation.lockStatus) ?? NSImage(named: NSImage.applicationIconName)
      button.imagePosition = .imageOnly
      button.contentTintColor = nil
    }
  }

  @objc private func handleStatusBarButtonClick(_ sender: NSStatusBarButton) {
    guard !isRestarting else { return }
    let event = NSApp.currentEvent
    let action = StatusBarClickAction.resolve(
      eventType: event?.type,
      modifierFlags: event?.modifierFlags ?? []
    )
    switch action {
    case .toggleLock: toggleLockQuickly()
    case .openMenu: openStatusMenu()
    }
  }

  private func openStatusMenu() {
    statusItem.menu = menu
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
  }

  @objc private func toggleLockQuickly() {
    let state = lockService.isEnabled ? lockService.snapshot : lockService.refresh()
    switch state.quickCommand {
    case .unlock: lockService.isEnabled = false
    case .resume: lockService.resume()
    case .choose: openStatusMenu()
    }
  }

  @objc private func retry() { lockService.retry() }

  @objc private func refresh() { render(lockService.refresh()) }

  @objc private func selectTarget(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String else { return }
    let state = lockService.snapshot
    if state.globalTargetID == id && state.isEnabled {
      // 已锁定到此项 → 解锁
      lockService.isEnabled = false
    } else if state.source(id) != nil {
      // 锁定到新目标（不替换当前应用已有的专属规则）
      lockService.lock(to: id, reason: "selectTarget")
    }
  }

  @objc private func toggleCurrentAppExclusion(_ sender: NSMenuItem) {
    guard let app = sender.representedObject as? RunningAppInfo,
          lockService.snapshot.frontmostApp?.bundleIdentifier == app.bundleIdentifier else { return }
    lockService.toggleExclusion(for: app)
  }

  @objc private func setAppRule(_ sender: NSMenuItem) {
    guard let choice = sender.representedObject as? AppRuleChoice else { return }
    let state = lockService.snapshot
    guard state.frontmostApp?.bundleIdentifier == choice.app.bundleIdentifier,
          choice.targetID == nil || state.source(choice.targetID) != nil else { return }
    lockService.setRule(choice.targetID, for: choice.app)
  }

  @objc private func removeAppRule(_ sender: NSMenuItem) {
    guard let app = sender.representedObject as? RunningAppInfo else { return }
    lockService.removeRule(for: app)
  }

  @objc private func removeExcludedApp(_ sender: NSMenuItem) {
    guard let bundleID = sender.representedObject as? String else { return }
    lockService.removeExcludedApp(bundleIdentifier: bundleID)
  }

  @objc private func clearExcludedApps() {
    let alert = NSAlert()
    alert.messageText = "清空全部应用例外？"
    alert.informativeText = "这些应用将恢复使用各自的专属输入法或全局输入法。"
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "清空例外")
    if alert.runModal() == .alertSecondButtonReturn { lockService.clearExcludedApps() }
  }

  @objc private func toggleCompatibility() {
    #if !IMELOCKER_PUBLIC_ONLY
    lockService.useCompatibility.toggle()
    #endif
  }

  @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
    do {
      try launchAtLoginService.setEnabled(!launchAtLoginService.status.isRegistered)
    } catch {
      AlertPresenter.show(title: "无法设置登录启动", message: error.localizedDescription)
    }
  }

  @objc private func openLoginItemsSettings() {
    launchAtLoginService.openSystemLoginItemsSettings()
  }

  @objc private func restart() {
    guard !isRestarting else { return }
    guard let bundleURL = relaunchBundleURL() else {
      AlertPresenter.show(title: "无法重启应用", message: "没有找到可用于重启的应用包，请先重新运行“输入法锁定”。")
      return
    }
    // 在新进程出现前先停掉唯一写入者，不把暂停重启误存为用户主动解锁。
    isRestarting = true
    statusItem.button?.isEnabled = false
    lockService.stop()
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.arguments = [AppConstants.relaunchArgument]
    NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { [weak self] application, error in
      let success = application != nil && error == nil
      let detail = error?.localizedDescription ?? "未能启动应用"
      DispatchQueue.main.async {
        guard let self else { return }
        if success {
          NSApplication.shared.terminate(nil)
        } else {
          self.isRestarting = false
          self.statusItem.button?.isEnabled = true
          self.lockService.start()
          self.render(self.lockService.snapshot)
          AlertPresenter.show(title: "无法重启应用", message: "启动新实例失败：\(detail)")
        }
      }
    }
  }

  @objc private func about() {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    let alert = NSAlert()
    alert.messageText = AppConstants.displayName
    alert.informativeText = """
      版本 \(version) (\(build))
      自动恢复系统输入源，不控制输入法内部的中英文模式。

      本机诊断 · \(lockService.snapshot.diagnostics.summary)

      点击「检查更新」才会联系 GitHub，不发送诊断数据。
      """
    alert.addButton(withTitle: "好")
    alert.addButton(withTitle: "检查更新")
    NSApp.activate(ignoringOtherApps: true)
    if alert.runModal() == .alertSecondButtonReturn { checkForUpdates(currentVersion: version) }
  }

  private func checkForUpdates(currentVersion: String) {
    let alert = NSAlert()
    alert.messageText = "正在检查更新…"
    alert.informativeText = "当前版本 \(currentVersion)"
    alert.addButton(withTitle: "关闭")
    alert.addButton(withTitle: "查看发布页")
    updateChecker.check { [weak alert] latest in
      guard let alert else { return }
      if let latest, ReleaseVersion(currentVersion) != nil {
        alert.messageText = ReleaseVersion.isNewer(latest, than: currentVersion)
          ? "有新版本 \(latest)" : "当前已是最新版本"
      } else {
        alert.messageText = "暂时无法检查更新"
      }
      alert.layout()
    }
    if alert.runModal() == .alertSecondButtonReturn {
      NSWorkspace.shared.open(AppConstants.latestReleasePageURL)
    }
  }

  @objc private func quit() { NSApplication.shared.terminate(nil) }

  private func relaunchBundleURL() -> URL? {
    let fileManager = FileManager.default
    let currentBundleURL = Bundle.main.bundleURL
    let parentDirectoryURL = currentBundleURL.deletingLastPathComponent()
    let candidateURLs = [
      currentBundleURL,
      parentDirectoryURL.appendingPathComponent("\(AppConstants.displayName).app"),
      parentDirectoryURL.appendingPathComponent("\(AppConstants.legacyDisplayName).app"),
    ]
    return candidateURLs.first { url in
      url.pathExtension == "app" && fileManager.fileExists(atPath: url.path)
        && Bundle(url: url)?.executableURL.map { fileManager.isExecutableFile(atPath: $0.path) } == true
    }
  }
}
