import Foundation
import SwiftData

// MARK: - SessionMessageStore Deletions

extension SessionMessageStore {
  func applySessionDeletion(
    ownerPubkey: String,
    sessionID: String,
    deletedByPubkey: String,
    updatedAt: Date,
    eventID: String
  ) throws {
    guard let normalizedDeletedByPubkey = NostrValueNormalizer.normalizedPubkeyHex(deletedByPubkey)
    else {
      throw NostrServiceError.invalidPubkey
    }
    let normalizedEventID = NostrValueNormalizer.normalizedEventID(eventID) ?? ""
    if let existing = try sessionDeletionTombstone(sessionID: sessionID, ownerPubkey: ownerPubkey) {
      guard
        NostrValueNormalizer.shouldApplyStateUpdate(
          currentUpdatedAt: existing.updatedAt,
          currentEventID: existing.lastEventID,
          incomingUpdatedAt: updatedAt,
          incomingEventID: normalizedEventID
        )
      else {
        return
      }
      existing.updatedAt = updatedAt
      existing.lastEventID = normalizedEventID
    } else {
      let tombstone = try SessionDeletionTombstoneEntity(
        ownerPubkey: ownerPubkey,
        sessionID: sessionID,
        deletedByPubkey: normalizedDeletedByPubkey,
        updatedAt: updatedAt,
        eventID: normalizedEventID
      )
      modelContext.insert(tombstone)
    }

    let storedFileURLs = try purgeSessionDataRecords(
      ownerPubkey: ownerPubkey,
      sessionID: sessionID
    )
    try modelContext.save()
    removeManagedFiles(at: storedFileURLs)
  }

  func applyRootDeletion(_ params: ApplyRootDeletionParams) throws {
    guard let author = NostrValueNormalizer.normalizedPubkeyHex(params.deletedByPubkey) else {
      throw NostrServiceError.invalidPubkey
    }
    let owner = params.ownerPubkey
    let sessionID = params.sessionID
    let rootID = params.rootID
    let post = try rootPost(ownerPubkey: owner, sessionID: sessionID, rootID: rootID)
    if let post, !post.senderMatchesHash(LocalDataCrypto.shared.digestHex(author)) { return }
    let reactions = try modelContext.fetch(
      FetchDescriptor<SessionReactionEntity>(
        predicate: #Predicate {
          $0.ownerPubkey == owner && $0.sessionID == sessionID && $0.postID == rootID
        }))
    let updated = try upsertDeletionEntity(
      params: params, normalizedDeletedByPubkey: author,
      normalizedEventID: NostrValueNormalizer.normalizedEventID(params.eventID) ?? "")
    guard updated || post != nil || !reactions.isEmpty else { return }

    let files = post.map { managedStoredFileURLs(for: [$0]) } ?? []
    if let post { modelContext.delete(post) }
    reactions.forEach(modelContext.delete)
    try modelContext.save()
    removeManagedFiles(at: files)
  }

  private func upsertDeletionEntity(
    params: ApplyRootDeletionParams,
    normalizedDeletedByPubkey: String,
    normalizedEventID: String
  ) throws -> Bool {
    if let existingDeletion = try rootDeletion(
      ownerPubkey: params.ownerPubkey, sessionID: params.sessionID, rootID: params.rootID,
      deletedByPubkey: normalizedDeletedByPubkey
    ) {
      if NostrValueNormalizer.shouldApplyStateUpdate(
        currentUpdatedAt: existingDeletion.updatedAt,
        currentEventID: existingDeletion.lastEventID,
        incomingUpdatedAt: params.updatedAt,
        incomingEventID: normalizedEventID
      ) {
        existingDeletion.updatedAt = params.updatedAt
        existingDeletion.lastEventID = normalizedEventID
        return true
      }
    } else {
      let deletion = try SessionPostDeletionEntity(
        ownerPubkey: params.ownerPubkey,
        sessionID: params.sessionID,
        rootID: params.rootID,
        deletedByPubkey: normalizedDeletedByPubkey,
        updatedAt: params.updatedAt,
        eventID: normalizedEventID
      )
      modelContext.insert(deletion)
      return true
    }
    return false
  }

  func purgeSessionDataRecords(
    ownerPubkey: String,
    sessionID: String
  ) throws -> Set<URL> {
    let messages = try modelContext.fetch(
      FetchDescriptor<SessionMessageEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey && $0.conversationID == sessionID }
      )
    )
    let sessions = try modelContext.fetch(
      FetchDescriptor<SessionEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey && $0.sessionID == sessionID }
      )
    )
    let members = try modelContext.fetch(
      FetchDescriptor<SessionMemberEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey && $0.sessionID == sessionID }
      )
    )
    let intervals = try modelContext.fetch(
      FetchDescriptor<SessionMemberIntervalEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey && $0.sessionID == sessionID }
      )
    )
    let reactions = try modelContext.fetch(
      FetchDescriptor<SessionReactionEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey && $0.sessionID == sessionID }
      )
    )
    let deletions = try modelContext.fetch(
      FetchDescriptor<SessionPostDeletionEntity>(
        predicate: #Predicate { $0.ownerPubkey == ownerPubkey && $0.sessionID == sessionID }
      )
    )

    let storedFileURLs = managedStoredFileURLs(for: messages)
    messages.forEach(modelContext.delete)
    sessions.forEach(modelContext.delete)
    members.forEach(modelContext.delete)
    intervals.forEach(modelContext.delete)
    reactions.forEach(modelContext.delete)
    deletions.forEach(modelContext.delete)
    return storedFileURLs
  }
}
