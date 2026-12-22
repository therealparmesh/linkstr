import Foundation
import SwiftData

struct ApplyRootDeletionParams {
  let ownerPubkey: String
  let sessionID: String
  let rootID: String
  let deletedByPubkey: String
  let updatedAt: Date
  let eventID: String
}

struct UpsertReactionParams {
  let ownerPubkey: String
  let sessionID: String
  let postID: String
  let emoji: String
  let senderPubkey: String
  let isActive: Bool
  let updatedAt: Date
  let eventID: String
}

struct SessionMembership {
  let members: [String: SessionMemberEntity]
  let intervals: [String: [SessionMemberIntervalEntity]]
  let snapshotDate: Date

  func isActive(_ pubkey: String, at timestamp: Date) throws -> Bool {
    guard let key = NostrValueNormalizer.normalizedPubkeyHex(pubkey) else { throw NostrServiceError.invalidPubkey }
    let hash = LocalDataCrypto.shared.digestHex(key)
    // The latest snapshot takes precedence over stale open intervals left by older restores.
    if let member = members[hash], timestamp >= snapshotDate || intervals[hash] == nil {
      return member.updatedAt <= timestamp && member.isActive && member.memberPubkey == key
    }
    guard let history = intervals[hash],
      let match = history.last(where: { $0.contains(timestamp) }), match.memberPubkey == key
    else { return false }
    // A stale open interval cannot override a recorded departure.
    return !history.contains { interval in
      guard let end = interval.endAt else { return false }
      return match.startAt < end && end <= timestamp
    }
  }
}

@MainActor
final class SessionMessageStore {
  let modelContext: ModelContext

  init(modelContext: ModelContext) {
    self.modelContext = modelContext
  }

  func insert(_ message: SessionMessageEntity) throws {
    modelContext.insert(message)
    do {
      try modelContext.save()
    } catch {
      modelContext.delete(message)
      throw error
    }
  }

  func message(storageID: String) throws -> SessionMessageEntity? {
    var descriptor = FetchDescriptor<SessionMessageEntity>(
      predicate: #Predicate { $0.storageID == storageID }
    )
    descriptor.fetchLimit = 1
    return try modelContext.fetch(descriptor).first
  }

  func session(sessionID: String, ownerPubkey: String) throws -> SessionEntity? {
    let storageID = SessionEntity.storageID(ownerPubkey: ownerPubkey, sessionID: sessionID)
    let descriptor = FetchDescriptor<SessionEntity>(
      predicate: #Predicate { $0.storageID == storageID }
    )
    return try modelContext.fetch(descriptor).first
  }

  func sessionDeletionTombstone(sessionID: String, ownerPubkey: String) throws
    -> SessionDeletionTombstoneEntity?
  {
    let storageID = SessionDeletionTombstoneEntity.storageID(
      ownerPubkey: ownerPubkey,
      sessionID: sessionID
    )
    let descriptor = FetchDescriptor<SessionDeletionTombstoneEntity>(
      predicate: #Predicate { $0.storageID == storageID }
    )
    return try modelContext.fetch(descriptor).first
  }

  func hasPersistedConversationState(ownerPubkey: String) throws -> Bool {
    var sessionDescriptor = FetchDescriptor<SessionEntity>(
      predicate: #Predicate { $0.ownerPubkey == ownerPubkey }
    )
    sessionDescriptor.fetchLimit = 1
    if !(try modelContext.fetch(sessionDescriptor)).isEmpty {
      return true
    }

    let rootKindRaw = SessionMessageKind.root.rawValue
    var messageDescriptor = FetchDescriptor<SessionMessageEntity>(
      predicate: #Predicate {
        $0.ownerPubkey == ownerPubkey && $0.kindRaw == rootKindRaw
      }
    )
    messageDescriptor.fetchLimit = 1
    if !(try modelContext.fetch(messageDescriptor)).isEmpty {
      return true
    }

