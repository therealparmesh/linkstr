import SwiftData
import XCTest

@testable import linkstr

@MainActor
final class PostSendConsistencyTests: AppSessionTestCase {
  func testPostCompletionPreservesAnExistingEchoOrItsDeletion() async throws {
    for deletePost in [false, true] {
      var release: CheckedContinuation<Void, Never>?
      var sent: LinkstrPayload?
      let push = expectation(description: "notify only for an available post")
      push.isInverted = deletePost
      let started = expectation(description: "post awaiting acceptance")
      let acceptedTransportID = String(repeating: "b", count: 64)
      let (session, container) = try makeSession(
        disableNostrStartup: false, hasConnectedRelays: { true },
        sendPayload: { payload, _ in
          sent = payload
          await withCheckedContinuation {
            release = $0; started.fulfill()
          }
          return SentPayloadReceipt(rumorEventID: "sent-post", publishedEventIDs: [acceptedTransportID])
        }, enqueuePushNotification: { _ in push.fulfill() }
      )
      try session.identityService.createNewIdentity()
      let owner = try XCTUnwrap(session.identityService.pubkeyHex)
      let peer = try TestKeyMaterialFactory.makePubkeyHex()
      let target = try insertSessionFixture(
        in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner, peer]
      )
      let publication = Task {
        await session.createSessionPostAwaitingRelay(
          url: "https://example.com", note: "original", session: target, reviewedPeerPubkeys: [peer])
      }
      await fulfillment(of: [started], timeout: asyncExpectationTimeoutSeconds)
      try persistEcho(session, owner: owner, payload: XCTUnwrap(sent), deletePost: deletePost)
      release?.resume()
      let didSend = await publication.value
      await fulfillment(of: [push], timeout: deletePost ? 0.1 : asyncExpectationTimeoutSeconds)

      XCTAssertEqual(didSend, !deletePost)
      let posts = try fetchMessages(in: container.mainContext)
      XCTAssertEqual(posts.count, deletePost ? 0 : 1)
      if !deletePost {
        let post = try XCTUnwrap(posts.first)
        XCTAssertEqual(post.note, "edited on another device")
        XCTAssertEqual(post.noteEditEventID, "note-edit")
        XCTAssertEqual(post.metadataTitle, "loaded preview")
        XCTAssertTrue(post.isArchived)
        XCTAssertEqual(Set(post.publishedTransportEventIDs), [String(repeating: "a", count: 64), acceptedTransportID])
      }
    }
  }

  private func persistEcho(
    _ session: AppSession, owner: String, payload: LinkstrPayload, deletePost: Bool
  ) throws {
    let timestamp = Date(timeIntervalSince1970: TimeInterval(payload.timestamp))
    let post = try SessionMessageEntity(
      eventID: "sent-post", ownerPubkey: owner, conversationID: payload.conversationID,
      rootID: "sent-post", kind: .root, senderPubkey: owner, url: payload.url, note: payload.note,
      timestamp: timestamp, isArchived: true, readAt: timestamp, linkType: .generic,
      metadataTitle: "loaded preview", publishedTransportEventIDs: [String(repeating: "a", count: 64)]
    )
    post.applyNoteRevision(
      ciphertext: try LocalDataCrypto.shared.encryptString("edited on another device", ownerPubkey: owner),
      editedAt: timestamp.addingTimeInterval(1), eventID: "note-edit"
    )
    try session.messageStore.insert(post)
    if deletePost {
      try session.messageStore.applyRootDeletion(
        ApplyRootDeletionParams(
          ownerPubkey: owner, sessionID: payload.conversationID, rootID: "sent-post", deletedByPubkey: owner,
          updatedAt: timestamp.addingTimeInterval(2), eventID: String(repeating: "c", count: 64)
        ))
    }
  }

  func testPostCannotReachAMemberAddedBeforeTheSendTaskStarts() async throws {
    let (session, container) = try makeSession(
      disableNostrStartup: false, hasConnectedRelays: { true },
      sendPayload: { _, _ in
        XCTFail("a solo draft cannot be sent to a new member")
        throw CancellationError()
      })
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let target = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner])
    let send = Task {
      await session.createSessionPostAwaitingRelay(
        url: "https://example.com", note: nil, session: target, reviewedPeerPubkeys: [])
    }
    XCTAssertTrue(
      try session.applySessionSnapshotLocally(
        .init(
          ownerPubkey: owner, sessionID: target.sessionID, createdByPubkey: target.createdByPubkey, sessionName: nil,
          memberPubkeys: [owner, TestKeyMaterialFactory.makePubkeyHex()], updatedAt: .now, eventID: "new-member")))
    let sent = await send.value

    XCTAssertFalse(sent)
    XCTAssertTrue(try XCTUnwrap(session.takeComposeError()).contains("review the recipients"))
    XCTAssertTrue(try fetchMessages(in: container.mainContext).isEmpty)
  }

  func testPostRequiresReviewForNewRecipientsButExcludesRemovedMembersOnReconnect() async throws {
    let formerMember = try TestKeyMaterialFactory.makePubkeyHex()
    let newMember = try TestKeyMaterialFactory.makePubkeyHex()
    try await checkRecipients(formerMember: formerMember, peers: [formerMember], senderRemoved: true)
    try await checkRecipients(formerMember: formerMember, peers: [])
    try await checkRecipients(formerMember: formerMember, peers: [newMember])
    try await checkRecipients(formerMember: formerMember, peers: [formerMember, newMember])
  }

  private func checkRecipients(formerMember: String, peers: [String], senderRemoved: Bool = false) async throws {
    let relay = ReconnectingRelay()
    var recipients: [String] = []
    var sentSessionID: String?
    let (session, container) = try makeSession(
      disableNostrStartup: false,
      hasConnectedRelays: relay.isConnected,
      sendPayload: { payload, targets in
        sentSessionID = payload.conversationID
        recipients = targets
        return SentPayloadReceipt(rumorEventID: "sent-post", publishedEventIDs: [])
      }
    )
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let target = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: senderRemoved ? formerMember : owner,
      memberPubkeys: [owner, formerMember]
    )
    container.mainContext.insert(RelayEntity(url: "wss://relay.example.com"))
    try container.mainContext.save()
    let publication = Task {
      await session.createSessionPostAwaitingRelay(
        url: "https://example.com", note: nil, session: target, reviewedPeerPubkeys: [formerMember])
    }
    await fulfillment(of: [relay.waiting], timeout: asyncExpectationTimeoutSeconds)
    _ = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner,
      memberPubkeys: [owner], sessionID: "newer-destination"
    )
    let members = senderRemoved ? peers : [owner] + peers
    XCTAssertTrue(
      try session.applySessionSnapshotLocally(
        .init(
          ownerPubkey: owner, sessionID: target.sessionID, createdByPubkey: target.createdByPubkey, sessionName: nil,
          memberPubkeys: members, updatedAt: .now, eventID: "change")))
    relay.connected = true
    let didSend = await publication.value

    XCTAssertEqual(didSend, members == [owner])
    XCTAssertEqual(sentSessionID, didSend ? target.sessionID : nil)
    XCTAssertEqual(recipients, didSend ? [owner] : [])
    XCTAssertEqual(try fetchMessages(in: container.mainContext).count, didSend ? 1 : 0)
    if peers.contains(where: { $0 != formerMember }) {
      XCTAssertNotNil(session.takeComposeError())
      let retried = await session.createSessionPostAwaitingRelay(
        url: "https://example.com", note: nil, session: target, reviewedPeerPubkeys: Set(peers))
      XCTAssertTrue(retried)
      XCTAssertEqual(Set(recipients), Set(members))
    }
  }

  func testPostCompletionPreservesItsTimestampAndDoesNotRecreateADeletedSession() async throws {
    for deleteSession in [false, true] {
      var release: CheckedContinuation<Void, Never>?
      var sent: LinkstrPayload?
      let push = expectation(description: "notify only for an available post")
      push.isInverted = deleteSession
      let started = expectation(description: "post publication started")
      let (session, container) = try makeSession(
        disableNostrStartup: false, hasConnectedRelays: { true },
        sendPayload: { payload, _ in
          sent = payload
          await withCheckedContinuation {
            release = $0
            started.fulfill()
          }
          return SentPayloadReceipt(rumorEventID: "sent-post", publishedEventIDs: [])
        }, enqueuePushNotification: { _ in push.fulfill() }
      )
      try session.identityService.createNewIdentity()
      let owner = try XCTUnwrap(session.identityService.pubkeyHex)
      let peer = try TestKeyMaterialFactory.makePubkeyHex()
      let target = try insertSessionFixture(
        in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner, peer]
      )
      let publication = Task {
        await session.createSessionPostAwaitingRelay(
          url: "https://example.com", note: nil, session: target, reviewedPeerPubkeys: [peer])
      }
      await fulfillment(of: [started], timeout: asyncExpectationTimeoutSeconds)
      if deleteSession {
        try session.messageStore.applySessionDeletion(
          ownerPubkey: owner, sessionID: target.sessionID, deletedByPubkey: owner,
          updatedAt: .now, eventID: "delete-session"
        )
      }
      release?.resume()
      let didSend = await publication.value
      await fulfillment(of: [push], timeout: deleteSession ? 0.1 : asyncExpectationTimeoutSeconds)

      XCTAssertEqual(didSend, !deleteSession)
      let posts = try fetchMessages(in: container.mainContext)
      XCTAssertEqual(posts.count, deleteSession ? 0 : 1)
      XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<SessionEntity>()), deleteSession ? 0 : 1)
      if !deleteSession {
        XCTAssertEqual(posts.first?.timestamp, Date(timeIntervalSince1970: TimeInterval(try XCTUnwrap(sent).timestamp)))
      }
    }
  }

  func testPostsInsertedAfterArchiveInheritSessionVisibility() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let peer = try TestKeyMaterialFactory.makePubkeyHex()
    let target = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner, peer])
    XCTAssertTrue(session.setSessionArchived(sessionID: target.sessionID, archived: true))
    let sent = await session.createSessionPostAwaitingRelay(
      url: "https://example.com", note: nil, session: target, reviewedPeerPubkeys: [peer])
    XCTAssertTrue(sent)
    let timestamp = Int64(Date.now.timeIntervalSince1970) + 2
    session.persistIncoming(
      ReceivedDirectMessage(
        eventID: "incoming", transportEventID: nil, senderPubkey: peer,
        payload: LinkstrPayload(
          conversationID: target.sessionID, rootID: "", kind: .root, url: "https://example.com/other", note: nil,
          timestamp: timestamp),
        createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)), source: .historical))
    let posts = try fetchMessages(in: container.mainContext)
    XCTAssertEqual(posts.count, 2)
    XCTAssertTrue(posts.allSatisfy(\.isArchived))
    XCTAssertTrue(session.setSessionArchived(sessionID: target.sessionID, archived: false))
    XCTAssertTrue(posts.allSatisfy { !$0.isArchived })
  }
}
