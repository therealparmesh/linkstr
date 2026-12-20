import NostrSDK
import SwiftData
import XCTest

@testable import linkstr

@MainActor
final class BackupTests: AppSessionTestCase {
  func testRestoreReopensCommittedDataAndFinishesInterruptedActivation() async throws {
    let schema = AppBootstrapState.schema
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = ModelConfiguration(
      schema: schema, url: directory.appendingPathComponent("backup.store"),
      cloudKitDatabase: .none)
    let backup = try populatedBackup(url: "https://t.me/public_feed/42")
    let worker = BackupWorker()
    do {
      let container = try ModelContainer(for: schema, configurations: [config])
      _ = try await worker.restore(backup, in: container)
      XCTAssertNil(try KeychainStore.shared.get("nostr_nsec"))
    }
    let reopened = try ModelContainer(for: schema, configurations: [config])
    let defaults = makeRelaySettingsUserDefaults()
    var overrides = AppSession.TestingOverrides()
    overrides.skipNostrNetworkStartup = true
    let session = AppSession(
      modelContext: reopened.mainContext, relaySettingsUserDefaults: defaults,
      testingOverrides: overrides)
    await session.boot()
    XCTAssertTrue(session.didRestoreBackup)
    XCTAssertEqual(try fetchMessages(in: reopened.mainContext).first?.linkType, .telegram)
    XCTAssertEqual(session.identityService.pubkeyHex, backup.owner)
    XCTAssertEqual(try session.identityService.revealNsec(), backup.nsec)
    XCTAssertFalse(try session.relayStore.backupSettings().loopLocalVideos)
    XCTAssertTrue(try session.relayStore.backupSettings().customRelays)
    XCTAssertTrue(try session.relayStore.backupSettings().relays.isEmpty)
    let activation = try await worker.pendingActivation(in: reopened)
    XCTAssertNil(activation)
    let state = try XCTUnwrap(fetchAccountStates(in: reopened.mainContext).first)
    XCTAssertTrue(state.hasRestoredBackup)
    let data = try await session.prepareBackup()
    let exported = try await worker.decode(data)
    XCTAssertEqual(exported.posts.map(\.id), ["post"])
    XCTAssertEqual(exported.posts.first?.note, "saved note")
    XCTAssertEqual(exported.posts.first?.readAt, Date(timeIntervalSince1970: 200))
    XCTAssertEqual(exported.posts.first?.transportIDs, ["wrap"])
    XCTAssertEqual(exported.sessions.first?.name, "friends")
    XCTAssertEqual(exported.members.count, 2)
    XCTAssertEqual(exported.intervals.count, 2)
    XCTAssertEqual(exported.reactions.first?.emoji, "🔥")
    XCTAssertEqual(exported.deletions.count, 2)
    XCTAssertEqual(exported.contacts.first?.alias, "friend")
    XCTAssertEqual(exported.follows.first?.eventID, "incoming-follow")
    XCTAssertEqual(exported.account?.followID, "follow")
    XCTAssertEqual(exported.preferences.count, 1)
    XCTAssertFalse(exported.preferences[0].pending)
  }

  func testOverlappingRestoreKeepsNewerClearsDeletionsMembershipAndReadState() async throws {
    let (_, container) = try makeSession()
    let worker = BackupWorker()
    let backup = try populatedBackup()
    let other = try populatedBackup()
    _ = try await worker.restore(other, in: container)
    _ = try await worker.restore(backup, in: container)
    var newer = backup
    newer.account?.followDate = Date(timeIntervalSince1970: 500)
    newer.account?.followID = "unfollow"
    newer.contacts = []
    newer.sessions[0].membershipDate = Date(timeIntervalSince1970: 500)
    newer.sessions[0].membershipID = "remove-member"
    newer.members[1].active = false
    newer.intervals[1].end = Date(timeIntervalSince1970: 500)
    newer.deletions.append(
      .init(
        sessionID: "session", postID: "post", pubkey: backup.posts[0].sender,
        updatedAt: Date(timeIntervalSince1970: 600), eventID: "delete-post"))
    let keypair = try XCTUnwrap(Keypair(nsec: backup.nsec))
    let clear = try PrivatePreferenceCodec().event(
      for: .archive(sessionID: "session", archived: false), keypair: keypair, createdAt: 600)
    newer.preferences = [.init(event: try JSONEncoder().encode(clear), pending: false)]
    newer.sessions[0].archived = false
    newer.posts = []
    newer.reactions = []
    _ = try await worker.restore(newer, in: container)
    for _ in 0..<2 { _ = try await worker.restore(backup, in: container) }
    let context = ModelContext(container)
    let restored = try BackupSnapshot(
      context: context, nsec: backup.nsec, owner: backup.owner,
      settings: backup.settings
    ).decrypted()
    XCTAssertTrue(restored.posts.isEmpty)
    XCTAssertTrue(restored.reactions.isEmpty)
    XCTAssertTrue(restored.contacts.isEmpty)
    XCTAssertFalse(try XCTUnwrap(restored.sessions.first).archived)
    XCTAssertEqual(restored.members.filter(\.active).map(\.pubkey), [backup.owner])
    XCTAssertEqual(restored.intervals.first { $0.pubkey != backup.owner }?.end, Date(timeIntervalSince1970: 500))
    let retained = try BackupSnapshot(
      context: context, nsec: other.nsec, owner: other.owner,
      settings: other.settings
    ).decrypted()
    XCTAssertEqual(retained.posts.map(\.id), ["post"])
    XCTAssertEqual(retained.posts.first?.readAt, Date(timeIntervalSince1970: 200))
  }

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
}

