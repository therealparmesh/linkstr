import Foundation
import NostrSDK

// MARK: - Account Management

extension AppSession {
  func createAccount() {
    guard !isRestoringBackup, restoreRecoveryError == nil, identityLoadError == nil else { return }
    guard identityService.keypair == nil else {
      refreshIdentityState()
      return
    }

    switch loadIdentityForCurrentProcess() {
    case .loaded:
      refreshIdentityState()
      composeError = nil
      scheduleNostrStartup(maxAttempts: IdentityLoadRetryDefaults.activeAttempts)
      return
    case .failed:
      recordIdentityLoadFailure()
      return
    case .missing:
      identityLoadError = nil
    }

    do {
      try identityService.createNewIdentity()
      pendingCreatedAccountNsec = try identityService.revealNsec()
      refreshIdentityState()
      composeError = nil
      scheduleNostrStartup(maxAttempts: IdentityLoadRetryDefaults.activeAttempts)
    } catch {
      pendingCreatedAccountNsec = nil
      composeError = error.localizedDescription
    }
  }

  func completePendingAccountCreation() {
    pendingCreatedAccountNsec = nil
  }

  @discardableResult
  func completePendingAccountCreation(
    profileName: String?,
    timeoutSeconds: TimeInterval = RelayMutationDefaults.timeoutSeconds,
    pollIntervalSeconds: TimeInterval = RelayMutationDefaults.pollIntervalSeconds
  ) async -> Bool {
    let normalizedProfileName = NostrProfileMetadata.normalizedChosenName(profileName)
    guard normalizedProfileName != nil else {
      completePendingAccountCreation()
      return true
    }

    guard
      await updateOwnProfileName(
        normalizedProfileName,
        timeoutSeconds: timeoutSeconds,
        pollIntervalSeconds: pollIntervalSeconds
      )
    else {
      return false
    }

    completePendingAccountCreation()
    return true
  }

  func importNsec(_ nsec: String) {
    guard !isRestoringBackup, restoreRecoveryError == nil, identityLoadError == nil else { return }
    contactMutations.cancel()
    reactionMutations.cancel()
    do {
      try identityService.importNsec(nsec)
      pendingCreatedAccountNsec = nil
      refreshIdentityState()
      composeError = nil
      scheduleNostrStartup(maxAttempts: IdentityLoadRetryDefaults.activeAttempts)
    } catch {
      composeError = error.localizedDescription
    }
  }

  private func signOut() throws {
    let keypair = identityService.keypair
    try identityService.clearIdentity()
    let token = PushNotificationService.shared.stopReceivingNotifications()
    schedulePushDeviceUnregistration(deviceToken: token, keypair: keypair)
    resetRuntimeSessionState()
    refreshIdentityState()
  }

  func logOut(clearLocalData: Bool) {
    guard !isRestoringBackup, restoreRecoveryError == nil else { return }
    guard !clearLocalData || requirePersistentAccountStorage() else { return }
    let ownerPubkey = identityService.pubkeyHex
    do {
      try signOut()
      contactMutations.cancel()
    } catch {
      composeError = error.localizedDescription
      return
    }

    if let ownerPubkey, clearLocalData {
      do {
        try clearLocalAccountData(ownerPubkey: ownerPubkey, clearSyncedEncryptionKey: false)
      } catch {
        composeError =
          "signed out, but some local data could not be removed. \(error.localizedDescription)"
        return
      }
    }

    composeError = nil
  }

  @discardableResult
  func deleteAccountAwaitingRelay(
    timeoutSeconds: TimeInterval = RelayMutationDefaults.timeoutSeconds,
    pollIntervalSeconds: TimeInterval = RelayMutationDefaults.pollIntervalSeconds
  ) async -> Bool {
    guard requirePersistentAccountStorage() else { return false }
    let owner = identityService.pubkeyHex
    let sourceService = nostrService
    return await contactMutations.run { [self] in
      guard !Task.isCancelled, identityService.pubkeyHex == owner, nostrService === sourceService else { return false }
      return await deleteAccountSerially(timeoutSeconds: timeoutSeconds, pollIntervalSeconds: pollIntervalSeconds)
    }
  }

