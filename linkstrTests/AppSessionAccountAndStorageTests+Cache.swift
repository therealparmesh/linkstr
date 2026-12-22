import NostrSDK
import SwiftData
import XCTest

@testable import linkstr

extension AppSessionAccountAndStorageTests {
  func testClearingPreviewsRemovesThumbnailOnlyMetadataWithoutDeletingUnmanagedFiles() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let unmanaged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("outside managed storage".utf8).write(to: unmanaged)
    defer { try? FileManager.default.removeItem(at: unmanaged) }
    let beforePreviewBytes = await session.clearableStorageUsage()?.previewBytes
    for (index, thumbnail) in ["https://example.com/preview.jpg", unmanaged.path].enumerated() {
      let post = try makeMessage(
        eventID: "thumbnail-only-\(index)", conversationID: "session", senderPubkey: owner, ownerPubkey: owner)
      try post.setMetadata(title: nil, thumbnailURL: thumbnail, previewVersion: 2)
      container.mainContext.insert(post)
    }
    try container.mainContext.save()
    let usage = await session.clearableStorageUsage()
    XCTAssertEqual(usage?.previewBytes, beforePreviewBytes)
    XCTAssertEqual(usage?.hasPreviews, true)
    try session.messageStore.clearCachedMetadata()
    let cleared = await session.clearableStorageUsage()
    XCTAssertEqual(cleared?.hasPreviews, false)
    let posts = try fetchMessages(in: container.mainContext)
    XCTAssertEqual(posts.count, 2)
    XCTAssertTrue(
      posts.allSatisfy { $0.thumbnailURL == nil && $0.metadataTitle == nil && $0.metadataPreviewVersion == nil }
    )
    XCTAssertTrue(FileManager.default.fileExists(atPath: unmanaged.path))
  }

  func testClearingOnePostKeepsVideoUntilItsLastStoredReferenceIsRemoved() throws {
    for usesSystemLocation in [false, true] {
      try checkSharedMediaRemoval(usesSystemLocation: usesSystemLocation)
    }
  }

  private func checkSharedMediaRemoval(usesSystemLocation: Bool) throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let videoURL =
      usesSystemLocation
      ? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        .standardizedFileURL.resolvingSymlinksInPath()
      : makeManagedVideoURL()
    if usesSystemLocation {
      try FileManager.default.createDirectory(at: videoURL, withIntermediateDirectories: true)
      _ = try ManagedLocalFileScope.shared.hlsRegistry.register(
        videoURL, for: URL(string: "https://example.com/\(UUID().uuidString).m3u8")!
      )
    } else {
      try Data("shared video".utf8).write(to: videoURL, options: .atomic)
    }
    defer { try? FileManager.default.removeItem(at: videoURL) }
    let posts = try ["first", "second"].map { id in
      let post = try makeMessage(
        eventID: id, conversationID: "session-\(id)",
        senderPubkey: owner, ownerPubkey: owner
      )
      post.cachedMediaPath = videoURL.path
      post.cachedMediaSourceURL = "https://example.com/shared.mp4"
      container.mainContext.insert(post)
      return post
    }
    try container.mainContext.save()

    try session.messageStore.clearCachedMedia(messages: [posts[0]])

    XCTAssertNil(posts[0].cachedMediaPath)
    XCTAssertNil(posts[0].cachedMediaSourceURL)
    XCTAssertEqual(posts[1].cachedMediaPath, videoURL.path)
    XCTAssertEqual(posts[1].cachedMediaSourceURL, "https://example.com/shared.mp4")
    XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))

    try session.messageStore.clearCachedMedia(messages: [posts[1]])

    XCTAssertNil(posts[1].cachedMediaPath)
    XCTAssertNil(posts[1].cachedMediaSourceURL)
    XCTAssertFalse(FileManager.default.fileExists(atPath: videoURL.path))
  }

  func testBootStartsNostrWithoutWaitingForSecondForegroundEvent() async throws {
    var nostrStartCount = 0
    let (session, _) = try makeSession(
      skipPersistedFollowListStateLoad: true,
      onNostrStart: {
        nostrStartCount += 1
      }
    )
    try session.identityService.createNewIdentity()

    await session.boot()

    await session.nostrStartupTask?.value

    XCTAssertTrue(session.didFinishBoot)
    XCTAssertEqual(nostrStartCount, 1)
  }

  func testCreateAccountAfterBootStartsNostr() async throws {
    var nostrStartCount = 0
    let (session, _) = try makeSession(
      skipPersistedFollowListStateLoad: true,
      onNostrStart: {
        nostrStartCount += 1
      }
    )

    await session.boot()

    XCTAssertTrue(session.didFinishBoot)
    XCTAssertEqual(nostrStartCount, 0)

    session.createAccount()
    await session.nostrStartupTask?.value

    XCTAssertTrue(session.hasIdentity)
    XCTAssertEqual(nostrStartCount, 1)
  }

  func testRefreshPostMetadataUpdatesStoredMetadataWhenPreviewChanges() async throws {
    let refreshedThumbnailURL = makeManagedThumbnailURL()
    try Data("refreshed-thumbnail".utf8).write(to: refreshedThumbnailURL, options: .atomic)

    let (session, container) = try makeSession(
      fetchLinkPreview: { _ in
        LinkPreviewData(title: "Refreshed Title", thumbnailPath: refreshedThumbnailURL.path)
      }
    )
    try session.identityService.createNewIdentity()
    let ownerPubkey = try XCTUnwrap(session.identityService.pubkeyHex)

    let message = try makeMessage(
      eventID: "message-refresh-metadata",
      conversationID: "conversation-refresh-metadata",
      senderPubkey: "peer",
      ownerPubkey: ownerPubkey
    )
    try message.setMetadata(title: "Old Title", thumbnailURL: nil)
    container.mainContext.insert(message)
    try container.mainContext.save()

    let result = await session.refreshPostMetadata(message)

    let stored = try XCTUnwrap(try fetchMessages(in: container.mainContext).first)
    XCTAssertEqual(result, .updated)
    XCTAssertEqual(stored.metadataTitle, "Refreshed Title")
    XCTAssertEqual(stored.thumbnailURL, refreshedThumbnailURL.path)
  }

  func testRefreshPostMetadataReportsUnchangedWithoutNewTitleOrThumbnail() async throws {
    let thumbnailURL = makeManagedThumbnailURL()
    try Data("thumbnail".utf8).write(to: thumbnailURL, options: .atomic)

    let (session, container) = try makeSession(
      fetchLinkPreview: { _ in
        LinkPreviewData(title: "Same Title", thumbnailPath: nil)
      }
    )
    try session.identityService.createNewIdentity()
    let ownerPubkey = try XCTUnwrap(session.identityService.pubkeyHex)

    let message = try makeMessage(
      eventID: "message-refresh-noop",
      conversationID: "conversation-refresh-noop",
      senderPubkey: "peer",
      ownerPubkey: ownerPubkey
    )
    try message.setMetadata(title: "Same Title", thumbnailURL: thumbnailURL.path)
    container.mainContext.insert(message)
    try container.mainContext.save()

    let result = await session.refreshPostMetadata(message)

    let stored = try XCTUnwrap(try fetchMessages(in: container.mainContext).first)
    XCTAssertEqual(result, .unchanged)
    XCTAssertEqual(stored.metadataTitle, "Same Title")
    XCTAssertEqual(stored.thumbnailURL, thumbnailURL.path)
  }

  func testContactDuplicationIsScopedPerAccount() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let firstOwner = try XCTUnwrap(session.identityService.pubkeyHex)
    let sharedNPub = try TestKeyMaterialFactory.makeNPub()
    let didAddFirst = await session.addContact(npub: sharedNPub, alias: "Alice-A")
    XCTAssertTrue(didAddFirst)

    let secondKeypair = try TestKeyMaterialFactory.makeKeypair()
    session.logOut(clearLocalData: false)
    session.importNsec(secondKeypair.privateKey.nsec)
    let secondOwner = try XCTUnwrap(session.identityService.pubkeyHex)
    XCTAssertNotEqual(firstOwner, secondOwner)

    let didAddSecond = await session.addContact(npub: sharedNPub, alias: "Alice-B")
    XCTAssertTrue(didAddSecond)

    let contacts = try fetchContacts(in: container.mainContext)
    XCTAssertEqual(contacts.count, 2)
    XCTAssertEqual(Set(contacts.map(\.ownerPubkey)).count, 2)
  }

  func testSameEventIDCanBeStoredForDifferentAccounts() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let firstOwner = try XCTUnwrap(session.identityService.pubkeyHex)

    let firstMessage = try makeMessage(
      eventID: "shared-event-id",
      conversationID: "conversation-a",
      senderPubkey: "peer-a",
      ownerPubkey: firstOwner
    )
    container.mainContext.insert(firstMessage)
    try container.mainContext.save()

    let secondKeypair = try TestKeyMaterialFactory.makeKeypair()
    session.logOut(clearLocalData: false)
    session.importNsec(secondKeypair.privateKey.nsec)
    let secondOwner = try XCTUnwrap(session.identityService.pubkeyHex)
    XCTAssertNotEqual(firstOwner, secondOwner)

    let secondMessage = try makeMessage(
      eventID: "shared-event-id",
      conversationID: "conversation-b",
      senderPubkey: "peer-b",
      ownerPubkey: secondOwner
    )
    container.mainContext.insert(secondMessage)
    XCTAssertNoThrow(try container.mainContext.save())

    let messages = try fetchMessages(in: container.mainContext)
    XCTAssertEqual(messages.count, 2)
    XCTAssertEqual(Set(messages.map(\.ownerPubkey)).count, 2)
    XCTAssertEqual(Set(messages.map(\.storageID)).count, 2)
  }

  func insertRetainedAccountStorageFixture(
    in context: ModelContext,
    ownerPubkey: String,
    label: String,
    thumbnailURL: URL,
    cachedMediaURL: URL
  ) throws {
    let sessionEntity = try SessionEntity(
      ownerPubkey: ownerPubkey,
      sessionID: "session-\(label)",
      name: "Session \(label)",
      createdByPubkey: ownerPubkey,
      createdAt: .now,
      updatedAt: .now,
      isArchived: true
    )
    context.insert(sessionEntity)

    let contact = try ContactEntity(
      ownerPubkey: ownerPubkey,
      targetPubkey: String(repeating: label == "first" ? "a" : "b", count: 64),
      alias: "Alias \(label)"
    )
    context.insert(contact)

    let message = try makeMessage(
      eventID: "message-\(label)",
      conversationID: "session-\(label)",
      senderPubkey: "peer-\(label)",
      ownerPubkey: ownerPubkey
    )
    try message.setMetadata(title: "Title \(label)", thumbnailURL: thumbnailURL.path)
    message.cachedMediaPath = cachedMediaURL.path
    message.cachedMediaSourceURL = "https://example.com/\(label).mp4"
    context.insert(message)
    try context.save()
  }
}
