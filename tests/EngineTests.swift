import Cocoa
import Carbon

@MainActor
private final class ManualClock: LockScheduling {
  private struct Event {
    let at: TimeInterval
    let job: @MainActor () -> Void
  }
  private var queue: [Int: Event] = [:]
  private var serial = 0
  var now: TimeInterval = 0

  func schedule(after delay: TimeInterval, tolerance: TimeInterval,
                _ job: @escaping @MainActor () -> Void) -> LockTicket {
    serial += 1
    let id = serial
    queue[id] = Event(at: now + delay, job: job)
    return LockTicket { [weak self] in self?.queue[id] = nil }
  }

  func advance(_ seconds: Double) {
    let end = now + seconds
    var limit = 10000
    while let next = queue.min(by: { ($0.value.at, $0.key) < ($1.value.at, $1.key) }),
          next.value.at <= end {
      limit -= 1
      precondition(limit > 0, "scheduler did not yield")
      now = next.value.at
      queue[next.key] = nil
      next.value.job()
    }
    now = end
  }
}

@MainActor
private final class SimulatedSystem: InputSourceSystem {
  let abc = InputSource(id: "abc", name: "ABC")
  let ime = InputSource(id: "ime", name: "IME")
  var current: InputSource?
  var catalog: [InputSource]?
  var autoApply = true
  var result = SwitchOutcome.accepted
  var onRequest: (() -> Void)?
  var beforeRead: (() -> Void)?
  var ids = [String]()
  var paths = [Bool]()
  var times = [Double]()
  var reads = 0
  var lists = 0
  var isSecureInputEnabled = false
  let clock: ManualClock
  init(_ clock: ManualClock) {
    self.clock = clock
    current = abc
    catalog = [abc, ime]
  }
  func selectableInputSources() -> [InputSource] { readCatalog() ?? [] }
  func readCatalog() -> [InputSource]? { lists += 1; return catalog }
  func currentInputSource() -> InputSource? {
    reads += 1
    beforeRead?()
    return current
  }
  func selectInputSource(id: String) -> OSStatus? { fatalError("unverified write") }
  func requestSelection(id: String, app: RunningAppInfo, useCompatibility: Bool) -> SwitchOutcome {
    ids.append(id)
    times.append(clock.now)
    paths.append(useCompatibility)
    let response = result
    if autoApply && response == .accepted { current = catalog?.first { $0.id == id } }
    onRequest?()
    return response
  }
}

@MainActor
private final class Scenario {
  let clock = ManualClock()
  let events = TestDistributedCenter()
  let workspace = NotificationCenter()
  let front = FakeFrontmostAppProvider()
  let activity = FakeUserActivityProvider()
  let system: SimulatedSystem
  let suite = "IMELocker.scenario." + UUID().uuidString
  let prefs: UserDefaults
  let engine: InputSourceLockService
  let terminal = RunningAppInfo(bundleIdentifier: "test.terminal", localizedName: "Terminal")

  init(_ target: String? = "ime") {
    system = SimulatedSystem(clock)
    prefs = UserDefaults(suiteName: suite)!
    if let target { prefs.set(target, forKey: "targetInputSourceID") }
    engine = InputSourceLockService(defaults: prefs, system: system, notificationCenter: events,
      workspaceNotificationCenter: workspace, frontmostAppProvider: front,
      userActivityProvider: activity, clock: clock)
  }
  func source() { events.deliver(kTISNotifySelectedKeyboardInputSourceChanged) }
  func list() { events.deliver(kTISNotifyEnabledKeyboardInputSourcesChanged) }
  func activate() { workspace.post(name: NSWorkspace.didActivateApplicationNotification, object: nil) }
  func close() { engine.stop(); prefs.removePersistentDomain(forName: suite) }
}

