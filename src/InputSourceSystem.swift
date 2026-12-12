import Cocoa
import Carbon

struct RunningAppInfo: Hashable, Sendable {
  let bundleIdentifier: String
  let localizedName: String
  /// Live identity only. Exclusions persist bundle IDs, never process IDs.
  let pid: Int32?

  init(bundleIdentifier: String, localizedName: String, pid: Int32? = nil) {
    self.bundleIdentifier = bundleIdentifier
    self.localizedName = localizedName
    self.pid = pid
  }
}

/// Isolates frontmost application lookup for per-app exclusion policy and testing.
@MainActor
protocol FrontmostAppProvider {
  func frontmostApp() -> RunningAppInfo?
}

struct WorkspaceFrontmostAppProvider: FrontmostAppProvider {
  func frontmostApp() -> RunningAppInfo? {
    guard let app = NSWorkspace.shared.frontmostApplication,
          let bundleID = app.bundleIdentifier, !bundleID.isEmpty,
          bundleID != Bundle.main.bundleIdentifier,
          !app.isTerminated, app.processIdentifier > 0 else { return nil }
    let name = app.localizedName ?? ""
    return RunningAppInfo(
      bundleIdentifier: bundleID, localizedName: name.isEmpty ? bundleID : name,
      pid: app.processIdentifier
    )
  }
}

/// Reports interaction state, not keys or text. No global event tap.
@MainActor
protocol UserActivityProvider {
  func secondsSinceLastKeyboardActivity() -> TimeInterval
  var hasActiveModifierKeys: Bool { get }
  var hasPressedMouseButtons: Bool { get }
}

struct CoreGraphicsUserActivityProvider: UserActivityProvider {
  func secondsSinceLastKeyboardActivity() -> TimeInterval {
    let keyDown = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    let keyUp = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyUp)
    let flags = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .flagsChanged)
    return min(keyDown, min(keyUp, flags))
  }

  var hasActiveModifierKeys: Bool {
    !NSEvent.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
  }

  var hasPressedMouseButtons: Bool { NSEvent.pressedMouseButtons != 0 }
}

/// Isolates system input-source operations from lock policy. HIToolbox requires
/// UI applications to call TextInputSources on the main thread.
@MainActor
protocol InputSourceSystem {
  var isSecureInputEnabled: Bool { get }
  func selectableInputSources() -> [InputSource]
  func currentInputSource() -> InputSource?
  func selectInputSource(id: String) -> OSStatus?
  /// nil means the catalog could not be read; [] is a successful empty read.
  func readCatalog() -> [InputSource]?
  func requestSelection(id: String, app: RunningAppInfo, useCompatibility: Bool) -> SwitchOutcome
}

extension InputSourceSystem {
  func readCatalog() -> [InputSource]? { selectableInputSources() }

  // Legacy test doubles model just one transport.
  func requestSelection(id: String, app: RunningAppInfo, useCompatibility: Bool) -> SwitchOutcome {
    SwitchOutcome(status: selectInputSource(id: id))
  }
}

@MainActor
struct CarbonInputSourceSystem: InputSourceSystem {
  struct RawSourceDescriptor: Sendable {
    let id: String
    let name: String
    let isModeEnabledParent: Bool
    let isInputMode: Bool
    let bundleID: String?
    let isSelectCapable: Bool

    init(
      id: String, name: String, isModeEnabledParent: Bool, isInputMode: Bool,
      bundleID: String? = nil, isSelectCapable: Bool = true
    ) {
      self.id = id
      self.name = name
      self.isModeEnabledParent = isModeEnabledParent
      self.isInputMode = isInputMode
      self.bundleID = bundleID
      self.isSelectCapable = isSelectCapable
    }
  }

  var isSecureInputEnabled: Bool { IsSecureEventInputEnabled() }

  /// Legacy entry point; the coordinator uses requestSelection with its original app snapshot.
  func selectInputSource(id: String) -> OSStatus? {
    guard let app = WorkspaceFrontmostAppProvider().frontmostApp(),
          let source = selectableSource(id: id),
          SwitchTarget.isCurrent(app) else { return nil }
    return TISSelectInputSource(source)
  }

