import Foundation

/// Cancellation by ownership. A job may be replaced without losing the independent watchdog.
final class LockTicket {
  private let cancel: () -> Void
  init(_ cancel: @escaping () -> Void) { self.cancel = cancel }
  deinit { cancel() }
}

@MainActor
protocol LockScheduling: AnyObject {
  var now: TimeInterval { get }
  func schedule(after delay: TimeInterval, tolerance: TimeInterval,
                _ job: @escaping @MainActor () -> Void) -> LockTicket
}

@MainActor
final class UptimeScheduler: LockScheduling {
  var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  func schedule(after delay: TimeInterval, tolerance: TimeInterval,
                _ job: @escaping @MainActor () -> Void) -> LockTicket {
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + delay, leeway: .milliseconds(Int(tolerance * 1000)))
    timer.setEventHandler { MainActor.assumeIsolated { job() } }
    timer.resume()
    return LockTicket { timer.cancel() }
  }
}
