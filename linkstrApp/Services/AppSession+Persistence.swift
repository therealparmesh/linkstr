import Foundation

// MARK: - Incoming Message Persistence

extension AppSession {
  func reportIncomingPersistenceError(_ error: Error) {
    nostrService.clearProcessedEventHistory()
    report(error: error)
  }

  func persistIncoming(_ incoming: ReceivedDirectMessage) {
    evaluateInitialHistoricalUnreadPolicyIfNeeded(for: incoming)
    let pending = PendingIncomingMessage(incoming)
    switch reduceIncoming(pending) {
    case .applied:
      removePendingIncomingMessage(eventID: pending.eventID)
      drainPendingIncomingMessagesIfNeeded()
    case .ignored:
      removePendingIncomingMessage(eventID: pending.eventID)
    case .pending:
      enqueuePendingIncomingMessage(pending)
    }
  }

  func reduceIncoming(_ pending: PendingIncomingMessage) -> IncomingPersistenceOutcome {
    switch pending.incoming.payload.kind {
    case .sessionDelete:
      return persistIncomingSessionDelete(pending.incoming)
    case .sessionCreate, .sessionMembers:
      return persistIncomingSessionMembers(pending.incoming)
    case .reaction:
      return persistIncomingReaction(pending.incoming)
    case .noteEdit:
      return persistIncomingNoteEdit(pending.incoming)
    case .root:
      return persistIncomingRootPost(
        pending.incoming,
        transportEventIDs: pending.transportEventIDs
      )
    case .rootDelete:
      return persistIncomingRootDeletion(pending.incoming)
    }
  }

  func enqueuePendingIncomingMessage(_ pending: PendingIncomingMessage) {
    if let index = pendingIncomingMessages.firstIndex(where: { $0.eventID == pending.eventID }) {
      pendingIncomingMessages[index].mergeDuplicate(pending.incoming)
      return
    }
    pendingIncomingMessages.append(pending)
  }

  func removePendingIncomingMessage(eventID: String) {
    pendingIncomingMessages.removeAll { $0.eventID == eventID }
  }

  func discardPendingPostUpdates(sessionID: String, rootID: String) {
    pendingIncomingMessages.removeAll { pending in
      (pending.incoming.payload.kind == .reaction || pending.incoming.payload.kind == .noteEdit)
        && pending.incoming.payload.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
          == sessionID
        && pending.incoming.payload.rootID.trimmingCharacters(in: .whitespacesAndNewlines) == rootID
    }
  }

  func drainPendingIncomingMessagesIfNeeded() {
    guard !isDrainingPendingIncomingMessages else { return }
    guard !pendingIncomingMessages.isEmpty else { return }

    isDrainingPendingIncomingMessages = true
    defer { isDrainingPendingIncomingMessages = false }

    var madeProgress = true
    while madeProgress {
      madeProgress = false
      // Applying a deletion can remove other queued events. Positions can change mid-pass.
      var finished = Set<String>()
      for pending in pendingIncomingMessages {
        switch reduceIncoming(pending) {
        case .applied:
          madeProgress = true
        case .ignored:
          break
        case .pending:
          continue
        }
        finished.insert(pending.eventID)
      }
      pendingIncomingMessages.removeAll { finished.contains($0.eventID) }
    }
  }

  func resetInitialHistoricalUnreadPolicy() {
    suppressUnreadDuringHistoricalRestore = false
    didEvalHistoricalUnreadPolicy = false
  }

  func finishInitialHistoricalRestore() {
    suppressUnreadDuringHistoricalRestore = false
    didEvalHistoricalUnreadPolicy = true
    drainPendingIncomingMessagesIfNeeded()
    discardPendingUnauthorizedHistoricalMessages()
  }