@MainActor
func runEngineTests() {
  // Timer negative control: the notification is consumed while protected.
  do {
    let x = Scenario()
    defer { x.close() }
    x.system.isSecureInputEnabled = true
    x.engine.start()
    x.source()
    x.clock.advance(0.7)
    expect(x.engine.snapshot.status == .paused && x.system.ids.isEmpty, "R9 protected")
    x.system.isSecureInputEnabled = false
    x.clock.advance(4.29)
    expect(x.system.ids.isEmpty, "R9 no orphaned delayed write")
    x.clock.advance(0.2)
    expect(x.system.ids == ["ime"], "R9 independent watchdog required")
    let reads = x.system.lists
    var callbacks = 0
    _ = x.engine.observe { _ in callbacks += 1 }
    let baseline = callbacks
    x.clock.advance(1800)
    expect(x.system.lists == reads && x.system.ids.count == 1 && callbacks == baseline,
           "30 simulated idle minutes: no redundant list, redraw or write")
    x.engine.isEnabled = false
    let currentReads = x.system.reads
    x.clock.advance(1800)
    expect(x.system.reads == currentReads, "disabled: zero polling")
  }

  for sourceFirst in [true, false] {
    let x = Scenario()
    defer { x.close() }
    x.system.current = x.system.ime
    x.engine.start()
    x.clock.advance(1)
    x.system.current = x.system.abc
    x.activity.idleSeconds = 0.35
    if sourceFirst { x.source() }
    x.activate()
    if !sourceFirst { x.source() }
    x.clock.advance(0.2)
    expect(x.system.ids.isEmpty, "R1 strict protection wins regardless of event order")
    x.activity.idleSeconds = 1
    x.clock.advance(0.5)
    expect(x.system.ids == ["ime"], "R1 recovers once")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.engine.start()
    x.system.current = x.system.ime
    x.clock.advance(0.2)
    x.system.current = x.system.abc
    x.activity.hasPressedMouseButtons = true
    x.engine.setAppExcluded(true, app: x.terminal)
    x.engine.removeExcludedApp(bundleIdentifier: x.terminal.bundleIdentifier)
    x.engine.clearExcludedApps()
    x.activity.hasPressedMouseButtons = false
    x.clock.advance(0.9)
    expect(x.system.ids.isEmpty, "R2 unrelated removal is preferences-only")
    x.front.currentApp = x.terminal
    x.engine.setAppExcluded(true, app: x.terminal)
    x.activity.hasPressedMouseButtons = true
    x.engine.clearExcludedApps()
    x.clock.advance(1)
    expect(x.system.ids.isEmpty, "R2 even current exception removal respects interaction")
    x.activity.hasPressedMouseButtons = false
    x.clock.advance(0.5)
    expect(x.system.ids == ["ime"], "R2 resume only after release")
  }
  for outcome: SwitchOutcome in [.accepted, .uncertain, .failed] {
    let x = Scenario()
    defer { x.close() }
    x.system.autoApply = false
    x.system.result = outcome
    x.engine.start()
    x.clock.advance(0.2)
    expect(x.system.ids.count == 1 && x.engine.snapshot.status != .locked, "R3 request is not confirmation")
    x.clock.advance(20)
    expect(x.system.ids.count == 3 && x.engine.snapshot.status == .failed, "R3 bounded after watchdog")
    expect(x.system.times[2] - x.system.times[1] > x.system.times[1] - x.system.times[0],
           "actual retry spacing increases")
    x.system.result = .accepted
    x.system.autoApply = true
    x.engine.retry()
    expect(x.system.ids.count == 4 && x.engine.snapshot.status == .locked, "explicit retry")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.system.autoApply = false
    x.engine.start()
    x.clock.advance(0.1)
    expect(x.engine.snapshot.status == .verifying, "wait for real confirmation")
    x.system.current = x.system.ime
    x.clock.advance(0.15)
    expect(x.engine.snapshot.status == .locked && x.system.ids.count == 1, "silent delayed success")
    x.system.current = x.system.abc
    x.source()
    x.engine.isEnabled = false
    x.clock.advance(25)
    expect(x.system.ids.count == 1, "unlock cancels delayed work")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.engine.start()
    for _ in 0..<300 {
      x.clock.advance(0.02)
      if x.system.current == x.system.ime { x.system.current = x.system.abc; x.source() }
    }
    expect(x.system.ids.count == 3 && x.engine.snapshot.status == .failed, "20ms rebound shares a budget")
    x.system.current = x.system.ime
    x.source()
    x.clock.advance(3)
    x.system.current = x.system.abc
    x.source()
    x.clock.advance(0.3)
    expect(x.system.ids.count == 4, "stable matching resets the budget")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.system.current = x.system.ime
    x.engine.start()
    x.system.catalog = [x.system.abc]
    x.list()
    let snapshot = x.engine.snapshot
    expect(snapshot.status == .targetUnavailable && snapshot.match == .exact, "R4 orthogonal observations")
    let presentation = StatusBarPresentation(lockService: x.engine)
    expect(!presentation.toolTip.contains("当前非锁定目标"), "R4 no false mismatch")
    x.system.current = nil
    x.system.catalog = [x.system.abc, x.system.ime]
    x.list()
    x.clock.advance(2)
    expect(x.engine.snapshot.match == .unknown && x.system.ids.isEmpty, "R4 unknown is not mismatch")
    x.system.catalog = nil
    x.list()
    expect(x.engine.targetInputSourceID == "ime" && x.engine.snapshot.status == .unknown, "catalog failure retains intent")
  }
  for order in [["a","b"], ["b","a"]] {
    let x = Scenario("parent")
    defer { x.close() }
    x.system.catalog = order.map { InputSource(id: "parent."+$0, name: $0, parentID: "parent") }
    x.engine.start()
    x.clock.advance(7)
    expect(x.engine.targetInputSourceID == "parent" && x.system.ids.isEmpty &&
           x.engine.snapshot.status == .ambiguous, "R5 multiple modes cannot silently rewrite preference")
  }
  do {
    let x = Scenario(nil)
    defer { x.close() }
    x.engine.start()
    x.system.catalog?.append(.init(id: "test.tencent.something", name: "微信输入法"))
    x.list()
    x.clock.advance(25)
    expect(x.engine.targetInputSourceID == nil && x.system.ids.isEmpty, "R6 no auto-pick")
    x.engine.setRule("ime", for: x.terminal)
    x.front.currentApp = x.terminal
    x.activate()
    x.clock.advance(0.4)
    expect(x.system.ids == ["ime"] && x.engine.targetInputSourceID == nil, "rule does not change global intent")
    x.engine.isEnabled = false
    x.system.current = x.system.abc
    x.engine.resume()
    expect(x.system.ids == ["ime","ime"], "resume with rule only")
    x.engine.setRule(nil, for: x.terminal)
    expect(x.engine.snapshot.rules.isEmpty && x.engine.snapshot.status == .noTarget, "clear application rule")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.front.currentApp = nil
    x.engine.start()
    x.clock.advance(7)
    expect(x.system.ids.isEmpty, "R7 unknown frontmost")
    x.front.currentApp = x.terminal
    x.system.current = x.system.ime
    x.activate()
    x.clock.advance(0.5)
    let count = x.system.reads
    x.source()
    _ = x.engine.snapshot
    _ = x.engine.snapshot
    expect(x.system.reads - count <= 1, "R8 render from one snapshot")
    x.system.current = x.system.abc
    for _ in 0..<30 { x.activate(); x.clock.advance(0.03) }
    expect(x.system.ids == ["ime"], "R11 repeated equivalent notifications cannot starve evaluation")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.system.onRequest = { [weak x] in x?.engine.isEnabled = false }
    x.engine.start()
    x.clock.advance(20)
    expect(x.engine.snapshot.status == .disabled && x.system.ids.count == 1, "late response does not revive an unlocked intent")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.activity.hasActiveModifierKeys = true
    x.engine.start()
    x.clock.advance(1)
    expect(x.system.ids.isEmpty, "held key protection")
    x.engine.lock(to: "ime", reason: "quickToggle")
    expect(x.system.ids == ["ime"], "explicit shortcut is not a background command")
    x.system.current = x.system.abc
    x.system.isSecureInputEnabled = true
    x.engine.retry()
    expect(x.system.ids.count == 1, "no explicit shortcut exemption for secure input")
  }
  #if !IMELOCKER_PUBLIC_ONLY
  do {
    let x = Scenario()
    defer { x.close() }
    x.engine.useCompatibility = true
    x.system.result = .unsupported
    x.system.onRequest = { [weak x] in x?.system.isSecureInputEnabled = true }
    x.engine.start()
    x.clock.advance(3)
    expect(x.system.paths == [true], "no fallback when secure input begins")
  }
  #endif
  do {
    let x = Scenario()
    defer { x.close() }
    x.engine.start()
    x.workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    x.workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    x.workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    x.clock.advance(8)
    expect(x.system.ids.isEmpty, "display wake must not reactivate a suspended session")
    x.workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    x.clock.advance(0.3)
    expect(x.system.ids == ["ime"], "all independent suspensions cleared")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.system.result = .failed
    x.engine.start()
    x.clock.advance(3)
    let same = x.front.currentApp
    x.front.currentApp = nil
    x.activate()
    x.clock.advance(1)
    x.front.currentApp = same
    x.activate()
    x.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    x.clock.advance(10)
    expect(x.system.ids.count == 3, "focus sampling gaps and duplicate wakes do not reopen a budget")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.system.result = .staleContext
    x.engine.start()
    x.clock.advance(0.15)
    x.system.result = .accepted
    x.clock.advance(0.4)
    expect(x.system.current == x.system.ime && x.system.ids.count == 2, "recheck temporarily stale focus")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.engine.setRule("abc", for: x.terminal)
    x.system.onRequest = { [weak x] in
      guard let x else { return }
      x.system.onRequest = nil
      x.engine.retry()
      x.front.currentApp = x.terminal
      x.activity.idleSeconds = 0.01
    }
    x.engine.start()
    x.clock.advance(0.3)
    expect(x.system.ids == ["ime"], "an old explicit command cannot bypass the new app's quiet guard")
    x.activity.idleSeconds = 1
    x.clock.advance(1)
    expect(x.system.ids == ["ime", "abc"], "fresh app assessment resumes after quiet")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.engine.setRule("abc", for: x.terminal)
    x.engine.setAppExcluded(true, app: x.terminal)
    x.engine.removeRule(for: x.terminal)
    expect(x.engine.excludedApps() == [x.terminal] && x.engine.snapshot.rules.isEmpty, "deleting rule keeps exclusion")
  }
  do {
    let x = Scenario("old")
    defer { x.close() }
    x.prefs.set(false, forKey: "enabled")
    x.system.catalog = nil
    x.engine.start()
    expect(!x.engine.isEnabled && x.engine.targetInputSourceID == "old", "missing catalog cannot migrate")
    x.system.catalog = [InputSource(id: "old.mode", name: "Mode", parentID: "old")]
    x.list()
    x.engine.setAppExcluded(true, app: x.terminal)
    x.engine.stop()
    let reopened = LockPreferences(x.prefs)
    reopened.migrateIfUnambiguous(x.system.catalog!)
    expect(!reopened.enabled && reopened.target == "old.mode" && reopened.isExcluded(x.terminal),
           "reopening preserves disabled, exclusions and unique migration")
    expect(x.prefs.string(forKey: "preMigrationTargetID") == "old" && x.system.ids.isEmpty,
           "previous value survives repeated migration without a write")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.engine.start()
    x.clock.advance(0.04)
    x.engine.targetInputSourceID = "abc"
    x.clock.advance(1)
    expect(x.system.ids.isEmpty, "changing the target cancels the old pending write")
    x.engine.targetInputSourceID = "ime"
    x.clock.advance(0.04)
    x.engine.stop()
    x.clock.advance(25)
    expect(x.system.ids.isEmpty, "stopping invalidates queued work")
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.engine.useCompatibility = true
    x.engine.start()
    #if IMELOCKER_PUBLIC_ONLY
    x.clock.advance(1)
    expect(!x.engine.useCompatibility && x.system.paths == [false], "public path only")
    #else
    x.system.result = .unsupported
    x.system.onRequest = { [weak x] in x?.system.result = .accepted }
    x.clock.advance(1)
    expect(x.system.paths == [true, false] && x.engine.snapshot.diagnostics.requests == 1,
           "unsent compatibility request may use a revalidated public path")
    #endif
  }
  do {
    let x = Scenario()
    defer { x.close() }
    x.engine.start()
    x.clock.advance(0.1)
    x.engine.setRule("abc", for: x.terminal)
    x.front.currentApp = x.terminal
    x.activate()
    x.clock.advance(0.3)
    x.front.currentApp = RunningAppInfo(bundleIdentifier: "com.apple.Safari", localizedName: "Safari")
    x.activate()
    x.clock.advance(0.3)
    expect(x.system.ids == ["ime","abc","ime"] && x.engine.targetInputSourceID == "ime", "application round trip")
    x.engine.isEnabled = false
    x.engine.setRule(nil, for: x.terminal)
    x.clock.advance(10)
    expect(!x.engine.isEnabled && x.engine.snapshot.rules.isEmpty, "editing rules never re-enables")
  }
  runPolicyTraces()
  print("PASS: R1–R9/R11, virtual watchdog, delay, failure, bounce, stale response and rules")
}

