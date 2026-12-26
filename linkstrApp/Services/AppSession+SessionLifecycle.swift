import Foundation
import SwiftData

// MARK: - Boot & Lifecycle

extension AppSession {
  func boot() async {
    guard !isBooting, !didFinishBoot else { return }
    isBooting = true
    didFinishBoot = false
    bootStatusMessage = "loading account…"
    defer {
      isBooting = false
    }

    restoreRecoveryError = nil
    do {
      if try await finishBackupActivation() {
        didRestoreBackup = true
        return
      }
    } catch {
      restoreRecoveryError = error.localizedDescription
      return
    }

    await retryIdentityLoadIfNeeded(
      maxAttempts: bootIdentityRetryAttemptCount,
      retryDelayNanoseconds: configuredIdentityRetryDelayNanoseconds
    )

    #if targetEnvironment(simulator)
      if isEnvironmentFlagEnabled("LINKSTR_SIM_BOOTSTRAP") {
        bootStatusMessage = "preparing simulator account…"
        bootstrapSimulatorIfNeeded()
        refreshIdentityState()
      }
    #endif

    do {
      bootStatusMessage = "connecting relays…"
      try reloadRelayConfiguration()
      pruneRuntimeRelayStatusCache()
    } catch {
      composeError = error.localizedDescription
    }
    bootStatusMessage = "starting session…"
    beginForegroundCycle()
    didFinishBoot = true
    scheduleNostrStartup(maxAttempts: IdentityLoadRetryDefaults.activeAttempts)
  }

  func handleAppDidBecomeActive() {
    guard !isForeground else { return }
    beginForegroundCycle()
    if hasIdentity && !isRunningTests && !isEnvironmentFlagEnabled("LINKSTR_SKIP_NOTIFICATION_PROMPT") {
      PushNotificationService.shared.registerForNotifications(requestPermission: false)
    }
    guard didFinishBoot else { return }
    if identityService.keypair != nil {
      schedulePushStateSync()
    }
    scheduleNostrStartup(maxAttempts: IdentityLoadRetryDefaults.activeAttempts)
  }

  func handleAppDidLeaveForeground() {
    let relayURLs = enabledRelayURLsSnapshot()
    isForeground = false
    observedHealthyRelayThisForeground = false
    passiveOfflineToastGraceUntil = nil
    cancelPendingOfflineToastIfNeeded()
    cancelPendingNostrStartupIfNeeded()
    stopRelayRuntime(preservingHistory: true)
    primeRelayRuntimeStatusForFreshStart(relayURLs: relayURLs)
  }

  func handleProtectedDataDidBecomeAvailable() {
    if restoreRecoveryError != nil {
      Task { await boot() }
      return
    }
    guard didFinishBoot, isForeground else { return }
    scheduleNostrStartup(maxAttempts: IdentityLoadRetryDefaults.protectedDataAttempts)
  }

  func retryIdentityRecovery() {
    guard didFinishBoot else { return }
    scheduleNostrStartup(maxAttempts: IdentityLoadRetryDefaults.protectedDataAttempts)
  }

  func handlePushDeviceTokenDidChange() {
    schedulePushStateSync()
  }

  func report(error: Error) {
    composeError = error.localizedDescription
  }

  func requestSessionNavigation(to sessionID: String) {
    let normalizedID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalizedID.isEmpty else { return }
    pendingSessionNavigationRequest = SessionNavigationRequest(sessionID: normalizedID)
  }

  var shouldPresentComposeErrorToast: Bool {
    !formMutationContexts.values.contains {
      $0.ownerPubkey == identityService.pubkeyHex && $0.serviceID == ObjectIdentifier(nostrService)
    }
  }

  func performFormMutation(_ operation: () async -> Bool) async -> FormMutationResult {
    guard !Task.isCancelled else { return FormMutationResult(didSucceed: false, errorMessage: nil) }
    let ownerPubkey = identityService.pubkeyHex
    let sourceService = nostrService
    let requestID = UUID()
    formMutationContexts[requestID] = (ownerPubkey, ObjectIdentifier(sourceService))
    defer { formMutationContexts[requestID] = nil }

    let didSucceed = await operation()
    guard !Task.isCancelled, identityService.pubkeyHex == ownerPubkey, nostrService === sourceService else {
      return FormMutationResult(didSucceed: false, errorMessage: nil)
    }
    let errorMessage = didSucceed ? nil : (takeComposeError() ?? "couldn’t complete this action. try again.")
    return FormMutationResult(didSucceed: didSucceed, errorMessage: errorMessage)
  }

  func takeComposeError() -> String? {
    let message = composeError?.trimmingCharacters(in: .whitespacesAndNewlines)
    composeError = nil
    guard let message, !message.isEmpty else { return nil }
    return message
  }

}

// MARK: - Session Lifecycle & Archive

extension AppSession {
  func canManageSession(for session: SessionEntity) -> Bool {
    guard let myPubkey = identityService.pubkeyHex else { return false }
    return session.ownerPubkey == myPubkey && session.createdByPubkey == myPubkey
  }

  func isCurrentUserActiveMember(of session: SessionEntity, at timestamp: Date = .now) -> Bool {
    isCurrentUserActiveMember(
      sessionID: session.sessionID,
      ownerPubkey: session.ownerPubkey,
      at: timestamp
    )
  }

  func isCurrentUserActiveMember(
    sessionID: String,
    ownerPubkey: String,
    at timestamp: Date = .now
  ) -> Bool {
    guard let myPubkey = identityService.pubkeyHex else { return false }
    do {
      return try messageStore.isMemberActive(
        sessionID: sessionID,
        ownerPubkey: ownerPubkey,
        memberPubkey: myPubkey,
        at: timestamp
      )
    } catch {
      return false
    }
  }

  @discardableResult
  func setSessionArchived(sessionID: String, archived: Bool) -> Bool {
    guard identityService.pubkeyHex != nil else { return false }
    do {
      try savePrivatePreference(.archive(sessionID: sessionID, archived: archived))
      return true
    } catch is DecodingError {
      composeError = "couldn’t read the saved archive setting for this session."
      return false
    } catch {
      report(error: error)
      return false
    }
  }

  @discardableResult
  func applySessionSnapshotLocally(_ params: SessionSnapshotParams) throws -> Bool {
    guard try messageStore.applySessionSnapshot(params) else { return false }
    membershipCache[params.sessionID] = nil
    try restorePrivateArchive(sessionID: params.sessionID)
    return true
  }
}
