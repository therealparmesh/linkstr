import Foundation
import NostrSDK

extension LinkstrBackup {
  func merging(_ incoming: LinkstrBackup) throws -> LinkstrBackup {
    guard owner == incoming.owner else { throw BackupError.invalidFile }
    var result = self
    result.nsec = incoming.nsec
    result.settings = incoming.settings
    try result.mergeMembership(local: self, incoming: incoming)
    result.posts = try merge(posts, incoming.posts, key: \.id) { local, remote in
      guard local.sessionID == remote.sessionID, local.sender == remote.sender,
        local.receiver == remote.receiver, local.url == remote.url,
        local.timestamp == remote.timestamp
      else { throw BackupError.conflict }
      var post = local
      if let editedAt = remote.noteEditedAt,
        Self.newerState(editedAt, remote.noteEditEventID, than: local.noteEditedAt, local.noteEditEventID)
      {
        post.note = remote.note
        post.noteEditedAt = editedAt
        post.noteEditEventID = remote.noteEditEventID
      } else if local.noteEditedAt == remote.noteEditedAt,
        local.noteEditEventID == remote.noteEditEventID, local.note != remote.note
      {
        throw BackupError.conflict
      }
      post.readAt = local.readAt ?? remote.readAt
      post.transportIDs = Array(Set(local.transportIDs + remote.transportIDs)).sorted()
      return post
    }
    result.reactions = merge(reactions, incoming.reactions, key: \.id) {
      Self.newerState($1.updatedAt, $1.eventID, than: $0.updatedAt, $0.eventID) ? $1 : $0
    }
    result.deletions = try merge(deletions, incoming.deletions, key: \.id) {
      guard $0.pubkey == $1.pubkey else { throw BackupError.conflict }
      return Self.newerState($1.updatedAt, $1.eventID, than: $0.updatedAt, $0.eventID) ? $1 : $0
    }
    result.mergeContacts(local: self, incoming: incoming)
    result.follows = merge(follows, incoming.follows, key: \.pubkey) {
      Self.newerReplaceable($1.updatedAt, $1.eventID, than: $0.updatedAt, $0.eventID) ? $1 : $0
    }
    try result.mergePreferences(local: self, incoming: incoming)
    try result.applyDeletions()
    try result.validateRecordCount()
    return result
  }

  static func newerState(_ date: Date, _ id: String?, than previous: Date?, _ previousID: String?) -> Bool {
    NostrValueNormalizer.shouldApplyStateUpdate(
      currentUpdatedAt: previous, currentEventID: previousID, incomingUpdatedAt: date, incomingEventID: id)
  }

  static func newerReplaceable(_ date: Date, _ id: String?, than previous: Date?, _ previousID: String?) -> Bool {
    NostrValueNormalizer.shouldApplyReplaceableEvent(
      currentUpdatedAt: previous, currentEventID: previousID, incomingUpdatedAt: date, incomingEventID: id)
  }

  private func merge<Value>(
    _ local: [Value], _ incoming: [Value], key: KeyPath<Value, String>,
    combine: (Value, Value) throws -> Value
  ) rethrows -> [Value] {
    var records = Dictionary(uniqueKeysWithValues: local.map { ($0[keyPath: key], $0) })
    for value in incoming {
      let id = value[keyPath: key]
      records[id] = try records[id].map { try combine($0, value) } ?? value
    }
    return records.sorted { $0.key < $1.key }.map(\.value)
  }

  private typealias MemberChanges = [String: Bool]

  private struct Membership {
    var session: Session
    var members: [Member]
    var intervals: [Interval]

    // Each boundary was observed in a complete membership snapshot. At the same instant
    // a rejoin wins, unless the final snapshot explicitly removed the member.
    var changes: [Date: MemberChanges] {
      var history: [Date: MemberChanges] = [session.createdAt: [:]]
      // Older restores could change a flag but leave the last active timestamp.
      // Keep that observation and use the intervals for the state at that time.
      for member in members { history[member.updatedAt] = [:] }
      for record in intervals {
        if let end = record.end { history[end, default: [:]][record.pubkey] = false }
      }
      for record in intervals where record.start != record.end {
        history[record.start, default: [:]][record.pubkey] = true
      }
      let tracked = Set(intervals.map(\.pubkey))
      for member in members {
        if !tracked.contains(member.pubkey) {
          history[member.updatedAt, default: [:]][member.pubkey] = member.active
        }
        if let date = session.membershipDate { history[date, default: [:]][member.pubkey] = member.active }
      }
      return history
    }

