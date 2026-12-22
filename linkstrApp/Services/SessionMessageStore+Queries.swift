import Foundation
import SwiftData

// MARK: - SessionMessageStore Queries

extension SessionMessageStore {
  func reaction(storageID: String) throws -> SessionReactionEntity? {
    let descriptor = FetchDescriptor<SessionReactionEntity>(
      predicate: #Predicate { $0.storageID == storageID }
    )
    return try modelContext.fetch(descriptor).first
  }

  func sessionPostHistory(ownerPubkey: String, sessionID: String) throws -> (hasPosts: Bool, transportIDs: [String]) {
    let rootKindRaw = SessionMessageKind.root.rawValue
    let descriptor = FetchDescriptor<SessionMessageEntity>(
      predicate: #Predicate {
        $0.ownerPubkey == ownerPubkey
          && $0.conversationID == sessionID
          && $0.kindRaw == rootKindRaw
      }
    )
    let messages = try modelContext.fetch(descriptor)
    let ids = NostrValueNormalizer.dedupedNormalizedEventIDs(messages.flatMap(\.publishedTransportEventIDs))
    return (!messages.isEmpty, ids)
  }

  func hasDeletedPost(ownerPubkey: String, sessionID: String, rootID: String) throws -> Bool {
    var request = FetchDescriptor<SessionPostDeletionEntity>(
      predicate: #Predicate {
        $0.ownerPubkey == ownerPubkey && $0.sessionID == sessionID && $0.rootID == rootID
      })
    request.fetchLimit = 1
    return try modelContext.fetchCount(request) > 0
  }

  func hasRootDeletion(
    ownerPubkey: String,
    sessionID: String,
    rootID: String,
    deletedByPubkey: String
  ) throws -> Bool {
    try rootDeletion(
      ownerPubkey: ownerPubkey,
      sessionID: sessionID,
      rootID: rootID,
      deletedByPubkey: deletedByPubkey
    ) != nil
  }

  func rootDeletion(
    ownerPubkey: String,
    sessionID: String,
    rootID: String,
    deletedByPubkey: String
  ) throws -> SessionPostDeletionEntity? {
    guard let normalizedDeletedByPubkey = NostrValueNormalizer.normalizedPubkeyHex(deletedByPubkey)
    else {
      throw NostrServiceError.invalidPubkey
    }
    let storageID = SessionPostDeletionEntity.storageID(
      ownerPubkey: ownerPubkey,
      sessionID: sessionID,
      rootID: rootID,
      deletedByPubkey: normalizedDeletedByPubkey
    )
    let descriptor = FetchDescriptor<SessionPostDeletionEntity>(
      predicate: #Predicate { $0.storageID == storageID }
    )
    return try modelContext.fetch(descriptor).first
  }

  /// Returns true when this event is current, including an echo received before publication completed.
  func upsertReaction(_ params: UpsertReactionParams) throws -> Bool {
    let normalizedEmoji = params.emoji.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalizedEmoji.isEmpty else { return false }
    guard let normalizedSenderPubkey = NostrValueNormalizer.normalizedPubkeyHex(params.senderPubkey)
    else {
      throw NostrServiceError.invalidPubkey
    }
    let normalizedEventID = NostrValueNormalizer.normalizedEventID(params.eventID) ?? ""

    let storageID = SessionReactionEntity.storageID(
      ownerPubkey: params.ownerPubkey,
      sessionID: params.sessionID,
      postID: params.postID,
      emoji: normalizedEmoji,
      senderPubkey: normalizedSenderPubkey
    )
    if let existing = try reaction(storageID: storageID) {
      guard
        NostrValueNormalizer.shouldApplyStateUpdate(
          currentUpdatedAt: existing.updatedAt,
          currentEventID: existing.lastEventID,
          incomingUpdatedAt: params.updatedAt,
          incomingEventID: normalizedEventID
        )
      else {
        return existing.lastEventID == normalizedEventID && existing.updatedAt == params.updatedAt
          && existing.isActive == params.isActive
      }
      let previous = (existing.isActive, existing.updatedAt, existing.lastEventID)
      existing.isActive = params.isActive
      existing.updatedAt = params.updatedAt
      existing.lastEventID = normalizedEventID
      do { try modelContext.save() } catch {
        (existing.isActive, existing.updatedAt, existing.lastEventID) = previous
        throw error
      }
      return true
    }

    let reaction = try SessionReactionEntity(
      ownerPubkey: params.ownerPubkey, sessionID: params.sessionID, postID: params.postID,
      emoji: normalizedEmoji, senderPubkey: normalizedSenderPubkey, isActive: params.isActive,
      updatedAt: params.updatedAt, eventID: normalizedEventID
    )
    modelContext.insert(reaction)
    do { try modelContext.save() } catch {
      modelContext.delete(reaction)
      throw error
    }
    return true
  }

  func rootPost(ownerPubkey: String, sessionID: String, rootID: String) throws
    -> SessionMessageEntity?
  {
    let storageID = SessionMessageEntity.storageID(
      ownerPubkey: ownerPubkey,
      eventID: rootID
    )
    guard let message = try message(storageID: storageID),
      message.conversationID == sessionID, message.kind == .root
    else { return nil }
    return message
  }

  func markRootPostRead(postID: String, ownerPubkey: String) throws {
    let descriptor = FetchDescriptor<SessionMessageEntity>(
      predicate: #Predicate { $0.rootID == postID && $0.ownerPubkey == ownerPubkey }
    )
    let messages = try modelContext.fetch(descriptor)

    let myPubkeyHash = LocalDataCrypto.shared.digestHex(ownerPubkey)
    try markRead(
      messages.filter {
        $0.kind == .root && !$0.senderMatchesHash(myPubkeyHash) && $0.readAt == nil
      }, at: .now)
  }

  func markSessionRead(sessionID: String, ownerPubkey: String, at date: Date) throws -> Set<String> {
    let senderHash = LocalDataCrypto.shared.digestHex(ownerPubkey)
    let rootKind = SessionMessageKind.root.rawValue
    let messages = try modelContext.fetch(
      FetchDescriptor<SessionMessageEntity>(
        predicate: #Predicate {
          $0.ownerPubkey == ownerPubkey && $0.conversationID == sessionID
            && $0.kindRaw == rootKind && $0.senderPubkeyHash != senderHash && $0.readAt == nil
        }))
    try markRead(messages, at: date)
    return Set(messages.map(\.rootID))
  }

  private func markRead(_ messages: [SessionMessageEntity], at date: Date) throws {
    guard !messages.isEmpty else { return }
    for message in messages { message.readAt = date }
    do {
      try modelContext.save()
    } catch {
      for message in messages { message.readAt = nil }
      throw error
    }
  }

  func setSessionArchived(sessionID: String, ownerPubkey: String, archived: Bool) throws {
    var didChange = false

    if let session = try session(sessionID: sessionID, ownerPubkey: ownerPubkey) {
      if session.isArchived != archived {
        session.isArchived = archived
        session.updatedAt = .now
        didChange = true
      }
    }

    let descriptor = FetchDescriptor<SessionMessageEntity>(
      predicate: #Predicate {
        $0.conversationID == sessionID && $0.ownerPubkey == ownerPubkey && $0.isArchived != archived
      }
    )
    let messages = try modelContext.fetch(descriptor)
    for message in messages {
      message.isArchived = archived
      didChange = true
    }

    if didChange {
      try modelContext.save()
    }
  }

  func members(sessionID: String, ownerPubkey: String, activeOnly: Bool = true) throws
    -> [SessionMemberEntity]
  {
    if activeOnly {
      let descriptor = FetchDescriptor<SessionMemberEntity>(
        predicate: #Predicate {
          $0.ownerPubkey == ownerPubkey && $0.sessionID == sessionID && $0.isActive == true
        },
        sortBy: [SortDescriptor(\.createdAt)]
      )
      return try modelContext.fetch(descriptor)
    }

    let descriptor = FetchDescriptor<SessionMemberEntity>(
      predicate: #Predicate { $0.ownerPubkey == ownerPubkey && $0.sessionID == sessionID },
      sortBy: [SortDescriptor(\.createdAt)]
    )
    return try modelContext.fetch(descriptor)
  }

  func membership(sessionID: String, ownerPubkey: String) throws -> SessionMembership {
    let members = try members(sessionID: sessionID, ownerPubkey: ownerPubkey, activeOnly: false)
    let intervals = try modelContext.fetch(
      FetchDescriptor<SessionMemberIntervalEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey && $0.sessionID == sessionID },
        sortBy: [SortDescriptor(\.startAt)]))
    return SessionMembership(
      members: Dictionary(members.map { ($0.memberPubkeyHash, $0) }, uniquingKeysWith: { first, _ in first }),
      intervals: Dictionary(grouping: intervals, by: \.memberPubkeyHash),
      snapshotDate: members.lazy.map(\.updatedAt).max() ?? .distantPast)
  }

  func isMemberActive(
    sessionID: String,
    ownerPubkey: String,
    memberPubkey: String,
    at timestamp: Date = .now
  ) throws -> Bool {
    try membership(sessionID: sessionID, ownerPubkey: ownerPubkey).isActive(memberPubkey, at: timestamp)
  }

  func shouldApplyMemberSnapshot(
    to session: SessionEntity,
    updatedAt: Date,
    eventID: String?
  ) throws -> Bool {
    let currentDate =
      try session.membershipStateUpdatedAt
      ?? members(sessionID: session.sessionID, ownerPubkey: session.ownerPubkey, activeOnly: false).map(\.updatedAt)
      .max()
    return NostrValueNormalizer.shouldApplyStateUpdate(
      currentUpdatedAt: currentDate,
      currentEventID: session.membershipStateEventID,
      incomingUpdatedAt: updatedAt,
      incomingEventID: eventID
    )
  }

  func clearAllSessionData(ownerPubkey: String) throws {
    let messages = try modelContext.fetch(
      FetchDescriptor<SessionMessageEntity>(predicate: #Predicate { $0.ownerPubkey == ownerPubkey })
    )
    let sessions = try modelContext.fetch(
      FetchDescriptor<SessionEntity>(predicate: #Predicate { $0.ownerPubkey == ownerPubkey })
    )
    let members = try modelContext.fetch(
      FetchDescriptor<SessionMemberEntity>(predicate: #Predicate { $0.ownerPubkey == ownerPubkey })
    )
    let intervals = try modelContext.fetch(
      FetchDescriptor<SessionMemberIntervalEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey })
    )
    let reactions = try modelContext.fetch(
      FetchDescriptor<SessionReactionEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey })
    )
    let deletions = try modelContext.fetch(
      FetchDescriptor<SessionPostDeletionEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey })
    )
    let tombstones = try modelContext.fetch(
      FetchDescriptor<SessionDeletionTombstoneEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey })
    )

    let storedFileURLs = managedStoredFileURLs(for: messages)

    messages.forEach(modelContext.delete)
    sessions.forEach(modelContext.delete)
    members.forEach(modelContext.delete)
    intervals.forEach(modelContext.delete)
    reactions.forEach(modelContext.delete)
    deletions.forEach(modelContext.delete)
    tombstones.forEach(modelContext.delete)
    try modelContext.save()

    removeManagedFiles(at: storedFileURLs)
  }
}
