import Foundation
import NostrSDK

extension AppSession {
  @discardableResult
  func deleteSessionAwaitingRelay(
    _ session: SessionEntity,
    timeoutSeconds: TimeInterval = RelayMutationDefaults.timeoutSeconds,
    pollIntervalSeconds: TimeInterval = RelayMutationDefaults.pollIntervalSeconds
  ) async -> Bool {
    guard !Task.isCancelled else { return false }
    guard let keypair = identityService.keypair else {
      composeError = "you're signed out. sign in to manage this session."
      return false
    }
    guard canManageSession(for: session) else {
      composeError = "only the session creator can delete this session."
      return false
    }
    let owner = keypair.publicKey.hex
    let sessionID = session.sessionID
    let sourceService = nostrService
    do {
      try await prepareRelayMutationIfNeeded(
        timeoutSeconds: timeoutSeconds, pollIntervalSeconds: pollIntervalSeconds
      )
      try checkMutationContext(ownerPubkey: owner, sourceService: sourceService)
      guard let current = try messageStore.session(sessionID: sessionID, ownerPubkey: owner),
        canManageSession(for: current)
      else {
        composeError = "this session is no longer available."
        return false
      }
      let draft = try makeSessionDeletionDraft(sessionID: sessionID, owner: owner)
      if isRelayPublicationEnabledForCurrentProcess() {
        return await publishSessionDeletion(draft: draft, keypair: keypair)
      }
      try persistSessionDeletion(draft, eventID: makeLocalEventID())
      composeError = nil
      return true
    } catch MutationPreparationError.relayBlocked {
      return false
    } catch {
      reportMutationError(error, ownerPubkey: owner, sourceService: sourceService)
      return false
    }
  }

  private func publishSessionDeletion(draft: SessionDeletionDraft, keypair: Keypair) async -> Bool {
    let sourceService = nostrService
    do {
      let deletionEventID = try await sendPayloadAwaitingRelayAcceptance(
        payload: draft.payload,
        recipientPubkeyHexes: draft.recipientPubkeys
      ).rumorEventID
      try checkMutationContext(ownerPubkey: draft.ownerPubkey, sourceService: sourceService)
      try persistSessionDeletion(draft, eventID: deletionEventID)

      guard !draft.publishedTransportEventIDs.isEmpty else {
        composeError =
          draft.hadStoredRootPosts
          ? "session deleted, but older relay copies of its posts may remain."
          : nil
        return true
      }

      await requestRelayDeletionForSession(draft: draft, keypair: keypair)
      try checkMutationContext(ownerPubkey: draft.ownerPubkey, sourceService: sourceService)
      return true
    } catch {
      reportMutationError(error, ownerPubkey: draft.ownerPubkey, sourceService: sourceService)
      return false
    }
  }

  private func requestRelayDeletionForSession(draft: SessionDeletionDraft, keypair: Keypair) async {
    let sourceService = nostrService
    do {
      _ = try await publishEventAwaitingRelayAcceptance(
        makeRelayDeletionEvent(
          publishedTransportEventIDs: draft.publishedTransportEventIDs,
          reason: "linkstr session deletion request",
          signedBy: keypair
        )
      )
      try checkMutationContext(ownerPubkey: draft.ownerPubkey, sourceService: sourceService)
      composeError = nil
    } catch {
      guard !Task.isCancelled, identityService.pubkeyHex == draft.ownerPubkey,
        nostrService === sourceService
      else { return }
      NSLog("Session relay deletion request failed: \(error.localizedDescription)")
      composeError = "session deleted, but older relay copies of its posts may remain."
    }
  }

  private func makeSessionDeletionDraft(sessionID: String, owner: String) throws -> SessionDeletionDraft {
    let history = try messageStore.sessionPostHistory(ownerPubkey: owner, sessionID: sessionID)
    return SessionDeletionDraft(
      payload: LinkstrPayload(
        conversationID: sessionID,
        rootID: makeLocalEventID(),
        kind: .sessionDelete,
        url: nil,
        note: nil,
        timestamp: Int64(Date.now.timeIntervalSince1970)
      ),
      ownerPubkey: owner,
      recipientPubkeys: try resolveDeletionRecipients(sessionID: sessionID, ownerPubkey: owner),
      hadStoredRootPosts: history.hasPosts,
      publishedTransportEventIDs: history.transportIDs
    )
  }

  private func persistSessionDeletion(_ draft: SessionDeletionDraft, eventID: String) throws {
    let sessionID = draft.payload.conversationID
    try messageStore.applySessionDeletion(
      ownerPubkey: draft.ownerPubkey,
      sessionID: sessionID,
      deletedByPubkey: draft.ownerPubkey,
      updatedAt: Date(timeIntervalSince1970: TimeInterval(draft.payload.timestamp)),
      eventID: eventID
    )
    applySessionDeletionSideEffects(sessionID: sessionID, keepPendingDeletions: false)
  }

}