/// Seed = index + 1. Each trace interleaves observations, activity, failures,
/// short-lived matches, explicit target changes and time advancement.
private func runPolicyTraces() {
  for seed in 1...10000 {
    var state = UInt64(seed)
    func next() -> UInt64 {
      state = state &* 6364136223846793005 &+ 1442695040888963407
      return state >> 32
    }
    var now: Double = 0
    var history = AttemptHistory()
    var facts = LockFacts(enabled: true, hasTarget: true, hasApp: true, excluded: false, secure: false,
      availability: .ready, match: .different, idle: 1, mouseDown: false, modifiers: false)
    var inRound = 0
    for step in 0..<64 {
      let bits = next()
      now += Double(next() % 501) / 1000
      switch bits % 16 {
      case 0: facts.enabled.toggle(); history = AttemptHistory(); inRound = 0
      case 1: facts.secure.toggle()
      case 2: facts.mouseDown.toggle()
      case 3: facts.modifiers.toggle()
      case 4: facts.idle = Double(next() % 100) / 100
      case 5: facts.hasApp.toggle()
      case 6: facts.excluded.toggle()
      case 7: facts.hasTarget.toggle(); history = AttemptHistory(); inRound = 0
      case 8: facts.availability = [.unknown,.unavailable,.ambiguous,.ready][Int(next() % 4)]
      case 9: facts.match = [.ambiguous,.exact,.different,.unknown][Int(next() % 4)]
      case 10: facts.match = .exact
      case 11: facts.match = .different
      default: break
      }
      if facts.match == .exact, let since = history.matchedSince, now >= since + 2.5 { inRound = 0 }
      history.observed(facts.match, at: now)
      let verdict = LockPolicy.decide(facts, history: history, now: now)
      let protected = !facts.enabled || !facts.hasTarget || !facts.hasApp || facts.excluded || facts.secure ||
        facts.mouseDown || facts.modifiers || facts.idle < 0.6 || facts.match != .different || facts.availability != .ready
      if verdict.action == .write {
        precondition(!protected && inRound < 3 && now >= history.nextWrite, "seed \(seed) step \(step)")
        history.sent(at: now, verify: bits & 16 == 0)
        inRound += 1
      } else if !protected && inRound < 3 && now >= history.nextWrite {
        preconditionFailure("eligible but starved: seed \(seed) step \(step)")
      }
      if verdict.status == .locked { precondition(facts.match == .exact, "false lock \(seed):\(step)") }
    }
  }
  print("PASS: 10,000 reproducible policy traces, 640,000 steps")
}
