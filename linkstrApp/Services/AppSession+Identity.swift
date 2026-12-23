import Foundation
import NostrSDK
import SwiftData
import UIKit

// MARK: - Identity & Configuration Utilities

extension AppSession {
  var bootIdentityRetryAttemptCount: Int {
    isProtectedDataCurrentlyAvailable
      ? IdentityLoadRetryDefaults.bootAttempts
      : IdentityLoadRetryDefaults.protectedDataUnavailableBootAttempts
  }

  var configuredIdentityRetryDelayNanoseconds: UInt64 {
    testingOverrides.identityRetryDelayNanoseconds
      ?? AppSessionTimingDefaults.identityRetryDelayNanoseconds
  }

  var remoteProfileRetryNanoseconds: UInt64 {
    testingOverrides.remoteProfileLookupRetryNanoseconds
      ?? AppSessionTimingDefaults.remoteProfileLookupRetryNanoseconds
  }

  var isRunningTests: Bool {
    ProcessInfo.isTestHost
  }

  var isProtectedDataCurrentlyAvailable: Bool {
    UIApplication.shared.isProtectedDataAvailable
  }

  func loadIdentityForCurrentProcess() -> IdentityService.LoadResult {
    if let loadIdentityOverride = testingOverrides.loadIdentity {
      return loadIdentityOverride(identityService)
    }
    return identityService.loadIdentity()
  }

  func retryIdentityLoadIfNeeded(
    maxAttempts: Int,
    retryDelayNanoseconds: UInt64
  ) async {
    guard hasIdentity == false else { return }

    identityLoadRetryGeneration += 1
    let generation = identityLoadRetryGeneration
    let attemptCount = max(1, maxAttempts)
    var lastResult: IdentityService.LoadResult = .missing
    for attempt in 1...attemptCount {
      guard !isRestoringBackup, restoreRecoveryError == nil, !Task.isCancelled,
        generation == identityLoadRetryGeneration
      else { return }
      lastResult = loadIdentityForCurrentProcess()
      refreshIdentityState()
      guard hasIdentity == false else {
        identityLoadError = nil
        return
      }
      guard attempt < attemptCount, lastResult != .loaded else { break }
      try? await Task.sleep(nanoseconds: retryDelayNanoseconds)
    }

    guard !Task.isCancelled, generation == identityLoadRetryGeneration else { return }
    switch lastResult {
    case .loaded, .missing:
      identityLoadError = nil
    case .failed:
      recordIdentityLoadFailure()
    }
  }

  func recordIdentityLoadFailure() {
    identityLoadError =
      identityService.lastLoadError ?? KeychainStoreError.readFailed(errSecInteractionNotAllowed).localizedDescription
  }

  func makeLocalEventID() -> String {
    UUID().uuidString.replacingOccurrences(of: "-", with: "")
  }

  func isEnvironmentFlagEnabled(_ key: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env[key] == "1"
  }

  func shouldDisableNostrStartupForCurrentProcess() -> Bool {
    if let disableNostrStartupOverride = testingOverrides.disableNostrStartup {
      return disableNostrStartupOverride
    }

    if !isRunningTests { return false }
    return !isEnvironmentFlagEnabled("LINKSTR_ENABLE_NOSTR_IN_TESTS")
  }

  func isRelayPublicationEnabledForCurrentProcess() -> Bool {
    !shouldDisableNostrStartupForCurrentProcess()
  }

  func shouldFetchMetadataForCurrentProcess() -> Bool {
    if !isRunningTests { return true }
    return isEnvironmentFlagEnabled("LINKSTR_ENABLE_METADATA_IN_TESTS")
  }

  func shouldFetchLinkMetadataForCurrentProcess() -> Bool {
    if testingOverrides.fetchLinkPreview != nil { return true }
    return shouldFetchMetadataForCurrentProcess()
  }
}

// MARK: - Identity State

