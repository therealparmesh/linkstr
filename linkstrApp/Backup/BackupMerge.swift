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

  private struct Snapshot {
    var eventID: String?
    var members: Set<String>

    // Live sync keeps the newer event at equal timestamps. Copies without event IDs keep
    // only the members they agree on.
    static func resolve(_ old: Snapshot, _ new: Snapshot) -> Snapshot {
      guard old.eventID == new.eventID else {
        return LinkstrBackup.newerState(.distantPast, new.eventID, than: .distantPast, old.eventID) ? new : old
      }
      return Snapshot(eventID: old.eventID, members: old.members.intersection(new.members))
    }
  }

  private struct Membership {
    var session: Session
    var members: [Member]
    var snapshots: [Date: Snapshot]

    // Every snapshot starts a new creator period, so later restores keep updates that changed no members.
    func appendHistory(to periods: inout [Interval]) throws {
      var open: [String: Int] = [:]
      for (date, snapshot) in snapshots.sorted(by: { $0.key < $1.key }) {
        for (member, index) in open where member == session.creator || !snapshot.members.contains(member) {
          periods[index].end = date
          periods[index].endEventID = snapshot.eventID
          open[member] = nil
        }
        for member in snapshot.members.sorted() where open[member] == nil {
          open[member] = periods.count
          periods.append(Interval(sessionID: session.id, pubkey: member, start: date, startEventID: snapshot.eventID))
        }
        guard periods.count <= LinkstrBackup.maximumRecords else { throw BackupError.tooLarge }
      }
    }
  }

  private var memberships: [Membership] {
    let bySession = Dictionary(grouping: members, by: \.sessionID)
    let history = Dictionary(grouping: intervals, by: \.sessionID)
    return sessions.map { session in
      var session = session
      let members = bySession[session.id, default: []]
      var intervals = history[session.id, default: []]
      if session.membershipDate == nil { session.membershipDate = members.map(\.updatedAt).max() }
      // Sessions from before membership periods existed have only member records.
      if intervals.isEmpty {
        intervals = members.map {
          Interval(
            sessionID: session.id, pubkey: $0.pubkey, start: $0.createdAt,
            end: $0.active ? nil : max($0.createdAt, $0.updatedAt))
        }
      }
      return Membership(session: session, members: members, snapshots: Self.snapshots(session, members, intervals))
    }
  }

  // Each boundary comes from a complete snapshot, so the periods containing it list that snapshot's
  // members. Older restores could keep a member's last active time without a boundary.
  private static func snapshots(_ session: Session, _ members: [Member], _ intervals: [Interval]) -> [Date: Snapshot] {
    guard let final = session.membershipDate else { return [:] }
    var dates = Set(members.map(\.updatedAt)).union([final])
    var eventIDs: [Date: String] = [:]
    let boundaries =
      intervals.map { ($0.start, $0.startEventID) }
      + intervals.compactMap { interval in interval.end.map { ($0, interval.endEventID) } }
    for (date, eventID) in boundaries {
      dates.insert(date)
      if let eventID, newerState(date, eventID, than: date, eventIDs[date]) { eventIDs[date] = eventID }
    }
    if let eventID = session.membershipID { eventIDs[final] = eventID }
    let active = Set(members.filter(\.active).map(\.pubkey))
    return Dictionary(
      uniqueKeysWithValues: dates.map { date in
        let present =
          date >= final
          ? active : Set(intervals.filter { $0.start <= date && $0.end.map { date < $0 } != false }.map(\.pubkey))
        return (date, Snapshot(eventID: eventIDs[date], members: present))
      })
  }

  private mutating func mergeMembership(local: LinkstrBackup, incoming: LinkstrBackup) throws {
    let merged = try merge(local.memberships, incoming.memberships, key: \.session.id) { old, new in
      guard old.session.creator == new.session.creator else { throw BackupError.conflict }
      let takeIncoming = Self.newerState(
        new.session.membershipDate ?? new.session.createdAt, new.session.membershipID,
        than: old.session.membershipDate, old.session.membershipID)
      var winner = takeIncoming ? new : old
      let earlier = takeIncoming ? old : new
      winner.session.archived = old.session.archived
      winner.session.createdAt = min(winner.session.createdAt, earlier.session.createdAt)
      winner.session.updatedAt = max(winner.session.updatedAt, earlier.session.updatedAt)
      let selected = Set(winner.members.map(\.pubkey))
      winner.members += earlier.members.filter { !selected.contains($0.pubkey) }
      winner.snapshots.merge(earlier.snapshots, uniquingKeysWith: Snapshot.resolve)
      return winner
    }
    sessions = []
    members = []
    intervals = []
    for var membership in merged {
      if let latest = membership.snapshots.max(by: { $0.key < $1.key }) {
        membership.session.membershipDate = latest.key
        membership.session.membershipID = latest.value.eventID
        for index in membership.members.indices {
          membership.members[index].active = latest.value.members.contains(membership.members[index].pubkey)
          membership.members[index].updatedAt = latest.key
        }
      }
      try membership.appendHistory(to: &intervals)
      sessions.append(membership.session)
      members.append(contentsOf: membership.members)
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
