import Foundation

struct SessionEditSnapshot: Equatable {
  let name: String
  let members: Set<String>
  private let updatedAt: Date?
  private let eventID: String?

  init(_ session: SessionEntity, members: Set<String>) {
    name = session.name
    self.members = members
    updatedAt = session.membershipStateUpdatedAt
    eventID = session.membershipStateEventID
  }
}

// MARK: - Session Creation and Membership

extension AppSession {
  @discardableResult
  func createSessionAwaitingRelay(
    name: String,
    memberNPubs: [String],
    onCreated: ((String) -> Void)? = nil,
    timeoutSeconds: TimeInterval = RelayMutationDefaults.timeoutSeconds,
    pollIntervalSeconds: TimeInterval = RelayMutationDefaults.pollIntervalSeconds
  ) async -> Bool {
    let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalizedName.isEmpty else {
      composeError = "enter a session name."
      return false
    }

    guard let ownerPubkey = identityService.pubkeyHex else {
      composeError = "you're signed out. sign in to create sessions."
      return false
    }
    let sourceService = nostrService

    do {
      try await prepareRelayMutationIfNeeded(
        timeoutSeconds: timeoutSeconds,
        pollIntervalSeconds: pollIntervalSeconds
      )
      try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
    } catch MutationPreparationError.relayBlocked {
      return false
    } catch {
      reportMutationError(error, ownerPubkey: ownerPubkey, sourceService: sourceService)
      return false
    }

    let members = normalizedMemberPubkeys(fromNPubs: memberNPubs, myPubkey: ownerPubkey)
    return await publishAndPersistNewSession(
      ownerPubkey: ownerPubkey, name: normalizedName, members: members, onCreated: onCreated)
  }

  private func publishAndPersistNewSession(
    ownerPubkey: String,
    name: String,
    members: [String], onCreated: ((String) -> Void)?
  ) async -> Bool {
    let sourceService = nostrService
    let sessionID = makeLocalEventID()
    let now = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
    let payload = makeSessionCreatePayload(
      sessionID: sessionID,
      name: name,
      members: members,
      timestamp: now
    )

    do {
      let membershipEventID = try await publishOrLocalEventID(
        payload: payload,
        recipientPubkeyHexes: members
      )
      try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
      try applySessionSnapshotLocally(
        SessionSnapshotParams(
          ownerPubkey: ownerPubkey, sessionID: sessionID, createdByPubkey: ownerPubkey,
          sessionName: name, memberPubkeys: members, updatedAt: now, eventID: membershipEventID))
      drainPendingIncomingMessagesIfNeeded()
      // A newer snapshot or deletion can arrive before the relay acknowledges creation.
      guard try messageStore.session(sessionID: sessionID, ownerPubkey: ownerPubkey)?.createdByPubkey == ownerPubkey
      else {
        composeError = "this session is no longer available."
        return false
      }
      if let onCreated { onCreated(sessionID) } else { requestSessionNavigation(to: sessionID) }
      composeError = nil
      return true
    } catch {
      reportMutationError(error, ownerPubkey: ownerPubkey, sourceService: sourceService)
      return false
    }
  }

  private func makeSessionCreatePayload(
    sessionID: String,
    name: String,
    members: [String],
    timestamp: Date
  ) -> LinkstrPayload {
    LinkstrPayload(
      conversationID: sessionID,
      rootID: makeLocalEventID(),
      kind: .sessionCreate,
      url: nil,
      note: nil,
      timestamp: Int64(timestamp.timeIntervalSince1970),
      sessionName: name,
      memberPubkeys: members
    )
  }

  func publishOrLocalEventID(
    payload: LinkstrPayload,
    recipientPubkeyHexes: [String]
  ) async throws -> String {
    if isRelayPublicationEnabledForCurrentProcess() {
      return try await sendPayloadAwaitingRelayAcceptance(
        payload: payload,
        recipientPubkeyHexes: recipientPubkeyHexes
      ).rumorEventID
    } else {
      return makeLocalEventID()
    }
  }