    var tombstoneDescriptor = FetchDescriptor<SessionDeletionTombstoneEntity>(
      predicate: #Predicate { $0.ownerPubkey == ownerPubkey }
    )
    tombstoneDescriptor.fetchLimit = 1
    return !(try modelContext.fetch(tombstoneDescriptor)).isEmpty
  }

  // A confirmation and an incoming snapshot must agree about which name and members won.
  func applySessionSnapshot(_ params: SessionSnapshotParams) throws -> Bool {
    let owner = params.ownerPubkey
    let id = params.sessionID
    let date = params.updatedAt
    let members = params.memberPubkeys
    let eventID = NostrValueNormalizer.normalizedEventID(params.eventID)
    guard members.contains(params.createdByPubkey),
      try sessionDeletionTombstone(sessionID: id, ownerPubkey: owner) == nil
    else { return false }

    let name = params.sessionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let existing = try session(sessionID: id, ownerPubkey: owner)
    if let existing {
      guard existing.createdByPubkey == params.createdByPubkey,
        try shouldApplyMemberSnapshot(to: existing, updatedAt: date, eventID: params.eventID)
      else { return false }
    } else {
      guard !name.isEmpty, members.contains(owner) else { return false }
    }
    // Save unrelated changes first so rollback only affects this snapshot update.
    try modelContext.save()
    do {
      let entity: SessionEntity
      if let existing {
        let latest = max(existing.updatedAt, date)
        if !name.isEmpty, name != existing.name {
          try existing.updateName(name, updatedAt: latest)
        } else {
          existing.updatedAt = latest
        }
        entity = existing
      } else {
        entity = try SessionEntity(
          ownerPubkey: owner, sessionID: id, name: name, createdByPubkey: params.createdByPubkey,
          createdAt: date, updatedAt: date)
        modelContext.insert(entity)
      }
      try updateMembers(members, of: entity, at: date, eventID: eventID)
      entity.membershipStateUpdatedAt = date
      entity.membershipStateEventID = eventID
      try modelContext.save()
      return true
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  private func updateMembers(
    _ normalizedMembers: [String], of session: SessionEntity, at updatedAt: Date, eventID: String?
  ) throws {
    let ownerPubkey = session.ownerPubkey
    let sessionID = session.sessionID
    let current = try membership(sessionID: sessionID, ownerPubkey: ownerPubkey)
    var remaining = current.members
    // Older restores could disagree with the last snapshot in either direction.
    // Preserve that snapshot before the new one replaces it.
    for (hash, member) in current.members {
      let intervals = current.intervals[hash, default: []]
      if !member.isActive {
        close(intervals, at: current.snapshotDate, eventID: session.membershipStateEventID)
      } else if member.updatedAt < updatedAt && !intervals.contains(where: { $0.endAt == nil }) {
        modelContext.insert(
          try SessionMemberIntervalEntity(
            ownerPubkey: ownerPubkey, sessionID: sessionID, memberPubkey: member.memberPubkey,
            startAt: member.updatedAt, endAt: updatedAt, endEventID: eventID))
      }
    }
    for key in normalizedMembers {
      let hash = LocalDataCrypto.shared.digestHex(key)
      let intervals = current.intervals[hash, default: []]
      if let member = remaining.removeValue(forKey: hash) {
        guard member.updatedAt <= updatedAt else { continue }
        member.apply(isActive: true, updatedAt: updatedAt)
      } else {
        modelContext.insert(
          try SessionMemberEntity(
            ownerPubkey: ownerPubkey, sessionID: sessionID, memberPubkey: key,
            createdAt: updatedAt, updatedAt: updatedAt))
      }
      if !intervals.contains(where: { $0.endAt == nil }) {
        modelContext.insert(
          try SessionMemberIntervalEntity(
            ownerPubkey: ownerPubkey, sessionID: sessionID, memberPubkey: key, startAt: updatedAt,
            startEventID: eventID))
      }
    }
    for member in remaining.values where member.isActive && member.updatedAt <= updatedAt {
      member.apply(isActive: false, updatedAt: updatedAt)
      close(current.intervals[member.memberPubkeyHash, default: []], at: updatedAt, eventID: eventID)
    }
    // Every snapshot starts a new creator period, so backups keep updates that changed no members.
    let creator = current.intervals[LocalDataCrypto.shared.digestHex(session.createdByPubkey), default: []]
    if let period = creator.last(where: { $0.endAt == nil }), period.startAt < updatedAt {
      close([period], at: updatedAt, eventID: eventID)
      modelContext.insert(
        try SessionMemberIntervalEntity(
          ownerPubkey: ownerPubkey, sessionID: sessionID, memberPubkey: session.createdByPubkey,
          startAt: updatedAt, startEventID: eventID))
    }
  }

  private func close(_ intervals: [SessionMemberIntervalEntity], at date: Date, eventID: String?) {
    for interval in intervals where interval.endAt == nil {
      interval.endAt = max(interval.startAt, date)
      interval.endEventID = eventID
    }
  }
}