extension BackupTests {
  func testInvalidRestoreAndSignedInRestoreLeaveIdentityDataAndSettingsUntouched() async throws {
    let (session, container) = try makeSession()
    let backup = try populatedBackup()
    let settings = try session.relayStore.backupSettings()
    var invalid = backup
    invalid.nsec = "invalid"
    do {
      try await session.restoreBackup(invalid)
      XCTFail("invalid identity was restored")
    } catch IdentityError.invalidNsec {}
    invalid = backup
    invalid.posts.append(backup.posts[0])
    do {
      try await session.restoreBackup(invalid)
      XCTFail("duplicate data was restored")
    } catch BackupError.invalidFile {}
    XCTAssertNil(try KeychainStore.shared.get("nostr_nsec"))
    XCTAssertNil(session.identityService.keypair)
    XCTAssertTrue(try fetchMessages(in: container.mainContext).isEmpty)
    XCTAssertTrue(try fetchAccountStates(in: container.mainContext).isEmpty)
    let unchanged = try session.relayStore.backupSettings()
    XCTAssertEqual(unchanged.loopLocalVideos, settings.loopLocalVideos)
    XCTAssertEqual(unchanged.customRelays, settings.customRelays)
    XCTAssertEqual(unchanged.relays.map(\.url), settings.relays.map(\.url))
    XCTAssertEqual(unchanged.relays.map(\.enabled), settings.relays.map(\.enabled))
    try await session.restoreBackup(backup)
    XCTAssertEqual(session.identityService.pubkeyHex, backup.owner)
    do {
      try await session.restoreBackup(try populatedBackup())
      XCTFail("replaced a signed-in account")
    } catch BackupError.signedIn {}
    XCTAssertEqual(session.identityService.pubkeyHex, backup.owner)
  }

  func testConflictingPostFailsWithoutCommittingAndTransportOverlapPreservesReads() async throws {
    let (_, container) = try makeSession()
    let worker = BackupWorker()
    let backup = try populatedBackup()
    _ = try await worker.restore(backup, in: container)
    var incoming = backup
    incoming.posts[0].readAt = nil
    incoming.posts[0].transportIDs = ["other-wrap"]
    _ = try await worker.restore(incoming, in: container)
    incoming.posts[0].url = "https://example.com/changed"
    incoming.sessions[0].name = "must not commit"
    do {
      _ = try await worker.restore(incoming, in: container)
      XCTFail("conflicting post replaced saved content")
    } catch BackupError.conflict {}
    let context = ModelContext(container)
    let saved = try BackupSnapshot(
      context: context, nsec: backup.nsec, owner: backup.owner,
      settings: backup.settings
    ).decrypted()
    XCTAssertEqual(saved.sessions.first?.name, "friends")
    XCTAssertEqual(saved.posts.first?.url, "https://example.com/post")
    XCTAssertEqual(saved.posts.first?.readAt, Date(timeIntervalSince1970: 200))
    XCTAssertEqual(Set(saved.posts[0].transportIDs), ["wrap", "other-wrap"])
  }

  func testNoteRevisionSurvivesRestoreAndOlderBackup() async throws {
    let original = try populatedBackup()
    var edited = original
    edited.posts[0].note = nil
    edited.posts[0].noteEditedAt = Date(timeIntervalSince1970: 300)
    edited.posts[0].noteEditEventID = "latest-edit"

    let (_, container) = try makeSession()
    let worker = BackupWorker()
    _ = try await worker.restore(original, in: container)
    _ = try await worker.restore(edited, in: container)
    _ = try await worker.restore(original, in: container)
    let snapshot = try BackupSnapshot(
      context: ModelContext(container), nsec: edited.nsec, owner: edited.owner, settings: edited.settings
    ).decrypted()
    XCTAssertNil(snapshot.posts.first?.note)
    XCTAssertEqual(snapshot.posts.first?.noteEditEventID, "latest-edit")
    XCTAssertEqual(snapshot.posts.first?.readAt, original.posts.first?.readAt)
    XCTAssertEqual(snapshot.reactions.count, original.reactions.count)
  }

