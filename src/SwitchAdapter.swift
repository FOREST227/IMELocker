import Cocoa
import Carbon

/// One attempt, never a claim that the requested source is now current.
enum SwitchOutcome: Equatable, Sendable {
  case accepted       // Observing the current source is still required.
  case failed         // An explicit error was returned.
  case unavailable    // No selectable target.
  case uncertain      // May already have been sent. Do not fall back.
  case staleContext   // No send; take a new observation.
  case unsupported    // No send; coordinator can reconsider the public path.

  init(status: OSStatus?) {
    guard let status else { self = .unavailable; return }
    self = status == noErr ? .accepted : .failed
  }
}

enum SwitchTarget {
  static func matches(_ expected: RunningAppInfo, frontmost: RunningAppInfo?, secureInput: Bool) -> Bool {
    guard !secureInput, let pid = expected.pid, pid > 0, !expected.bundleIdentifier.isEmpty else {
      return false
    }
    return frontmost?.pid == pid && frontmost?.bundleIdentifier == expected.bundleIdentifier
  }

  @MainActor
  static func isCurrent(_ expected: RunningAppInfo) -> Bool {
    matches(expected, frontmost: WorkspaceFrontmostAppProvider().frontmostApp(),
            secureInput: IsSecureEventInputEnabled())
  }
}

#if !IMELOCKER_PUBLIC_ONLY
/// Optional legacy CJK workaround. No automatic replay: the coordinator owns
/// both context validation and the budget across transports. No TIS reference
/// leaves the main actor. A public-only build omits the entire implementation.
@MainActor
enum FocusedAppTSMSwitcher {
  private static let selectMessageID: Int32 = 7
  private static let messageTimeout: CFTimeInterval = 0.015

  private typealias KeyFocusFn = @convention(c) (
    UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<DarwinBoolean>
  ) -> Int32
  private typealias PSNToPIDFn = @convention(c) (
    UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>
  ) -> OSStatus
  private typealias RemotePortFn = @convention(c) (
    CFAllocator?, CFString, pid_t
  ) -> Unmanaged<CFMessagePort>?
  private typealias FlattenFn = @convention(c) (
    TISInputSource, UnsafeMutablePointer<Unmanaged<AnyObject>?>
  ) -> DarwinBoolean

  private static func symbol<T>(_ name: String, as _: T.Type) -> T? {
    dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
  }

  /// NSWorkspace is not independent evidence of the focused process.
  private static func focusedProcessPID() -> pid_t? {
    guard let keyFocus = symbol("CPSGetKeyFocusProcess", as: KeyFocusFn.self),
          let psnToPID = symbol("GetProcessPID", as: PSNToPIDFn.self) else { return nil }
    var psn = ProcessSerialNumber()
    var ignored: DarwinBoolean = false
    var pid: pid_t = -1
    guard keyFocus(&psn, &ignored) == noErr, psnToPID(&psn, &pid) == noErr, pid > 0 else {
      return nil
    }
    return pid
  }

  static func matchesFocus(_ app: RunningAppInfo, focusedPID: Int32?) -> Bool {
    guard let pid = app.pid, pid > 0 else { return false }
    return focusedPID == pid
  }

  static func select(_ source: TISInputSource, app: RunningAppInfo) -> SwitchOutcome {
    guard let pid = app.pid, matchesFocus(app, focusedPID: focusedProcessPID()) else {
      return .staleContext
    }
    guard let remotePort = symbol("CFMessagePortCreatePerProcessRemote", as: RemotePortFn.self),
          let flatten = symbol("_CreateFlattenedInputSource", as: FlattenFn.self) else {
      return .unsupported
    }

    var flatRef: Unmanaged<AnyObject>?
    let flattened = flatten(source, &flatRef)
    guard let flat = flatRef?.takeRetainedValue(), flattened.boolValue else { return .unsupported }
    let request = ["tsmInputSourceSelectedInpSrcKey": flat] as CFDictionary
    guard let data = CFPropertyListCreateData(nil, request, .xmlFormat_v1_0, 0, nil)?.takeRetainedValue(),
          let port = remotePort(nil, "com.apple.tsm.portname" as CFString, pid)?.takeRetainedValue() else {
      return .unsupported
    }

    // Re-read both identities after preparation. Do not deliver a stale request
    // to an app just because it still owns a valid message port.
    guard matchesFocus(app, focusedPID: focusedProcessPID()), SwitchTarget.isCurrent(app) else {
      return .staleContext
    }
    var reply: Unmanaged<CFData>?
    let status = CFMessagePortSendRequest(
      port, selectMessageID, data, messageTimeout, messageTimeout,
      "IMELocker.SwitchReply" as CFString, &reply
    )
    return outcome(transport: status, reply: reply?.takeRetainedValue() as Data?)
  }

  static func outcome(transport: Int32, reply: Data?) -> SwitchOutcome {
    guard transport == kCFMessagePortSuccess,
          let reply, !reply.isEmpty,
          let dict = try? PropertyListSerialization.propertyList(from: reply, options: [], format: nil)
            as? [String: Any],
          let number = dict["tsmInputModeReplyToServerErrorKey"] as? NSNumber,
          CFGetTypeID(number) == CFNumberGetTypeID(),
          let status = number as? Int32 else { return .uncertain }
    return SwitchOutcome(status: status)
  }
}
#endif
