import Foundation
import Carbon

/// A legacy synchronous provider; no TIS, NSWorkspace or live input is used.
@MainActor
private final class AdapterProbe: InputSourceSystem {
  let isSecureInputEnabled = false
  var status: OSStatus?
  var requests = 0
  func selectableInputSources() -> [InputSource] { [] }
  func currentInputSource() -> InputSource? { nil }
  func selectInputSource(id: String) -> OSStatus? {
    requests += 1
    return status
  }
}

@MainActor
func runAdapterTests() {
  typealias Descriptor = CarbonInputSourceSystem.RawSourceDescriptor
  let parent = Descriptor(id: "ime", name: "IME", isModeEnabledParent: true,
                          isInputMode: false, bundleID: "org.test", isSelectCapable: false)
  let a = Descriptor(id: "ime.a", name: "Mode", isModeEnabledParent: false,
                     isInputMode: true, bundleID: "org.test")
  let b = Descriptor(id: "ime.b", name: "Mode", isModeEnabledParent: false,
                     isInputMode: true, bundleID: "org.test")
  let modes = CarbonInputSourceSystem.filterSelectableSources([parent, b, a])
  precondition(modes.map(\.id) == ["ime.a", "ime.b"])
  precondition(modes.allSatisfy { $0.parentID == "ime" })
  precondition(CarbonInputSourceSystem.filterSelectableSources([parent]).isEmpty)
  let standalone = Descriptor(id: "ime", name: "IME", isModeEnabledParent: true,
                              isInputMode: false, bundleID: "org.test")
  let unrelated = [
    Descriptor(id: "ime.c", name: "C", isModeEnabledParent: false, isInputMode: true, bundleID: "another"),
    Descriptor(id: "ime.d", name: "D", isModeEnabledParent: false, isInputMode: true),
    Descriptor(id: "ime.e", name: "E", isModeEnabledParent: false, isInputMode: false, bundleID: "org.test")
  ]
  let distinct = CarbonInputSourceSystem.filterSelectableSources([standalone] + unrelated)
  precondition(distinct.count == 4 && distinct.allSatisfy { $0.parentID == nil })
  let ambiguous = Descriptor(id: "ime.a.z", name: "Mode", isModeEnabledParent: false,
                             isInputMode: true, bundleID: "org.test")
  let second = Descriptor(id: "ime.a", name: "Another", isModeEnabledParent: true,
                          isInputMode: false, bundleID: "org.test", isSelectCapable: false)
  let multipleParents = CarbonInputSourceSystem.filterSelectableSources([parent, second, ambiguous])
  precondition(multipleParents.count == 1 && multipleParents[0].parentID == nil)

  let app = RunningAppInfo(bundleIdentifier: "org.editor", localizedName: "Editor", pid: 41)
  let other = RunningAppInfo(bundleIdentifier: "org.terminal", localizedName: "Terminal", pid: 42)
  let restarted = RunningAppInfo(bundleIdentifier: "org.editor", localizedName: "Editor", pid: 43)
  let stale = RunningAppInfo(bundleIdentifier: "org.terminal", localizedName: "Terminal", pid: 41)
  let saved = RunningAppInfo(bundleIdentifier: "org.editor", localizedName: "Editor")
  precondition(SwitchTarget.matches(app, frontmost: app, secureInput: false))
  precondition(!SwitchTarget.matches(app, frontmost: app, secureInput: true))
  precondition(!SwitchTarget.matches(saved, frontmost: saved, secureInput: false))
  for frontmost in [other, restarted, stale, saved, nil] {
    precondition(!SwitchTarget.matches(app, frontmost: frontmost, secureInput: false))
  }

  let system = AdapterProbe()
  precondition(system.readCatalog() == [])
  let outcomes: [(OSStatus?, SwitchOutcome)] = [(nil, .unavailable), (noErr, .accepted), (-50, .failed)]
  for (status, expected) in outcomes {
    system.status = status
    precondition(system.requestSelection(id: a.id, app: app, useCompatibility: true) == expected)
  }
  precondition(system.requests == outcomes.count, "No transport may silently retry")

  #if !IMELOCKER_PUBLIC_ONLY
  precondition(FocusedAppTSMSwitcher.matchesFocus(app, focusedPID: app.pid))
  precondition(!FocusedAppTSMSwitcher.matchesFocus(app, focusedPID: other.pid))
  precondition(!FocusedAppTSMSwitcher.matchesFocus(app, focusedPID: nil))
  precondition(!FocusedAppTSMSwitcher.matchesFocus(saved, focusedPID: nil))
  func encoded(_ result: Any) -> Data {
    try! PropertyListSerialization.data(fromPropertyList: ["tsmInputModeReplyToServerErrorKey": result],
                                        format: .binary, options: 0)
  }
  let success = encoded(0)
  precondition(FocusedAppTSMSwitcher.outcome(transport: 0, reply: success) == .accepted)
  precondition(FocusedAppTSMSwitcher.outcome(transport: 0, reply: encoded(-50)) == .failed)
  let missing = try! PropertyListSerialization.data(fromPropertyList: ["other": 0], format: .xml, options: 0)
  for data in [nil, Data(), Data([0xff]), missing, encoded(false), encoded("0")] as [Data?] {
    precondition(FocusedAppTSMSwitcher.outcome(transport: 0, reply: data) == .uncertain)
  }
  for status in [kCFMessagePortSendTimeout, kCFMessagePortReceiveTimeout, kCFMessagePortTransportError] {
    precondition(FocusedAppTSMSwitcher.outcome(transport: status, reply: success) == .uncertain)
  }
  #endif
  print("PASS: catalog evidence, process identity and single-attempt adapter outcomes")
}