  private func deleteAccountSerially(timeoutSeconds: TimeInterval, pollIntervalSeconds: TimeInterval) async -> Bool {
    guard let keypair = identityService.keypair, let ownerPubkey = identityService.pubkeyHex else {
      composeError = "you're signed out. sign in to manage this account."
      return false
    }

    let sourceService = nostrService
    var clearedFollowList = false
    do {
      try await prepareRelayMutationIfNeeded(
        timeoutSeconds: timeoutSeconds,
        pollIntervalSeconds: pollIntervalSeconds
      )
      try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
      if isRelayPublicationEnabledForCurrentProcess() {
        _ = try await publishFollowListAwaitingRelayAcceptance(followedPubkeyHexes: [])
        clearedFollowList = true
        try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
        _ = try await publishEventAwaitingRelayAcceptance(
          makeVanishEvent(
            relayURLs: try relayStore.fetchRelays().filter(\.isEnabled).map(\.url),
            signedBy: keypair
          )
        )
        try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
      }
    } catch MutationPreparationError.relayBlocked {
      return false
    } catch {
      let warning =
        clearedFollowList
        ? "deletion stopped. a relay accepted your empty public follow list. " : ""
      reportMutationError(error, ownerPubkey: ownerPubkey, sourceService: sourceService, prefix: warning)
      return false
    }

    do {
      try signOut()
    } catch {
      composeError = error.localizedDescription
      return false
    }
    do {
      try clearLocalAccountData(ownerPubkey: ownerPubkey, clearSyncedEncryptionKey: true)
    } catch {
      composeError =
        "account deletion finished, but some local data could not be removed. \(error.localizedDescription)"
      return false
    }
    composeError = nil
    return true
  }

  private func requirePersistentAccountStorage() -> Bool {
    guard isUsingRecoveryStore else { return true }
    composeError = "restart linkstr with local storage available before removing account data."
    return false
  }

  func clearLocalAccountData(ownerPubkey: String, clearSyncedEncryptionKey: Bool = false) throws {
    guard !isUsingRecoveryStore else {
      throw LocalAccountCleanupError(failures: [
        "couldn't open local storage. retry startup before removing account data."
      ])
    }
    if let clearLocalAccountDataOverride = testingOverrides.clearLocalAccountData {
      try clearLocalAccountDataOverride(ownerPubkey)
      return
    }

    var failures: [String] = []

    do {
      try messageStore.clearAllSessionData(ownerPubkey: ownerPubkey)
      ThumbnailImageCache.shared.clear()
    } catch {
      failures.append("couldn't remove local sessions and posts.")
    }

    do {
      try contactStore.clearAllContacts(ownerPubkey: ownerPubkey)
      try contactDiscovery.clear(ownerPubkey: ownerPubkey)
    } catch {
      failures.append("couldn't remove local contacts.")
    }

    do {
      try accountStateStore.deleteAccountState(ownerPubkey: ownerPubkey)
      try privatePreferenceStore.delete(ownerPubkey: ownerPubkey)
    } catch {
      failures.append("couldn't remove local account state.")
    }

    if !failures.isEmpty {
      throw LocalAccountCleanupError(failures: failures)
    }
    try LocalDataCrypto.shared.clearKey(
      ownerPubkey: ownerPubkey,
      includeSynchronizable: clearSyncedEncryptionKey
    )
  }
}

// MARK: - Misc Actions

extension AppSession {
  func markRootPostRead(postID: String) {
    guard let myPubkey = identityService.pubkeyHex else { return }
    do {
      try messageStore.markRootPostRead(postID: postID, ownerPubkey: myPubkey)
    } catch {
      report(error: error)
    }
  }

  func clearPendingSessionNavigationRequest() {
    pendingSessionNavigationRequest = nil
  }

  func clearCachedMedia() {
    do {
      try messageStore.clearCachedMedia()
      composeError = nil
    } catch {
      report(error: error)
    }
  }

  func clearCachedMetadata() {
    do {
      try messageStore.clearCachedMetadata()
      metadataRefreshRetryAfterByStorageID.removeAll(keepingCapacity: true)
      composeError = nil
    } catch {
      report(error: error)
    }
  }

  func clearableStorageUsage() async -> ManagedStorageUsage? {
    try? await messageStore.managedStorageUsage()
  }
}

// MARK: - Vanish & Account Deletion Event

extension AppSession {
  func makeVanishEvent(relayURLs: [String], signedBy keypair: Keypair) throws -> NostrEvent {
    let normalizedRelayURLs =
      Array(
        Set(
          relayURLs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        )
      )
      .sorted()

    let relayTags: [Tag]
    if normalizedRelayURLs.isEmpty {
      relayTags = try [Tag.custom(name: "relay", value: "ALL_RELAYS")]
    } else {
      relayTags = try normalizedRelayURLs.map { try Tag.custom(name: "relay", value: $0) }
    }

    return try NostrEvent.Builder<NostrEvent>(kind: .unknown(62))
      .content("account deletion request")
      .appendTags(contentsOf: relayTags)
      .build(signedBy: keypair)
  }
}