    func appendHistory(with earlier: Membership?, to periods: inout [Interval]) throws {
      let previous = earlier?.changes ?? [:]
      let current = changes
      var olderPending: MemberChanges = [:]
      var newerPending: MemberChanges = [:]
      var open: [String: Int] = [:]

      func apply(_ date: Date, _ pending: inout MemberChanges, other: inout MemberChanges) throws {
        var changed = false
        for (member, active) in pending where (open[member] != nil) != active {
          // Remember the other device's last observation until its next snapshot.
          if other[member] == nil { other[member] = !active }
          changed = true
          if let index = open.removeValue(forKey: member) {
            periods[index].end = date
          } else {
            open[member] = periods.count
            periods.append(Interval(sessionID: session.id, pubkey: member, start: date))
          }
        }
        pending.removeAll()
        // Preserve an unchanged snapshot's date for future restores. The creator stayed
        // present, so adjacent intervals have no effect on the visible timeline.
        if !changed, date != session.membershipDate, let index = open[session.creator] {
          periods[index].end = date
          open[session.creator] = periods.count
          periods.append(Interval(sessionID: session.id, pubkey: session.creator, start: date))
        }
        guard periods.count <= LinkstrBackup.maximumRecords else { throw BackupError.tooLarge }
      }

      // Replay only changes since each device's last snapshot. A full snapshot
      // takes precedence over an inferred membership at the same time.
      for date in Set(previous.keys).union(current.keys).sorted() {
        if let changes = previous[date] { olderPending.merge(changes) { _, new in new } }
        if let changes = current[date] { newerPending.merge(changes) { _, new in new } }
        if current[date] == nil || (date == earlier?.session.membershipDate && date != session.membershipDate) {
          try apply(date, &olderPending, other: &newerPending)
        } else {
          try apply(date, &newerPending, other: &olderPending)
        }
      }
    }
  }

  private var memberships: [Membership] {
    let bySession = Dictionary(grouping: members, by: \.sessionID)
    let history = Dictionary(grouping: intervals, by: \.sessionID)
    return sessions.map { session in
      var session = session
      let members = bySession[session.id, default: []]
      if session.membershipDate == nil { session.membershipDate = members.map(\.updatedAt).max() }
      return Membership(session: session, members: members, intervals: history[session.id, default: []])
    }
  }

  private mutating func mergeMembership(local: LinkstrBackup, incoming: LinkstrBackup) throws {
    var previous: [String: Membership] = [:]
    let snapshots = try merge(local.memberships, incoming.memberships, key: \.session.id) { old, new in
      guard old.session.creator == new.session.creator else { throw BackupError.conflict }
      let takeIncoming = Self.newerState(
        new.session.membershipDate ?? new.session.createdAt, new.session.membershipID,
        than: old.session.membershipDate, old.session.membershipID)
      previous[old.session.id] = takeIncoming ? old : new
      var winner = takeIncoming ? new : old
      winner.session.archived = old.session.archived
      return winner
    }
    sessions = []
    members = []
    intervals = []
    for var winner in snapshots {
      let earlier = previous[winner.session.id]
      try winner.appendHistory(with: earlier, to: &intervals)
      if let earlier {
        winner.session.createdAt = min(winner.session.createdAt, earlier.session.createdAt)
        winner.session.updatedAt = max(winner.session.updatedAt, earlier.session.updatedAt)
        let selected = Set(winner.members.map(\.pubkey))
        for var member in earlier.members where !selected.contains(member.pubkey) {
          member.active = false
          winner.members.append(member)
        }
      }
      if let date = winner.session.membershipDate {
        for index in winner.members.indices { winner.members[index].updatedAt = date }
      }
      sessions.append(winner.session)
      members.append(contentsOf: winner.members)
    }
  }

