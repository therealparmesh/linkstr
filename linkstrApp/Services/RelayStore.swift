import Foundation
import SwiftData

@MainActor
final class RelayStore {
  private enum RelayConfigurationKey {
    static let hasCustomizedRelays = "linkstr.hasCustomizedRelays"
  }

  private let modelContext: ModelContext
  private let userDefaults: UserDefaults

  init(modelContext: ModelContext, userDefaults: UserDefaults = .standard) {
    self.modelContext = modelContext
    self.userDefaults = userDefaults
  }

  nonisolated static func validatedURL(from raw: String) -> URL? {
    // Foundation returns a nil port for both an omitted port and an overflowing number.
    guard let url = savedURL(from: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.rangeOfPort == nil || (1...65535).contains(components.port ?? 0)
    else { return nil }
    return url
  }

  // A bad port saved by an older version must not lock the user out of their backup.
  nonisolated static func savedURL(from raw: String) -> URL? {
    guard let url = URL(string: raw), ["ws", "wss"].contains(url.scheme?.lowercased()),
      url.host?.isEmpty == false, url.user == nil, url.password == nil
    else { return nil }
    return url
  }

  func fetchRelays() throws -> [RelayEntity] {
    let persistedRelays = try fetchPersistedRelays()
    if shouldUseCustomizedRelays(persistedRelays) {
      return persistedRelays
    }
    return makeVirtualDefaultRelays()
  }

  func backupSettings() throws -> LinkstrBackup.Settings {
    let relays = try fetchPersistedRelays()
    guard relays.allSatisfy({ Self.savedURL(from: $0.url) != nil }) else {
      throw BackupError.invalidSavedRelay
    }
    return .init(
      loopLocalVideos: userDefaults.object(forKey: "loopLocalVideos") as? Bool ?? true,
      customRelays: hasCustomizedRelays || !relays.isEmpty,
      relays: relays.map { .init(url: $0.url, enabled: $0.isEnabled, createdAt: $0.createdAt) })
  }

  func applyBackupSettings(_ settings: LinkstrBackup.Settings) throws {
    userDefaults.set(settings.loopLocalVideos, forKey: "loopLocalVideos")
    userDefaults.set(settings.customRelays, forKey: RelayConfigurationKey.hasCustomizedRelays)
    // Activation recovery must not be cleared before these restored preferences reach disk.
    guard userDefaults.synchronize() else { throw BackupError.unavailable }
  }

  func addRelay(url: URL) throws {
    let relayURL = canonicalRelayURLString(from: url)
    let existingRelayURLs = try fetchRelays().map(\.url)
    if existingRelayURLs.contains(where: { canonicalRelayURLString(from: $0) == relayURL }) {
      throw RelayStoreError.duplicateRelay
    }

    try materializeDefaultsForCustomizationIfNeeded()
    modelContext.insert(RelayEntity(url: relayURL))
    try modelContext.save()
  }

  func removeRelay(url rawValue: String) throws {
    try materializeDefaultsForCustomizationIfNeeded()
    guard let relay = try persistedRelay(matching: rawValue) else { return }
    modelContext.delete(relay)
    try modelContext.save()
  }

  func toggleRelay(url rawValue: String) throws {
    try materializeDefaultsForCustomizationIfNeeded()
    guard let relay = try persistedRelay(matching: rawValue) else { return }
    relay.isEnabled.toggle()
    try modelContext.save()
  }

  func restoreDefaultRelays() throws {
    try deletePersistedRelays()
    clearCustomizedRelays()
  }

  private func fetchPersistedRelays() throws -> [RelayEntity] {
    let descriptor = FetchDescriptor<RelayEntity>(sortBy: [SortDescriptor(\.createdAt)])
    return try modelContext.fetch(descriptor)
  }

  private func materializeDefaultsForCustomizationIfNeeded() throws {
    let persistedRelays = try fetchPersistedRelays()
    guard !shouldUseCustomizedRelays(persistedRelays) else {
      return
    }

    RelayDefaults.urls.forEach { modelContext.insert(RelayEntity(url: $0)) }
    try modelContext.save()
    markCustomizedRelays()
  }

  private func persistedRelay(matching rawValue: String) throws -> RelayEntity? {
    let canonicalURL = canonicalRelayURLString(from: rawValue)
    return try fetchPersistedRelays().first(where: {
      canonicalRelayURLString(from: $0.url) == canonicalURL
    })
  }

  private func shouldUseCustomizedRelays(_ persistedRelays: [RelayEntity]) -> Bool {
    if hasCustomizedRelays {
      return true
    }
    guard !persistedRelays.isEmpty else { return false }
    markCustomizedRelays()
    return true
  }

  private func deletePersistedRelays() throws {
    let relaysToDelete = try fetchPersistedRelays()
    guard !relaysToDelete.isEmpty else { return }
    relaysToDelete.forEach(modelContext.delete)
    try modelContext.save()
  }

  private func makeVirtualDefaultRelays() -> [RelayEntity] {
    RelayDefaults.urls.enumerated().map { offset, url in
      RelayEntity(
        url: url,
        createdAt: Date(timeIntervalSince1970: TimeInterval(offset))
      )
    }
  }

  private var hasCustomizedRelays: Bool {
    userDefaults.bool(forKey: RelayConfigurationKey.hasCustomizedRelays)
  }

  private func markCustomizedRelays() {
    userDefaults.set(true, forKey: RelayConfigurationKey.hasCustomizedRelays)
  }

  private func clearCustomizedRelays() {
    userDefaults.removeObject(forKey: RelayConfigurationKey.hasCustomizedRelays)
  }

  private func canonicalRelayURLString(from url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return url.absoluteString
    }
    components.scheme = components.scheme?.lowercased()
    components.host = components.host?.lowercased()
    components.fragment = nil
    if components.path == "/" {
      components.path = ""
    }
    return components.url?.absoluteString ?? url.absoluteString
  }

  private func canonicalRelayURLString(from rawValue: String) -> String {
    guard let url = URL(string: rawValue) else { return rawValue.lowercased() }
    return canonicalRelayURLString(from: url)
  }
}

private enum RelayStoreError: LocalizedError {
  case duplicateRelay

  var errorDescription: String? {
    switch self {
    case .duplicateRelay:
      return "that relay is already in your list."
    }
  }
}