  private func discardPendingUnauthorizedHistoricalMessages() {
    guard let ownerPubkey = identityService.pubkeyHex else { return }
    pendingIncomingMessages.removeAll { pending in
      let incoming = pending.incoming
      guard incoming.source == .historical else { return false }
      switch incoming.payload.kind {
      case .root, .reaction, .noteEdit:
        let sessionID = incoming.payload.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionID.isEmpty,
          (try? messageStore.session(sessionID: sessionID, ownerPubkey: ownerPubkey)) != nil
        else { return false }
        return !inboundMembershipIsActive(
          sessionID: sessionID,
          senderPubkey: incoming.senderPubkey,
          timestamp: incoming.createdAt,
          source: .historical
        )
      case .sessionCreate, .sessionMembers, .sessionDelete, .rootDelete:
        return false
      }
    }
  }

  func evaluateInitialHistoricalUnreadPolicyIfNeeded(for incoming: ReceivedDirectMessage) {
    guard incoming.source == .historical else { return }
    guard !didEvalHistoricalUnreadPolicy else { return }
    guard let ownerPubkey = identityService.pubkeyHex else { return }

    do {
      let hasRestoredBackup = try accountStateStore.accountState(ownerPubkey: ownerPubkey)?.hasRestoredBackup ?? false
      suppressUnreadDuringHistoricalRestore =
        try !hasRestoredBackup
        && !messageStore.hasPersistedConversationState(ownerPubkey: ownerPubkey)
    } catch {
      suppressUnreadDuringHistoricalRestore = false
      reportIncomingPersistenceError(error)
    }
    didEvalHistoricalUnreadPolicy = true
  }
}

// MARK: - Incoming Session Handlers

extension AppSession {
  func persistIncomingSessionMembers(_ incoming: ReceivedDirectMessage)
    -> IncomingPersistenceOutcome
  {
    guard let ownerPubkey = identityService.pubkeyHex else { return .ignored }
    let sessionID = incoming.payload.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sessionID.isEmpty, let members = incoming.payload.normalizedMemberPubkeys(),
      incoming.payload.kind != .sessionCreate || members.contains(ownerPubkey)
    else { return .ignored }

    do {
      let applied = try applySessionSnapshotLocally(
        SessionSnapshotParams(
          ownerPubkey: ownerPubkey, sessionID: sessionID, createdByPubkey: incoming.senderPubkey,
          sessionName: incoming.payload.sessionName, memberPubkeys: members,
          updatedAt: incoming.createdAt, eventID: incoming.eventID))
      return applied ? .applied : .ignored
    } catch {
      reportIncomingPersistenceError(error)
      return .ignored
    }
  }

  func persistIncomingSessionDelete(_ incoming: ReceivedDirectMessage)
    -> IncomingPersistenceOutcome
  {
    guard let ownerPubkey = identityService.pubkeyHex else { return .ignored }

    let sessionID = incoming.payload.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sessionID.isEmpty else { return .ignored }

    do {
      guard
        let authorityPubkey = try sessionDeletionAuthorityPubkey(
          ownerPubkey: ownerPubkey,
          sessionID: sessionID
        )
      else {
        return .pending
      }
      guard authorityPubkey == incoming.senderPubkey else { return .ignored }

      try messageStore.applySessionDeletion(
        ownerPubkey: ownerPubkey,
        sessionID: sessionID,
        deletedByPubkey: incoming.senderPubkey,
        updatedAt: incoming.createdAt,
        eventID: incoming.eventID
      )
      applySessionDeletionSideEffects(sessionID: sessionID, keepPendingDeletions: true)
      return .applied
    } catch {
      reportIncomingPersistenceError(error)
      return .ignored
    }
  }

  func applySessionDeletionSideEffects(sessionID: String, keepPendingDeletions: Bool) {
    pendingIncomingMessages.removeAll { pending in
      let payload = pending.incoming.payload
      return (!keepPendingDeletions || payload.kind != .sessionDelete)
        && payload.conversationID.trimmingCharacters(in: .whitespacesAndNewlines) == sessionID
    }
    membershipCache[sessionID] = nil
    if pendingSessionNavigationRequest?.sessionID == sessionID {
      pendingSessionNavigationRequest = nil
    }
    schedulePushStateSync()
  }
}
