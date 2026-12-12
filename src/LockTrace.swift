import os.signpost

/// Instruments intervals only. Never attach input, source IDs, bundle names or window information.
@MainActor
enum LockTrace {
  private static let log = OSLog(subsystem: AppConstants.loggerSubsystem, category: .pointsOfInterest)

  static func measure<Result>(_ stage: StaticString, _ operation: () -> Result) -> Result {
    guard log.signpostsEnabled else { return operation() }
    let id = OSSignpostID(log: log)
    os_signpost(.begin, log: log, name: stage, signpostID: id)
    defer { os_signpost(.end, log: log, name: stage, signpostID: id) }
    return operation()
  }
}
