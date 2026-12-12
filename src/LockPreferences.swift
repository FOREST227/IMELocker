import Foundation

/// Configuration is keyed by stable identifiers. Never persist processes or activity.
@MainActor
final class LockPreferences {
  private let store: UserDefaults
  private(set) var excluded: Set<String>
  private(set) var targets: [String: String]
  private var names: [String: String]

  init(_ defaults: UserDefaults) {
    store = defaults
    excluded = Set(defaults.stringArray(forKey: "excludedBundleIDs") ?? [])
    let rules = defaults.dictionary(forKey: "applicationTargets") as? [String: String] ?? [:]
    targets = rules.filter { !$0.key.isEmpty && !$0.value.isEmpty }
    names = defaults.dictionary(forKey: "excludedAppNames") as? [String: String] ?? [:]
  }

  var enabled: Bool {
    get { store.object(forKey: "enabled") as? Bool ?? true }
    set { store.set(newValue, forKey: "enabled") }
  }
  var target: String? {
    get { store.string(forKey: "targetInputSourceID") }
    set { store.set(newValue, forKey: "targetInputSourceID") }
  }
  var compatibility: Bool {
    get {
      #if IMELOCKER_PUBLIC_ONLY
      return false
      #else
      return store.bool(forKey: "compatibilitySwitching")
      #endif
    }
    set {
      #if !IMELOCKER_PUBLIC_ONLY
      store.set(newValue, forKey: "compatibilitySwitching")
      #endif
    }
  }

  func resolve(_ app: RunningAppInfo?) -> String? {
    app.flatMap { targets[$0.bundleIdentifier] } ?? target
  }
  func isExcluded(_ app: RunningAppInfo?) -> Bool {
    app.map { excluded.contains($0.bundleIdentifier) } ?? false
  }
  private func app(_ id: String) -> RunningAppInfo {
    RunningAppInfo(bundleIdentifier: id, localizedName: names[id] ?? id)
  }
  private func sortedApps(_ ids: [String]) -> [RunningAppInfo] {
    ids.map(app).sorted {
      let order = $0.localizedName.localizedStandardCompare($1.localizedName)
      return order == .orderedSame ? $0.bundleIdentifier < $1.bundleIdentifier : order == .orderedAscending
    }
  }
  var excludedApps: [RunningAppInfo] { sortedApps(Array(excluded)) }
  var rules: [AppRule] {
    sortedApps(Array(targets.keys)).compactMap { app in
      targets[app.bundleIdentifier].map { AppRule(app: app, targetID: $0) }
    }
  }

  // A temporary pause preserves a per-app target. Selecting "global" explicitly clears both.
  func exclude(_ value: Bool, app: RunningAppInfo) {
    let id = app.bundleIdentifier
    if value { excluded.insert(id); names[id] = app.localizedName }
    else { excluded.remove(id) }
    persist()
  }
  func clearExclusions() { excluded.removeAll(); persist() }

  func setRule(_ target: String?, app: RunningAppInfo) {
    let id = app.bundleIdentifier
    excluded.remove(id)
    targets[id] = target
    if target != nil { names[id] = app.localizedName }
    persist()
  }
  func removeRule(for app: RunningAppInfo) {
    targets[app.bundleIdentifier] = nil
    persist()
  }
  private func persist() {
    names = names.filter { excluded.contains($0.key) || targets[$0.key] != nil }
    store.set(excluded.sorted(), forKey: "excludedBundleIDs")
    store.set(names, forKey: "excludedAppNames")
    store.set(targets, forKey: "applicationTargets")
  }

  func migrateIfUnambiguous(_ sources: [InputSource]) {
    func uniqueChild(_ id: String) -> String? {
      guard !sources.contains(where: { $0.id == id }) else { return nil }
      let children = sources.filter { $0.parentID == id }
      return children.count == 1 ? children[0].id : nil
    }
    if let id = target, let child = uniqueChild(id) {
      store.set(id, forKey: "preMigrationTargetID")
      target = child
      store.set(1, forKey: "sourceMigrationVersion")
    }
    var changed = false
    for (app, id) in targets {
      if let child = uniqueChild(id) {
        if !changed { store.set(targets, forKey: "preMigrationApplicationTargets") }
        targets[app] = child
        changed = true
      }
    }
    if changed { persist() }
  }
}
