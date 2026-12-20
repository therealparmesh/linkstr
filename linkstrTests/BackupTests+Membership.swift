import SwiftData
import XCTest

@testable import linkstr

// MARK: - Membership history restore tests

extension BackupTests {
  func testPartialRestoresKeepObservedDeparturesAndRejoins() async throws {
    let seed = try populatedBackup()
    let owner = seed.owner
    let peer = seed.members[1].pubkey
    let joined = try membershipBackup(seed, [(100, true)])
    var legacy = joined
    legacy.intervals = []
    let removed = try membershipBackup(seed, [(200, false)])
    var legacyRemoval = try membershipBackup(seed, [(100, true), (200, false)])
    legacyRemoval.sessions[0].membershipDate = nil
    legacyRemoval.sessions[0].membershipID = nil
    let activeAgain = try membershipBackup(seed, [(100, true), (300, true)])
    // An older merge marked the peer inactive at 400 but kept the last positive observation at 300.
    var previous = seed
    previous.sessions[0].membershipDate = Date(timeIntervalSince1970: 400)
    previous.members[0].updatedAt = Date(timeIntervalSince1970: 400)
    previous.members[1].updatedAt = Date(timeIntervalSince1970: 300)
    previous.members[1].active = false
    for (imports, activeDates, changeDates) in [
      ([removed, legacy], [100.0], [200.0]),
      ([legacyRemoval, joined, activeAgain, joined], [100, 300, 400], [200, 300]),
      ([joined, legacyRemoval], [100], [200]),
      ([previous, removed], [100, 300], [200, 300, 400]),
      (
        [try membershipBackup(seed, [(100, true), (200, false), (400, false)]), activeAgain], [100, 300],
        [200, 300, 400]
      ),
      ([try membershipBackup(seed, [(200, false), (400, false)]), joined], [100], [200]),
      ([joined, try membershipBackup(seed, [(300, true), (400, false)]), removed], [100, 300], [200, 300, 400]),
      ([try membershipBackup(seed, [(100, true), (400, true)]), removed], [100, 400], [200, 400]),
      ([try membershipBackup(seed, [(300, true)]), joined], [100, 200, 300, 400], [])
    ] {
      let (_, container) = try makeSession()
      let worker = BackupWorker()
      for item in imports { _ = try await worker.restore(item, in: container) }
      let store = SessionMessageStore(modelContext: ModelContext(container))
      let membership = try store.membership(sessionID: "session", ownerPubkey: owner)
      let active = try [100.0, 200, 300, 400].filter {
        try membership.isActive(peer, at: Date(timeIntervalSince1970: $0))
      }
      XCTAssertEqual(active, activeDates)
      let history = membership.intervals.values.joined().map {
        SessionMembershipTimelineInterval(memberPubkey: $0.memberPubkey, startAt: $0.startAt, endAt: $0.endAt)
      }
      let changes = SessionMembershipTimelineBuilder.changes(from: history)
      XCTAssertFalse(changes.contains { $0.memberPubkey == owner })
      XCTAssertEqual(changes.map { $0.timestamp.timeIntervalSince1970 }, changeDates)
    }
  }

  func testOlderRestoreKeepsTheLastObservedMembershipAcrossLaterUpdates() async throws {
    let seed = try populatedBackup()
    let peer = seed.members[1].pubkey
    let last = Date(timeIntervalSince1970: 300)
    // Older restores could leave either an inactive member with an open interval
    // or a rejoined member with just the earlier, closed interval.
    for rejoined in [false, true] {
      var old = seed
      old.sessions[0].membershipDate = last
      old.members[0].updatedAt = last
      old.members[1].active = rejoined
      if rejoined {
        old.members[1].updatedAt = last
        old.intervals[1].end = Date(timeIntervalSince1970: 200)
      }
      for installed in [true, false] {
        let (_, container) = try makeSession()
        if installed {
          _ = try old.replaceAccount(in: container.mainContext)
          try container.mainContext.save()
        } else {
          _ = try await BackupWorker().restore(old, in: container)
        }
        let store = SessionMessageStore(modelContext: ModelContext(container))
        for time in [300.0, 400, 500] {
          let date = Date(timeIntervalSince1970: time)
          if date > last {
            let members = time == 500 ? [old.owner, peer] : [old.owner]
            let snapshot = SessionSnapshotParams(
              ownerPubkey: old.owner, sessionID: "session", createdByPubkey: old.owner, sessionName: nil,
              memberPubkeys: members, updatedAt: date, eventID: String(time))
            XCTAssertTrue(try store.applySessionSnapshot(snapshot))
          }
          let history = try store.membership(sessionID: "session", ownerPubkey: old.owner)
          XCTAssertTrue(try history.isActive(peer, at: old.posts[0].timestamp))
          XCTAssertEqual(try history.isActive(peer, at: last), rejoined)
          if date > last { XCTAssertEqual(try history.isActive(peer, at: date), time == 500) }
        }
      }
    }
  }

  func testRestoreOrderKeepsSameSecondUpdatesAndUnchangedSnapshots() async throws {
    let seed = try populatedBackup()
    let peer = seed.members[1].pubkey
    // Two devices saved different updates in the same second. The higher event ID wins.
    let tie = [
      try membershipBackup(seed, [(100, true), (200, true)], eventSuffix: "a"),
      try membershipBackup(seed, [(100, true), (200, false)], eventSuffix: "b"),
      try membershipBackup(seed, [(100, true), (300, true)], eventSuffix: "a")
    ]
    // The first device also saved an update at 200 that changed no members.
    let unchanged = [
      try membershipBackup(seed, [(100, true), (200, true), (300, true)]),
      try membershipBackup(seed, [(100, true), (150, false)])
    ]
    for (backups, activeDates) in [(tie, [100.0, 150, 300]), (unchanged, [100, 200, 300])] {
      let orders =
        backups.count == 2 ? [[0, 1], [1, 0]] : [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
      for order in orders {
        let (_, container) = try makeSession()
        let worker = BackupWorker()
        // Restoring the first file again must not change the result.
        for index in order + [order[0]] { _ = try await worker.restore(backups[index], in: container) }
        let store = SessionMessageStore(modelContext: ModelContext(container))
        let membership = try store.membership(sessionID: "session", ownerPubkey: seed.owner)
        let active = try [100.0, 150, 200, 300].filter {
          try membership.isActive(peer, at: Date(timeIntervalSince1970: $0))
        }
        XCTAssertEqual(active, activeDates, "order \(order)")
      }
    }
  }
}

private extension BackupTests {
  func membershipBackup(
    _ seed: LinkstrBackup, _ updates: [(TimeInterval, Bool)], eventSuffix: String = ""
  ) throws -> LinkstrBackup {
    let owner = seed.owner
    let peer = seed.members[1].pubkey
    let (_, container) = try makeSession()
    let store = SessionMessageStore(modelContext: ModelContext(container))
    for (time, present) in updates {
      let snapshot = SessionSnapshotParams(
        ownerPubkey: owner, sessionID: "session", createdByPubkey: owner, sessionName: "friends",
        memberPubkeys: present ? [owner, peer] : [owner], updatedAt: Date(timeIntervalSince1970: time),
        eventID: String(time) + eventSuffix)
      XCTAssertTrue(try store.applySessionSnapshot(snapshot))
    }
    return try BackupSnapshot(context: store.modelContext, nsec: seed.nsec, owner: owner, settings: seed.settings)
      .decrypted()
  }
}
