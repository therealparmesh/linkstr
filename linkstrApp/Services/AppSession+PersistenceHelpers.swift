import Foundation

// MARK: - Persistence Helpers

extension AppSession {
  func hasDeletedSession(ownerPubkey: String, sessionID: String) throws -> Bool {
    try messageStore.sessionDeletionTombstone(sessionID: sessionID, ownerPubkey: ownerPubkey) != nil
  }

  func sessionDeletionAuthorityPubkey(ownerPubkey: String, sessionID: String) throws -> String? {
    if let tombstone = try messageStore.sessionDeletionTombstone(
      sessionID: sessionID,
      ownerPubkey: ownerPubkey
    ) {
      return tombstone.deletedByPubkey
    }
    return try messageStore.session(sessionID: sessionID, ownerPubkey: ownerPubkey)?.createdByPubkey
  }

  func validatedReactionInputs(
    _ incoming: ReceivedDirectMessage
  ) -> ValidatedReactionInputs? {
    guard let isActive = incoming.payload.reactionActive else { return nil }
    let emoji = incoming.payload.emoji?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !emoji.isEmpty else { return nil }
    let sessionID = incoming.payload.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sessionID.isEmpty else { return nil }
    let postID = incoming.payload.rootID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !postID.isEmpty else { return nil }
    return ValidatedReactionInputs(
      sessionID: sessionID, postID: postID, emoji: emoji, isActive: isActive)
  }
}

// MARK: - Inbound Session & Membership Resolution

extension AppSession {
  func resolveInboundSession(
    ownerPubkey: String,
    sessionID: String,
    senderPubkey: String,
    timestamp: Date,
    source: DirectMessageIngestSource
  ) -> InboundSessionResolution {
    do {
      if try hasDeletedSession(ownerPubkey: ownerPubkey, sessionID: sessionID) {
        return .ignored
      }
      guard let session = try messageStore.session(sessionID: sessionID, ownerPubkey: ownerPubkey)
      else {
        return .pending
      }
      guard
        inboundMembershipIsActive(
          sessionID: sessionID,
          senderPubkey: senderPubkey,
          timestamp: timestamp,
          source: source
        )
      else {
        if source == .live, session.membershipStateUpdatedAt.map({ $0 <= timestamp }) != false {
          return .pending
        }
        return .ignored
      }
      return .ready(session)
    } catch {
      reportIncomingPersistenceError(error)
      return .ignored
    }
  }

  func inboundMembershipIsActive(
    sessionID: String,
    senderPubkey: String,
    timestamp: Date,
    source: DirectMessageIngestSource
  ) -> Bool {
    guard let ownerPubkey = identityService.pubkeyHex else { return false }
    do {
      let membership: SessionMembership
      if let cached = membershipCache[sessionID] {
        membership = cached
      } else {
        membership = try messageStore.membership(sessionID: sessionID, ownerPubkey: ownerPubkey)
        membershipCache[sessionID] = membership
      }
      let now = Date.now
      return try [senderPubkey, ownerPubkey].allSatisfy { key in
        try membership.isActive(key, at: timestamp) && (source != .live || membership.isActive(key, at: now))
      }
    } catch {
      reportIncomingPersistenceError(error)
      return false
    }
  }
}