extension AppSession {
  func refreshIdentityState() {
    if !hasIdentity, identityService.keypair != nil, !isRunningTests,
      !isEnvironmentFlagEnabled("LINKSTR_SKIP_NOTIFICATION_PROMPT")
    {
      PushNotificationService.shared.registerForNotifications(requestPermission: true)
    }
    if contactDiscovery.owner != identityService.pubkeyHex { contactDiscovery.reset() }
    hasIdentity = identityService.keypair != nil
    if hasIdentity { identityLoadError = nil }
    guard let ownerPubkey = identityService.pubkeyHex else {
      resetPushSyncState()
      resetFollowListStateInMemory()
      resetRemoteProfileStateInMemory()
      resetProfileMetadataStateInMemory()
      return
    }
    preserveLocalEncryptionKey(ownerPubkey: ownerPubkey)
    if testingOverrides.skipPersistedFollowListStateLoad {
      resetFollowListStateInMemory()
      resetRemoteProfileStateInMemory()
      resetProfileMetadataStateInMemory()
      return
    }
    loadPersistedFollowListState(ownerPubkey: ownerPubkey)
    resetRemoteProfileStateInMemory()
    loadPersistedProfileMetadataState(ownerPubkey: ownerPubkey)
    schedulePushStateSync()
  }

  func preserveLocalEncryptionKey(ownerPubkey: String) {
    guard !isUsingRecoveryStore else {
      LocalDataCrypto.shared.preserveExistingKey(ownerPubkey: ownerPubkey)
      return
    }
    do {
      let hasEncryptedData =
        try modelContext.fetchCount(
          FetchDescriptor<ContactEntity>(
            predicate: #Predicate { $0.ownerPubkey == ownerPubkey && $0.encryptedAlias != "" }
          )) > 0
        || modelContext.fetchCount(
          FetchDescriptor<SessionEntity>(
            predicate: #Predicate { $0.ownerPubkey == ownerPubkey }
          )) > 0
        || modelContext.fetchCount(
          FetchDescriptor<SessionMessageEntity>(
            predicate: #Predicate { $0.ownerPubkey == ownerPubkey }
          )) > 0
        || modelContext.fetchCount(
          FetchDescriptor<SessionMemberEntity>(
            predicate: #Predicate { $0.ownerPubkey == ownerPubkey }
          )) > 0
        || modelContext.fetchCount(
          FetchDescriptor<SessionMemberIntervalEntity>(
            predicate: #Predicate { $0.ownerPubkey == ownerPubkey }
          )) > 0
        || modelContext.fetchCount(
          FetchDescriptor<SessionReactionEntity>(
            predicate: #Predicate { $0.ownerPubkey == ownerPubkey }
          )) > 0
        || modelContext.fetchCount(
          FetchDescriptor<SessionDeletionTombstoneEntity>(
            predicate: #Predicate { $0.ownerPubkey == ownerPubkey }
          )) > 0
        || modelContext.fetchCount(
          FetchDescriptor<SessionPostDeletionEntity>(
            predicate: #Predicate { $0.ownerPubkey == ownerPubkey }
          )) > 0
      if hasEncryptedData {
        LocalDataCrypto.shared.preserveExistingKey(ownerPubkey: ownerPubkey)
      }
    } catch {
      // A failed storage check must not permit replacement of a restored account's key.
      LocalDataCrypto.shared.preserveExistingKey(ownerPubkey: ownerPubkey)
      report(error: error)
    }
  }

  func resetRuntimeSessionState() {
    reactionMutations.cancel()
    preparedPrivatePreferenceOwner = nil
    let relayURLs = enabledRelayURLsSnapshot()
    stopRelayRuntime()
    primeRelayRuntimeStatusForFreshStart(relayURLs: relayURLs)
    cancelPendingOfflineToastIfNeeded()
    cancelPendingNostrStartupIfNeeded()
    pendingIncomingMessages.removeAll()
    isDrainingPendingIncomingMessages = false
    membershipCache.removeAll()
    resetInitialHistoricalUnreadPolicy()
    pendingMetadataRefreshes.removeAll()
    pendingMetadataRefreshHead = 0
    enqueuedMetadataStorageIDs.removeAll()
    metadataRefreshTask?.cancel()
    metadataRefreshTask = nil
    activeMetadataRefreshStorageID = nil
    metadataRefreshQueueGeneration += 1
    metadataRefreshRetryAfterByStorageID.removeAll()
    passiveOfflineToastGraceUntil = nil
    pendingSessionNavigationRequest = nil
    pendingCreatedAccountNsec = nil
  }

}

