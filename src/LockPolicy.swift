import Foundation

struct InputSource: Hashable, Sendable {
  let id: String
  let name: String
  let parentID: String?

  init(id: String, name: String, parentID: String? = nil) {
    self.id = id
    self.name = name
    self.parentID = parentID
  }
}

enum SourceMatch: Sendable, Equatable { case exact, different, unknown, ambiguous }
enum Availability: Sendable { case ready, unavailable, unknown, ambiguous }

struct AppRule: Sendable, Equatable {
  let app: RunningAppInfo
  let targetID: String
}

struct LockDiagnostics: Equatable, Sendable {
  var requests = 0
  var failures = 0
  var uncertain = 0
  var longestCallMS = 0
  var summary: String {
    "本次运行：请求 \(requests) · 失败 \(failures) · 回执不明 \(uncertain) · 最长调用 \(longestCallMS) ms"
  }
}

struct LockSnapshot: Equatable, Sendable {
  let isEnabled: Bool
  let targetID: String?
  let globalTargetID: String?
  let current: InputSource?
  let sources: [InputSource]
  let frontmostApp: RunningAppInfo?
  let excludedApps: [RunningAppInfo]
  let rules: [AppRule]
  let status: LockStatus
  let match: SourceMatch
  let useCompatibility: Bool
  let diagnostics: LockDiagnostics
}

/// A short-lived match is an observation, not a new retry budget.
struct AttemptHistory: Sendable {
  static let stability: TimeInterval = 2.5
  private(set) var attempts = 0
  private(set) var verifyUntil: TimeInterval = 0
  private(set) var nextWrite: TimeInterval = 0
  private(set) var matchedSince: TimeInterval?

  mutating func sent(at now: TimeInterval, verify: Bool) {
    attempts += 1
    matchedSince = nil
    verifyUntil = now + (verify ? 0.35 : 0)
    nextWrite = now + 0.35 + (attempts == 1 ? 0.10 : 0.25)
  }

  mutating func observed(_ match: SourceMatch, at now: TimeInterval) {
    guard attempts > 0 else { return }
    guard match == .exact else { matchedSince = nil; return }
    verifyUntil = 0
    if let since = matchedSince {
      if now >= since + Self.stability { self = AttemptHistory() }
    } else {
      matchedSince = now
    }
  }
}

/// Values only. No timer, defaults, Carbon or event delivery in this layer.
struct LockFacts: Sendable {
  var enabled: Bool
  var hasTarget: Bool
  var hasApp: Bool
  var excluded: Bool
  var secure: Bool
  var availability: Availability
  var match: SourceMatch
  var idle: TimeInterval
  var mouseDown: Bool
  var modifiers: Bool
}

enum LockPolicy {
  static let limit = 3
  static let debounce: TimeInterval = 0.08
  static let quiet: TimeInterval = 0.60

  enum Action: Equatable {
    case hold
    case readAfter(TimeInterval)
    case reconsiderAfter(TimeInterval)
    case write
  }
  struct Decision: Equatable {
    let status: LockStatus
    let action: Action
    init(_ status: LockStatus, _ action: Action = .hold) {
      self.status = status
      self.action = action
    }
  }

  static func decide(_ input: LockFacts, history: AttemptHistory, now: TimeInterval,
                     explicit: Bool = false) -> Decision {
    guard input.enabled else { return Decision(.disabled) }
    guard !input.secure else { return Decision(.paused) }
    guard !input.excluded else { return Decision(.pausedForApp) }
    guard input.hasTarget else { return Decision(.noTarget) }
    guard input.hasApp else { return Decision(.unknown, .readAfter(0.25)) }
    switch input.availability {
    case .unknown: return Decision(.unknown, .readAfter(0.25))
    case .unavailable: return Decision(.targetUnavailable)
    case .ambiguous: return Decision(.ambiguous)
    case .ready: break
    }
    switch input.match {
    case .exact: return Decision(.locked)
    case .unknown: return Decision(.unknown, .readAfter(0.25))
    case .ambiguous: return Decision(.ambiguous)
    case .different: break
    }
    if now < history.verifyUntil {
      return Decision(.verifying, .readAfter(history.verifyUntil - now))
    }
    if history.attempts >= limit { return Decision(.failed) }
    var delay = history.nextWrite - now
    if input.mouseDown || (!explicit && input.modifiers) { delay = max(delay, 0.2) }
    if !explicit {
      if input.idle.isNaN || input.idle < 0 { delay = max(delay, 0.25) }
      else if input.idle < quiet { delay = max(delay, quiet - input.idle + 0.05) }
    }
    if delay > 0 { return Decision(.waiting, .reconsiderAfter(max(0.02, delay))) }
    return Decision(.restoring, .write)
  }
}