  @discardableResult
  func updateSessionMembersAwaitingRelay(
    session: SessionEntity,
    basedOn original: SessionEditSnapshot,
    memberNPubs: [String],
    sessionName: String? = nil,
    timeoutSeconds: TimeInterval = RelayMutationDefaults.timeoutSeconds,
    pollIntervalSeconds: TimeInterval = RelayMutationDefaults.pollIntervalSeconds
  ) async -> Bool {
    guard let ownerPubkey = identityService.pubkeyHex else {
      composeError = "you're signed out. sign in to manage this session."
      return false
    }

    guard canManageSession(for: session) else {
      composeError = "only the session creator can manage this session."
      return false
    }
    let sourceService = nostrService
    let sessionID = session.sessionID

    do {
      try await prepareRelayMutationIfNeeded(
        timeoutSeconds: timeoutSeconds,
        pollIntervalSeconds: pollIntervalSeconds
      )
      try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
      guard let current = try messageStore.session(sessionID: sessionID, ownerPubkey: ownerPubkey) else {
        composeError = "this session is no longer available."
        return false
      }
      return await publishAndPersistMemberUpdate(
        session: current, ownerPubkey: ownerPubkey, original: original,
        members: normalizedMemberPubkeys(fromNPubs: memberNPubs, myPubkey: ownerPubkey),
        sessionName: sessionName
      )
    } catch MutationPreparationError.relayBlocked {
      return false
    } catch {
      reportMutationError(error, ownerPubkey: ownerPubkey, sourceService: sourceService)
      return false
    }
  }

  private func publishAndPersistMemberUpdate(
    session: SessionEntity,
    ownerPubkey: String,
    original: SessionEditSnapshot,
    members: [String],
    sessionName: String?
  ) async -> Bool {
    let sourceService = nostrService
    let sessionID = session.sessionID
    let previousTimestamp = session.membershipStateUpdatedAt ?? session.updatedAt
    do {
      let timestamp = try await nextPublicationTimestamp(
        after: previousTimestamp, subject: "session update", publicationOverridden: testingOverrides.sendPayload != nil
      )
      try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
      guard let current = try messageStore.session(sessionID: sessionID, ownerPubkey: ownerPubkey) else {
        composeError = "this session is no longer available."
        return false
      }
      // Recheck the editor's baseline after both the relay and timestamp waits.
      let active = try activeMemberPubkeys(sessionID: sessionID, ownerPubkey: ownerPubkey)
      guard canManageSession(for: current), original == SessionEditSnapshot(current, members: Set(active)) else {
        composeError = "this session changed on another device. review it and try again."
        return false
      }
      let payload = makeSessionMembersPayload(
        session: current, name: sessionName ?? current.name, members: members,
        timestamp: Date(timeIntervalSince1970: TimeInterval(timestamp))
      )
      let updateRecipients = NostrValueNormalizer.dedupedNormalizedPubkeyHexes(active + members)
      let membershipEventID = try await publishOrLocalEventID(payload: payload, recipientPubkeyHexes: updateRecipients)
      try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
      return try persistMemberUpdate(payload, ownerPubkey: ownerPubkey, members: members, eventID: membershipEventID)
    } catch {
      reportMutationError(error, ownerPubkey: ownerPubkey, sourceService: sourceService)
      return false
    }
  }

  private func persistMemberUpdate(
    _ payload: LinkstrPayload, ownerPubkey: String, members: [String], eventID: String
  ) throws -> Bool {
    guard let current = try messageStore.session(sessionID: payload.conversationID, ownerPubkey: ownerPubkey) else {
      composeError = "this session is no longer available."
      return false
    }
    if current.membershipStateEventID == NostrValueNormalizer.normalizedEventID(eventID) {
      composeError = nil
      return true
    }
    let updatedAt = Date(timeIntervalSince1970: TimeInterval(payload.timestamp))
    guard
      try applySessionSnapshotLocally(
        SessionSnapshotParams(
          ownerPubkey: ownerPubkey, sessionID: payload.conversationID, createdByPubkey: ownerPubkey,
          sessionName: payload.sessionName, memberPubkeys: members, updatedAt: updatedAt, eventID: eventID))
    else {
      composeError = "this session changed on another device. review it and try again."
      return false
    }
    drainPendingIncomingMessagesIfNeeded()
    composeError = nil
    return true
  }

  private func makeSessionMembersPayload(
    session: SessionEntity,
    name: String,
    members: [String],
    timestamp: Date
  ) -> LinkstrPayload {
    LinkstrPayload(
      conversationID: session.sessionID,
      rootID: makeLocalEventID(),
      kind: .sessionMembers,
      url: nil,
      note: nil,
      timestamp: Int64(timestamp.timeIntervalSince1970),
      sessionName: name,
      memberPubkeys: members
    )
  }
}