  private mutating func mergeContacts(local: LinkstrBackup, incoming: LinkstrBackup) {
    let takeFollows =
      incoming.account?.followDate.map {
        Self.newerReplaceable(
          $0, incoming.account?.followID,
          than: local.account?.followDate, local.account?.followID)
      } ?? (local.account?.followDate == nil && local.contacts.isEmpty)
    let takeProfile =
      incoming.account?.profileDate.map {
        Self.newerReplaceable(
          $0, incoming.account?.profileID,
          than: local.account?.profileDate, local.account?.profileID)
      } ?? false
    account = local.account ?? incoming.account
    if takeFollows {
      account?.followDate = incoming.account?.followDate
      account?.followID = incoming.account?.followID
      account?.followTags = incoming.account?.followTags
    }
    if takeProfile {
      account?.profileName = incoming.account?.profileName
      account?.profileContent = incoming.account?.profileContent
      account?.profileDate = incoming.account?.profileDate
      account?.profileID = incoming.account?.profileID
    }
    let retained = Set((takeFollows ? incoming.contacts : local.contacts).map(\.pubkey))
    contacts = merge(local.contacts, incoming.contacts, key: \.pubkey) { old, new in
      var contact = old
      contact.alias = old.alias ?? new.alias
      if let date = new.profileDate,
        Self.newerReplaceable(date, new.profileID, than: old.profileDate, old.profileID)
      {
        contact.profileName = new.profileName
        contact.profileDate = date
        contact.profileID = new.profileID
      }
      return contact
    }.filter { retained.contains($0.pubkey) }
  }

  private mutating func mergePreferences(local: LinkstrBackup, incoming: LinkstrBackup) throws {
    guard let keypair = Keypair(nsec: nsec) else { throw IdentityError.invalidNsec }
    let codec = PrivatePreferenceCodec()
    struct Winner { var record: Preference; let event: NostrEvent; let value: PrivatePreference }
    var winners: [String: Winner] = [:]
    for record in local.preferences + incoming.preferences {
      let event = try JSONDecoder().decode(NostrEvent.self, from: record.event)
      let value = try codec.preference(from: event, keypair: keypair)
      var record = record
      if let old = winners[value.key] {
        if old.event.id == event.id {
          record.pending = old.record.pending && record.pending
        } else if !Self.newerReplaceable(event.createdDate, event.id, than: old.event.createdDate, old.event.id) {
          continue
        }
      }
      winners[value.key] = Winner(record: record, event: event, value: value)
    }
    preferences = winners.values.map { $0.record }
    let contactIndices = Dictionary(uniqueKeysWithValues: contacts.indices.map { (contacts[$0].pubkey, $0) })
    let sessionIndices = Dictionary(uniqueKeysWithValues: sessions.indices.map { (sessions[$0].id, $0) })
    for winner in winners.values {
      switch winner.value {
      case .alias(let pubkey, let name):
        if let index = contactIndices[pubkey] { contacts[index].alias = name }
      case .archive(let sessionID, let archived):
        if let index = sessionIndices[sessionID] { sessions[index].archived = archived }
      }
    }
  }

  private mutating func applyDeletions() throws {
    let sessionsByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
    let postsByID = Dictionary(uniqueKeysWithValues: posts.map { ($0.id, $0) })
    var deletedSessions = Set<String>()
    var deletedPosts = Set<String>()
    for deletion in deletions {
      if let postID = deletion.postID {
        if let post = postsByID[postID] {
          guard post.sender == deletion.pubkey, post.sessionID == deletion.sessionID else {
            throw BackupError.conflict
          }
        }
        deletedPosts.insert(postID)
      } else {
        if let session = sessionsByID[deletion.sessionID], session.creator != deletion.pubkey {
          throw BackupError.conflict
        }
        deletedSessions.insert(deletion.sessionID)
      }
    }
    sessions.removeAll { deletedSessions.contains($0.id) }
    posts.removeAll { deletedSessions.contains($0.sessionID) || deletedPosts.contains($0.id) }
    members.removeAll { deletedSessions.contains($0.sessionID) }
    intervals.removeAll { deletedSessions.contains($0.sessionID) }
    reactions.removeAll { deletedSessions.contains($0.sessionID) || deletedPosts.contains($0.postID) }
  }
}