  func requestSelection(id: String, app: RunningAppInfo, useCompatibility: Bool) -> SwitchOutcome {
    guard let source = selectableSource(id: id) else { return .unavailable }
    guard SwitchTarget.isCurrent(app) else { return .staleContext }
    if useCompatibility {
      #if !IMELOCKER_PUBLIC_ONLY
      guard isInputMethodOrMode(source) else { return .unsupported }
      return FocusedAppTSMSwitcher.select(source, app: app)
      #else
      return .unsupported
      #endif
    }
    return SwitchOutcome(status: TISSelectInputSource(source))
  }

  func currentInputSource() -> InputSource? {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let id = stringProperty(source, kTISPropertyInputSourceID) else { return nil }
    return InputSource(id: id, name: stringProperty(source, kTISPropertyLocalizedName) ?? id)
  }

  private func selectableSource(id: String) -> TISInputSource? {
    guard !id.isEmpty else { return nil }
    let filter = [
      kTISPropertyInputSourceID: id as CFString,
      kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource
    ] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
          let source = list.first, list.count == 1,
          boolProperty(source, kTISPropertyInputSourceIsEnabled),
          boolProperty(source, kTISPropertyInputSourceIsSelectCapable) else { return nil }
    return source
  }

  func selectableInputSources() -> [InputSource] { readCatalog() ?? [] }

  func readCatalog() -> [InputSource]? {
    let filter = [kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
      return nil
    }

    var descriptors: [RawSourceDescriptor] = []
    descriptors.reserveCapacity(list.count)
    for source in list {
      guard boolProperty(source, kTISPropertyInputSourceIsEnabled) else { continue }
      guard let id = stringProperty(source, kTISPropertyInputSourceID),
            let type = stringProperty(source, kTISPropertyInputSourceType) else { return nil }
      let isParent = type == (kTISTypeKeyboardInputMethodModeEnabled as String)
      let selectable = boolProperty(source, kTISPropertyInputSourceIsSelectCapable)
      // TIS can report a non-selectable parent. Preserve it only as evidence.
      guard isParent || selectable else { continue }
      descriptors.append(RawSourceDescriptor(
        id: id, name: stringProperty(source, kTISPropertyLocalizedName) ?? id,
        isModeEnabledParent: isParent,
        isInputMode: type == (kTISTypeKeyboardInputMode as String),
        bundleID: stringProperty(source, kTISPropertyBundleID),
        isSelectCapable: selectable
      ))
    }
    return Self.filterSelectableSources(descriptors)
  }

  /// Parent migration needs a typed, unambiguous parent in the same bundle.
  /// ID prefix alone is not evidence. Never pick a mode by localized sort order.
  static func filterSelectableSources(_ descriptors: [RawSourceDescriptor]) -> [InputSource] {
    let parents = descriptors.filter(\.isModeEnabledParent)
    var sources: [InputSource] = []
    var redundantParents: Set<String> = []
    for entry in descriptors where entry.isSelectCapable {
      var parentID: String?
      if entry.isInputMode, let bundle = entry.bundleID, !bundle.isEmpty {
        let matches = parents.filter {
          $0.bundleID == bundle && entry.id.hasPrefix($0.id + ".")
        }
        if matches.count == 1, let parent = matches.first {
          parentID = parent.id
          redundantParents.insert(parent.id)
        }
      }
      sources.append(InputSource(id: entry.id, name: entry.name, parentID: parentID))
    }
    sources.removeAll { redundantParents.contains($0.id) }
    sources.sort { lhs, rhs in
      let ordering = lhs.name.localizedStandardCompare(rhs.name)
      return ordering == .orderedSame ? lhs.id < rhs.id : ordering == .orderedAscending
    }
    return sources
  }

  #if !IMELOCKER_PUBLIC_ONLY
  private func isInputMethodOrMode(_ source: TISInputSource) -> Bool {
    guard let type = stringProperty(source, kTISPropertyInputSourceType) else { return false }
    return type == (kTISTypeKeyboardInputMode as String)
      || type == (kTISTypeKeyboardInputMethodWithoutModes as String)
      || type == (kTISTypeKeyboardInputMethodModeEnabled as String)
  }
  #endif

  private func anyProperty(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
    guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
  }

  private func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
    guard let value = anyProperty(source, key) as? String, !value.isEmpty else { return nil }
    return value
  }

  private func boolProperty(_ source: TISInputSource, _ key: CFString) -> Bool {
    (anyProperty(source, key) as? NSNumber)?.boolValue ?? false
  }
}
