import Cocoa
import Carbon

// Keep the integration boundary while the UI and tests move to snapshots.
typealias InputSourceLockService = LockCoordinator

/// One owner of user intent, timers and effects. System callbacks are serialized
/// even when a compatibility request spins a nested run loop.
@MainActor
final class LockCoordinator: NSObject {
  private let preferences: LockPreferences
  private let system: InputSourceSystem
  private let systemCenter: DistributedNotificationCenter
  private let workspace: NotificationCenter
  private let front: FrontmostAppProvider
  private let activity: UserActivityProvider
  private let clock: LockScheduling
  private var catalog: [InputSource]?
  private var catalogLoaded = false
  private var started = false
  private var stopped = false
  private var suspended: Bool { stopped || !pauses.isEmpty }
  private var pauses: Set<Notification.Name> = []
  private var lastKnown: Context?
  private var staleReads = 0
  private var handlers: [UUID: (LockSnapshot) -> Void] = [:]
  private var lastSnapshot: LockSnapshot?
  private var diagnostics = LockDiagnostics()
  private var history = AttemptHistory()
  private var revision = 0
  private var context: Context?
  private var unknownReads = 0
  private var jobs: [Job: LockTicket] = [:]
  private var deadlines: [Job: TimeInterval] = [:]
  private var pending: [Signal] = []
  private var processing = false

  private enum Job: Hashable { case evaluate, verify, stability, watchdog }
  private enum Signal: Equatable {
    case publishOnly, notification, evaluate, verify
    case command(revision: Int, context: Context)
  }
  private struct Context: Equatable {
    let bundle: String?
    let pid: Int32?
    let target: String?
    let excluded: Bool
    let enabled: Bool
  }
  private struct Observation {
    let current: InputSource?
    let app: RunningAppInfo?
    let context: Context
    let facts: LockFacts
  }

  init(defaults: UserDefaults = .standard, system: InputSourceSystem = CarbonInputSourceSystem(),
       notificationCenter: DistributedNotificationCenter = .default(),
       workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
       frontmostAppProvider: FrontmostAppProvider = WorkspaceFrontmostAppProvider(),
       userActivityProvider: UserActivityProvider = CoreGraphicsUserActivityProvider(),
       clock: LockScheduling = UptimeScheduler()) {
    if defaults === UserDefaults.standard,
       let old = defaults.persistentDomain(forName: AppConstants.legacyBundleIdentifier) {
      Self.migrateLegacyDefaults(from: old, to: defaults)
    }
    preferences = LockPreferences(defaults)
    self.system = system
    systemCenter = notificationCenter
    workspace = workspaceNotificationCenter
    front = frontmostAppProvider
    activity = userActivityProvider
    self.clock = clock
    super.init()
  }

  static func migrateLegacyDefaults(from legacy: [String: Any], to defaults: UserDefaults) {
    guard defaults.object(forKey: "enabled") == nil,
          defaults.object(forKey: "targetInputSourceID") == nil else { return }
    if let enabled = legacy["enabled"] as? Bool { defaults.set(enabled, forKey: "enabled") }
    if let target = legacy["targetInputSourceID"] as? String { defaults.set(target, forKey: "targetInputSourceID") }
  }

  var isEnabled: Bool {
    get { preferences.enabled }
    set {
      guard preferences.enabled != newValue else { return }
      preferences.enabled = newValue
      intentChanged(explicit: false)
    }
  }
  var useCompatibility: Bool {
    get { preferences.compatibility }
    set {
      guard preferences.compatibility != newValue else { return }
      preferences.compatibility = newValue
      intentChanged(explicit: false)
    }
  }
  var targetInputSourceID: String? {
    get { preferences.target }
    set {
      guard preferences.target != newValue else { return }
      preferences.target = newValue
      intentChanged(explicit: false)
    }
  }

  func lock(to targetID: String, reason: String) {
    guard !targetID.isEmpty else { return }
    preferences.target = targetID
    preferences.enabled = true
    intentChanged(explicit: true, requiredTarget: targetID)
  }
  func resume() {
    preferences.enabled = true
    intentChanged(explicit: true)
  }
  func retry() {
    guard isEnabled else { return }
    catalogLoaded = false
    intentChanged(explicit: true)
  }