// MARK: - Simulator Bootstrap

#if targetEnvironment(simulator)
  extension AppSession {
    func bootstrapSimulatorIfNeeded() {
      if identityService.keypair == nil {
        try? identityService.createNewIdentity()
      }

      guard let ownerPubkey = identityService.pubkeyHex else { return }

      preserveLocalEncryptionKey(ownerPubkey: ownerPubkey)

      let contacts = fetchSimulatorContacts(ownerPubkey: ownerPubkey)
      let posts = fetchSimulatorPosts(ownerPubkey: ownerPubkey)

      guard
        let secondaryContact = resolveSimulatorContact(
          contacts: contacts,
          ownerPubkey: ownerPubkey
        )
      else { return }

      if posts.isEmpty {
        seedSimulatorSession(ownerPubkey: ownerPubkey, secondaryContact: secondaryContact)
      }

      try? modelContext.save()
    }

    private func fetchSimulatorContacts(ownerPubkey: String) -> [ContactEntity] {
      let contactsDescriptor = FetchDescriptor<ContactEntity>()
      return ((try? modelContext.fetch(contactsDescriptor)) ?? []).filter {
        $0.ownerPubkey == ownerPubkey
      }
    }

    private func fetchSimulatorPosts(ownerPubkey: String) -> [SessionMessageEntity] {
      ((try? modelContext.fetch(FetchDescriptor<SessionMessageEntity>())) ?? []).filter {
        $0.kind == .root && $0.ownerPubkey == ownerPubkey
      }
    }

    private func resolveSimulatorContact(
      contacts: [ContactEntity],
      ownerPubkey: String
    ) -> ContactEntity? {
      if let firstContact = contacts.first {
        return firstContact
      }
      let secondaryKeypair = Keypair()
      let pubkeyHex =
        secondaryKeypair?.publicKey.hex
        ?? "0000000000000000000000000000000000000000000000000000000000000001"
      let contact = try? ContactEntity(
        ownerPubkey: ownerPubkey,
        targetPubkey: pubkeyHex,
        alias: "secondary test contact"
      )
      guard let contact else { return nil }
      modelContext.insert(contact)
      return contact
    }

    private func seedSimulatorSession(ownerPubkey: String, secondaryContact: ContactEntity) {
      guard let myPubkey = identityService.pubkeyHex,
        PublicKey(hex: secondaryContact.targetPubkey) != nil
      else { return }

      let peerPubkey = secondaryContact.targetPubkey
      let sessionID = "sim-\(ownerPubkey.prefix(12))"
      let seededAt = Date.now
      guard
        (try? messageStore.applySessionSnapshot(
          .init(
            ownerPubkey: ownerPubkey, sessionID: sessionID, createdByPubkey: myPubkey,
            sessionName: "simulator session", memberPubkeys: [myPubkey, peerPubkey],
            updatedAt: seededAt, eventID: makeLocalEventID()))) == true
      else { return }
      let sampleURL = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
      let sampleEventID = UUID().uuidString.replacingOccurrences(of: "-", with: "")

      let post = try? SessionMessageEntity(
        eventID: sampleEventID,
        ownerPubkey: ownerPubkey,
        conversationID: sessionID,
        rootID: sampleEventID,
        kind: .root,
        senderPubkey: myPubkey,
        url: sampleURL,
        note: "seeded simulator post",
        timestamp: .now,
        readAt: .now,
        linkType: URLClassifier.classify(sampleURL),
        metadataTitle: "sample link"
      )
      if let post {
        modelContext.insert(post)
      }
    }
  }
#endif