  func testFileImportValidatesFormatAndSizeBeforeRestore() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("backup.linkstrbackup")
    let worker = BackupWorker()
    let original = try populatedBackup()
    try JSONEncoder().encode(original).write(to: file)
    let imported = try await worker.read(file)
    XCTAssertEqual(imported.owner, original.owner)
    XCTAssertEqual(imported.posts.first?.note, original.posts.first?.note)

    var invalidDate = original
    invalidDate.sessions[0].createdAt = Date(timeIntervalSince1970: 1e20)
    for (contents, expected) in [
      (Data("{}".utf8), BackupError.invalidFile), (Data("{\"version\":2}".utf8), .newerVersion),
      (try JSONEncoder().encode(invalidDate), .invalidFile)
    ] {
      try contents.write(to: file)
      do {
        _ = try await worker.read(file)
        XCTFail("invalid backup was accepted")
      } catch { XCTAssertEqual(error as? BackupError, expected) }
    }
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: UInt64(LinkstrBackup.maximumFileBytes + 1))
    try handle.close()
    do {
      _ = try await worker.read(file)
      XCTFail("oversized backup was accepted")
    } catch { XCTAssertEqual(error as? BackupError, .tooLarge) }
    do {
      _ = try await worker.read(directory)
      XCTFail("directory was accepted as a backup")
    } catch { XCTAssertEqual(error as? BackupError, .invalidFile) }
  }
}

private extension BackupTests {
  func membershipBackup(_ seed: LinkstrBackup, _ updates: [(TimeInterval, Bool)]) throws -> LinkstrBackup {
    let owner = seed.owner
    let peer = seed.members[1].pubkey
    let (_, container) = try makeSession()
    let store = SessionMessageStore(modelContext: ModelContext(container))
    for (time, present) in updates {
      let snapshot = SessionSnapshotParams(
        ownerPubkey: owner, sessionID: "session", createdByPubkey: owner, sessionName: "friends",
        memberPubkeys: present ? [owner, peer] : [owner], updatedAt: Date(timeIntervalSince1970: time),
        eventID: String(time))
      XCTAssertTrue(try store.applySessionSnapshot(snapshot))
    }
    return try BackupSnapshot(context: store.modelContext, nsec: seed.nsec, owner: owner, settings: seed.settings)
      .decrypted()
  }

  func populatedBackup(url: String = "https://example.com/post") throws -> LinkstrBackup {
    let keypair = try XCTUnwrap(Keypair())
    let owner = keypair.publicKey.hex
    let peer = try TestKeyMaterialFactory.makePubkeyHex()
    let date = Date(timeIntervalSince1970: 100)
    var backup = LinkstrBackup(
      nsec: keypair.privateKey.nsec, owner: owner,
      settings: .init(loopLocalVideos: false, customRelays: true, relays: []))
    backup.account = .init(
      followDate: date, followID: "follow", profileName: "name",
      createdAt: date, updatedAt: date)
    backup.sessions = [
      .init(
        id: "session", name: "friends", creator: owner, createdAt: date,
        updatedAt: date, archived: true, membershipDate: date, membershipID: "members")
    ]
    backup.posts = [
      .init(
        id: "post", sessionID: "session", sender: peer, receiver: owner,
        url: url, note: "saved note", timestamp: date,
        archived: true, readAt: Date(timeIntervalSince1970: 200), transportIDs: ["wrap"])
    ]
    backup.members = [owner, peer].map {
      .init(sessionID: "session", pubkey: $0, active: true, createdAt: date, updatedAt: date)
    }
    backup.intervals = [owner, peer].map { .init(sessionID: "session", pubkey: $0, start: date) }
    backup.reactions = [
      .init(
        sessionID: "session", postID: "post", pubkey: owner,
        emoji: "🔥", active: true, updatedAt: date, eventID: "reaction")
    ]
    backup.deletions = [
      .init(sessionID: "removed", pubkey: owner, updatedAt: date, eventID: "delete-session"),
      .init(sessionID: "session", postID: "removed", pubkey: peer, updatedAt: date, eventID: "delete-root")
    ]
    backup.contacts = [
      .init(
        pubkey: peer, alias: "friend", createdAt: date, profileName: "peer",
        profileDate: date, profileID: "profile")
    ]
    backup.follows = [.init(pubkey: peer, follows: true, updatedAt: date, eventID: "incoming-follow")]
    let event = try PrivatePreferenceCodec().event(
      for: .archive(sessionID: "session", archived: true), keypair: keypair, createdAt: 100)
    backup.preferences = [.init(event: try JSONEncoder().encode(event), pending: false)]
    return backup
  }
}