  private func intentChanged(explicit: Bool, requiredTarget: String? = nil) {
    resetContext()
    if started && isEnabled { scheduleWatchdog() }
    else { cancel(.watchdog) }
    guard explicit else { submit(.notification); return }
    let app = front.frontmostApp()
    let key = makeContext(app)
    if requiredTarget == nil || requiredTarget == key.target {
      submit(.command(revision: revision, context: key))
    } else { submit(.notification) }
  }

  func excludedApps() -> [RunningAppInfo] { preferences.excludedApps }
  func setAppExcluded(_ excluded: Bool, app: RunningAppInfo) {
    guard preferences.isExcluded(app) != excluded else { return }
    preferences.exclude(excluded, app: app)
    changedRule(for: app)
  }
  func toggleExclusion(for app: RunningAppInfo) { setAppExcluded(!preferences.isExcluded(app), app: app) }
  func removeExcludedApp(bundleIdentifier id: String) {
    setAppExcluded(false, app: RunningAppInfo(bundleIdentifier: id, localizedName: id))
  }
  func clearExcludedApps() {
    guard !preferences.excluded.isEmpty else { return }
    let affectsCurrent = preferences.isExcluded(front.frontmostApp())
    preferences.clearExclusions()
    if affectsCurrent { intentChanged(explicit: false) }
    else { submit(.publishOnly) }
  }
  func setRule(_ target: String?, for app: RunningAppInfo) {
    guard !app.bundleIdentifier.isEmpty, target?.isEmpty != true else { return }
    guard preferences.targets[app.bundleIdentifier] != target || preferences.isExcluded(app) else { return }
    preferences.setRule(target, app: app)
    changedRule(for: app)
  }
  func removeRule(for app: RunningAppInfo) {
    guard preferences.targets[app.bundleIdentifier] != nil else { return }
    preferences.removeRule(for: app)
    changedRule(for: app)
  }
  private func changedRule(for app: RunningAppInfo) {
    if front.frontmostApp()?.bundleIdentifier == app.bundleIdentifier {
      // Configuration changes are never direct user commands to change the source.
      intentChanged(explicit: false)
    } else { submit(.publishOnly) }
  }

