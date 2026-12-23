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
    XCTAssertEqual(
      BackupError.tooLarge.message(isExport: false),
      "this backup exceeds linkstr’s size limits."
    )
    XCTAssertEqual(
      BackupError.tooLarge.message(isExport: true),
      "this account exceeds linkstr’s backup size limits. you can still copy your secret key in identity below."
    )
    do {
      _ = try await worker.read(directory)
      XCTFail("directory was accepted as a backup")
    } catch { XCTAssertEqual(error as? BackupError, .invalidFile) }
  }

  func testBackupExportAndRestoreIgnoreLegacyNonRootMessages() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    _ = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner,
      memberPubkeys: [owner], sessionID: "session"
    )
    let root = try makeMessage(
      eventID: "root-post", conversationID: "session", senderPubkey: owner, ownerPubkey: owner
    )
    let legacyReply = try SessionMessageEntity(
      eventID: "legacy-reply", ownerPubkey: owner, conversationID: "session", rootID: "root-post",
      kind: .root, senderPubkey: owner, url: nil, note: "old reply", timestamp: .now, linkType: .generic
    )
    legacyReply.kindRaw = "reply"
    container.mainContext.insert(root)
    container.mainContext.insert(legacyReply)
    try container.mainContext.save()

    let data = try await session.prepareBackup()
    let worker = BackupWorker()
    let exported = try await worker.decode(data)
    XCTAssertEqual(exported.posts.map(\.id), ["root-post"])

    _ = try await worker.restore(exported, in: container)
    XCTAssertEqual(try fetchMessages(in: container.mainContext).map(\.eventID), ["root-post"])
  }

  func testRestoreReplacesUnreadableLocalDataWhenEncryptionKeyIsMissing() async throws {
    let (session, container) = try makeSession()
    let backup = try populatedBackup()
    let other = try populatedBackup()
    let worker = BackupWorker()
    defer {
      try? LocalDataCrypto.shared.clearKey(ownerPubkey: backup.owner)
      try? LocalDataCrypto.shared.clearKey(ownerPubkey: other.owner)
    }

    _ = try await worker.restore(other, in: container)
    try await worker.finishActivation(owner: other.owner, in: container)
    _ = try await worker.restore(backup, in: container)
    try await worker.finishActivation(owner: backup.owner, in: container)
    let existingPost = try XCTUnwrap(
      fetchMessages(in: container.mainContext).first { $0.ownerPubkey == backup.owner }
    )
    try existingPost.setMetadata(
      title: "stale title",
      thumbnailURL: "https://example.com/stale.jpg",
      previewVersion: 2
    )
    try container.mainContext.save()

    // Simulate an unencrypted device backup restore: local encrypted rows exist without their key.
    try LocalDataCrypto.shared.clearKey(ownerPubkey: backup.owner)
    XCTAssertNil(existingPost.url)

    // Verify merge normalization (e.g. synthesizing intervals for legacy pre-interval backups) still runs.
    var legacyBackup = backup
    legacyBackup.intervals = []
    try await session.restoreBackup(legacyBackup)
    XCTAssertEqual(session.identityService.pubkeyHex, backup.owner)

    let restored = try XCTUnwrap(
      fetchMessages(in: container.mainContext).first { $0.ownerPubkey == backup.owner }
    )
    XCTAssertEqual(restored.url, "https://example.com/post")
    XCTAssertEqual(restored.note, "saved note")
    XCTAssertNil(restored.metadataTitle)
    XCTAssertNil(restored.thumbnailURL)
    let restoredIntervals = try container.mainContext.fetch(
      FetchDescriptor<SessionMemberIntervalEntity>(
        predicate: #Predicate { $0.ownerPubkey == backup.owner }
      ))
    XCTAssertEqual(restoredIntervals.count, 2)

    let retainedOther = try XCTUnwrap(
      fetchMessages(in: container.mainContext).first { $0.ownerPubkey == other.owner }
    )
    XCTAssertEqual(retainedOther.url, "https://example.com/post")
  }

  func testRestoreBackupRecoversLateArrivingKeychainIdentity() async throws {
    let existing = try TestKeyMaterialFactory.makeKeypair()
    let incoming = try populatedBackup()
    let (session, _) = try makeSession(
      loadIdentity: { identityService in
        try? identityService.importNsec(existing.privateKey.nsec)
        return .loaded
      },
      skipPersistedFollowListStateLoad: true
    )

    do {
      try await session.restoreBackup(incoming)
      XCTFail("expected restoreBackup to reject while stored identity exists")
    } catch BackupError.signedIn {}

    XCTAssertTrue(session.hasIdentity)
    XCTAssertEqual(session.identityService.pubkeyHex, existing.publicKey.hex)
  }
}

extension BackupTests {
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