  func start() {
    guard !started else { return }
    started = true
    stopped = false
    pauses.removeAll()
    catalogLoaded = false
    for (name, selector) in [
      (kTISNotifySelectedKeyboardInputSourceChanged as String, #selector(sourceChanged(_:))),
      (kTISNotifyEnabledKeyboardInputSourcesChanged as String, #selector(listChanged(_:)))
    ] {
      systemCenter.addObserver(self, selector: selector, name: Notification.Name(name), object: nil,
                               suspensionBehavior: .deliverImmediately)
    }
    workspace.addObserver(self, selector: #selector(sourceChanged(_:)),
                          name: NSWorkspace.didActivateApplicationNotification, object: nil)
    for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                 NSWorkspace.sessionDidBecomeActiveNotification] {
      workspace.addObserver(self, selector: #selector(wake(_:)), name: name, object: nil)
    }
    for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                 NSWorkspace.sessionDidResignActiveNotification] {
      workspace.addObserver(self, selector: #selector(sleep(_:)), name: name, object: nil)
    }
    intentChanged(explicit: false)
  }
  func stop() {
    started = false
    stopped = true
    pending.removeAll()
    resetContext()
    cancel(.watchdog)
    workspace.removeObserver(self)
    systemCenter.removeObserver(self)
  }

  @objc private func sourceChanged(_ notification: Notification) { submit(.notification) }
  @objc private func listChanged(_ notification: Notification) {
    catalogLoaded = false
    submit(.notification)
  }
  @objc private func sleep(_ notification: Notification) {
    guard pauses.insert(notification.name).inserted else { return }
    cancel(.watchdog)
    invalidateJobs()
    submit(.publishOnly)
  }
  @objc private func wake(_ notification: Notification) {
    switch notification.name {
    case NSWorkspace.didWakeNotification: pauses.remove(NSWorkspace.willSleepNotification)
    case NSWorkspace.screensDidWakeNotification: pauses.remove(NSWorkspace.screensDidSleepNotification)
    case NSWorkspace.sessionDidBecomeActiveNotification: pauses.remove(NSWorkspace.sessionDidResignActiveNotification)
    default: return
    }
    guard !suspended else { return }
    catalogLoaded = false
    scheduleWatchdog()
    submit(.notification)
  }

  // All automatic events use the same conservative quiet window. Coalescing
  // preserves the earliest evaluation: a stream of notifications cannot starve it.
  private func schedule(_ job: Job, after delay: TimeInterval, tolerance: TimeInterval = 0) {
    guard started, !suspended, isEnabled else { return }
    let due = clock.now + max(0.001, delay)
    if let previous = deadlines[job], previous <= due { return }
    deadlines[job] = due
    jobs[job] = clock.schedule(after: max(0.001, delay), tolerance: tolerance) { [weak self] in
      guard let self, self.deadlines[job] == due else { return }
      self.cancel(job)
      guard self.started, !self.suspended, self.isEnabled else { return }
      switch job {
      case .watchdog:
        self.scheduleWatchdog()
        if self.catalog == nil || self.lastSnapshot?.status == .targetUnavailable ||
           self.lastSnapshot?.status == .ambiguous { self.catalogLoaded = false }
        self.submit(.evaluate)
      case .evaluate: self.submit(.evaluate)
      case .verify, .stability: self.submit(.verify)
      }
    }
  }
  private func scheduleWatchdog() {
    schedule(.watchdog, after: 5, tolerance: 0.5)
  }
  private func cancel(_ job: Job) {
    deadlines[job] = nil
    jobs[job] = nil
  }
  private func resetContext() {
    invalidateJobs()
    lastKnown = nil
    history = AttemptHistory()
  }
  private func invalidateJobs() {
    revision &+= 1
    context = nil
    staleReads = 0
    unknownReads = 0
    cancel(.evaluate)
    cancel(.verify)
    cancel(.stability)
  }

  private func loadCatalog() {
    guard !catalogLoaded else { return }
    catalog = system.readCatalog()
    catalogLoaded = true
    if let catalog { preferences.migrateIfUnambiguous(catalog) }
  }
  private func makeContext(_ app: RunningAppInfo?) -> Context {
    Context(bundle: app?.bundleIdentifier, pid: app?.pid, target: preferences.resolve(app),
            excluded: preferences.isExcluded(app), enabled: isEnabled)
  }
  private func observeSystem() -> Observation {
    LockTrace.measure("Observe") { sampleSystem() }
  }
  private func sampleSystem() -> Observation {
    loadCatalog()
    let app = front.frontmostApp()
    let source = system.currentInputSource()
    let target = preferences.resolve(app)
    let option = catalog?.first { $0.id == target }
    let multiple = target.map { id in catalog?.contains { $0.parentID == id } ?? false } ?? false
    let availability: Availability = catalog == nil ? .unknown :
      option != nil ? .ready : multiple ? .ambiguous : .unavailable
    let match: SourceMatch
    if let currentID = source?.id, let target {
      if currentID == target { match = .exact }
      else if option?.parentID == currentID || multiple { match = .ambiguous }
      else { match = .different }
    } else { match = .unknown }
    let key = makeContext(app)
    let active = key.enabled && match == .different && !key.excluded && !suspended
    let facts = LockFacts(enabled: key.enabled, hasTarget: target != nil,
      hasApp: app != nil && !suspended, excluded: key.excluded, secure: system.isSecureInputEnabled,
      availability: availability, match: match,
      idle: active ? activity.secondsSinceLastKeyboardActivity() : .infinity,
      mouseDown: active && activity.hasPressedMouseButtons,
      modifiers: active && activity.hasActiveModifierKeys)
    return Observation(current: source, app: app, context: key, facts: facts)
  }

  private func submit(_ signal: Signal) {
    pending.append(signal)
    guard !processing else { return }
    processing = true
    defer { processing = false }
    while !pending.isEmpty { process(pending.removeFirst()) }
  }

  private func process(_ signal: Signal) {
    let observation = observeSystem()
    let explicit: Bool
    if case let .command(version, intended) = signal {
      explicit = version == revision && intended == observation.context && intended.bundle != nil
    } else { explicit = false }
    if context != observation.context {
      // A gap in frontmost identity must invalidate commands but must not buy
      // the same process a fresh write budget.
      invalidateJobs()
      if observation.context.bundle != nil {
        if lastKnown != observation.context { history = AttemptHistory() }
        lastKnown = observation.context
      }
      context = observation.context
    }
    let now = clock.now
    let reliable = observation.facts.hasApp && observation.facts.availability == .ready
    history.observed(reliable ? observation.facts.match : .unknown, at: now)
    if let since = history.matchedSince {
      schedule(.stability, after: since + AttemptHistory.stability - now)
    } else { cancel(.stability) }
    let decision = LockTrace.measure("Decide") {
      LockPolicy.decide(observation.facts, history: history, now: now, explicit: explicit)
    }
    if decision.status != .unknown { unknownReads = 0 }
    if signal == .notification {
      if observation.context.target != nil { schedule(.evaluate, after: LockPolicy.debounce) }
    } else if signal != .publishOnly && !suspended {
      switch decision.action {
      case .hold: break
      case .readAfter(let delay):
        if decision.status == .unknown {
          if unknownReads < 2 {
            unknownReads += 1
            if catalog == nil { catalogLoaded = false }
            schedule(.verify, after: delay)
          }
        } else { schedule(.verify, after: delay) }
      case .reconsiderAfter(let delay): schedule(.evaluate, after: delay)
      case .write:
        if signal == .verify { schedule(.evaluate, after: 0.001) }
        else {
          request(observation, explicit: explicit)
          return
        }
      }
    }
    publish(view(observation, status: decision.status))
  }

  private func request(_ first: Observation, explicit: Bool) {
    guard let target = first.context.target, let app = first.app else { return }
    let before = revision
    var compatibility = useCompatibility
    while true {
      // A pending timer or a previous transport can never authorize a new write.
      let latest = observeSystem()
      guard revision == before, !suspended, latest.context == first.context,
            latest.current?.id == first.current?.id,
            LockPolicy.decide(latest.facts, history: history, now: clock.now, explicit: explicit).action == .write
      else { submit(.notification); return }
      let start = clock.now
      let outcome = LockTrace.measure("Request selection") {
        system.requestSelection(id: target, app: app, useCompatibility: compatibility)
      }
      let end = clock.now
      diagnostics.longestCallMS = max(diagnostics.longestCallMS, Int(max(0, end - start) * 1000))
      guard revision == before, !suspended else { submit(.publishOnly); return }
      switch outcome {
      case .unsupported where compatibility:
        // No send occurred. Re-check everything before attempting the public transport.
        compatibility = false
        continue
      case .unsupported, .staleContext:
        if staleReads < 2 {
          staleReads += 1
          schedule(.evaluate, after: 0.25)
        }
        publish(view(latest, status: .unknown))
        return
      case .unavailable:
        catalogLoaded = false
        submit(.publishOnly)
        return
      case .accepted, .uncertain, .failed:
        staleReads = 0
        diagnostics.requests += 1
        if outcome == .failed { diagnostics.failures += 1 }
        if outcome == .uncertain { diagnostics.uncertain += 1 }
        history.sent(at: end, verify: outcome != .failed)
        schedule(.verify, after: 0.12)
        submit(.verify)
        return
      }
    }
  }

  private func view(_ value: Observation, status: LockStatus) -> LockSnapshot {
    LockSnapshot(isEnabled: value.context.enabled, targetID: value.context.target,
      globalTargetID: preferences.target, current: value.current, sources: catalog ?? [],
      frontmostApp: value.app, excludedApps: preferences.excludedApps, rules: preferences.rules,
      status: status, match: value.facts.match, useCompatibility: useCompatibility, diagnostics: diagnostics)
  }
  private func publish(_ state: LockSnapshot) {
    guard lastSnapshot != state else { return }
    lastSnapshot = state
    LockTrace.measure("Publish snapshot") {
      for handler in Array(handlers.values) { handler(state) }
    }
  }

  var snapshot: LockSnapshot { lastSnapshot ?? sample() }
  func sample() -> LockSnapshot {
    let observation = observeSystem()
    let decision = LockPolicy.decide(observation.facts, history: context == observation.context ? history : AttemptHistory(), now: clock.now)
    return view(observation, status: decision.status)
  }
  @discardableResult func refresh() -> LockSnapshot {
    catalogLoaded = false
    submit(.publishOnly)
    return snapshot
  }
  @discardableResult func observe(_ handler: @escaping (LockSnapshot) -> Void) -> UUID {
    let id = UUID()
    handlers[id] = handler
    return id
  }
  @discardableResult func addStateChangeHandler(_ handler: @escaping () -> Void) -> UUID {
    observe { _ in handler() }
  }
  func removeStateChangeHandler(_ id: UUID) { handlers[id] = nil }
  var lockStatus: LockStatus { sample().status }
  func isCurrentInputSourceMatchingTarget() -> Bool { sample().match == .exact }
  @discardableResult func refreshSelectableInputSources() -> [InputSource] { refresh().sources }
  func enforceSync(reason: String) { submit(.evaluate) }
}
