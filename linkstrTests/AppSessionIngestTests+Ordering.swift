import SwiftData
import XCTest

@testable import linkstr

// MARK: - Ordering, queuing, contacts, and dedup tests

extension AppSessionIngestTests {
  func testCreationConfirmationPreservesAnEarlierRenameOrDeletionFromAnotherDevice() async throws {
    for update in ["rename", "delete", "delete before echo"] {
      var beforeConfirmation: ((LinkstrPayload) -> Void)?
      let (session, container) = try makeSession(
        disableNostrStartup: false, hasConnectedRelays: { true },
        sendPayload: { payload, _ in
          beforeConfirmation?(payload)
          return SentPayloadReceipt(rumorEventID: "create", publishedEventIDs: [])
        })
      try session.identityService.createNewIdentity()
      let owner = try XCTUnwrap(session.identityService.pubkeyHex)
      beforeConfirmation = { [weak session] payload in
        guard let session else { return }
        let id = payload.conversationID
        let time = TimeInterval(payload.timestamp)
        if update != "delete before echo" {
          self.ingestSessionCreate(
            session, IngestOp(id: "create", sender: owner, time: time, sessionID: id),
            name: "Local", members: [owner])
        }
        let event = IngestOp(id: "remote", sender: owner, time: time + 1, sessionID: id)
        if update == "rename" {
          self.ingestSessionMembers(session, event, members: [owner], name: "Remote")
        } else {
          self.ingestSessionDelete(session, event)
        }
      }
      let saved = await session.createSessionAwaitingRelay(name: "Local", memberNPubs: [])
      let sessions = try container.mainContext.fetch(FetchDescriptor<SessionEntity>())
      XCTAssertEqual(sessions.map(\.name), update == "rename" ? ["Remote"] : [], update)
      XCTAssertEqual(saved, update == "rename", update)
      XCTAssertEqual(session.pendingSessionNavigationRequest?.sessionID, sessions.first?.sessionID, update)
    }
  }

  func testIngestQueuesRootUntilSessionCreateArrives() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let creatorPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let sessionID = "session-pending-root-create"

    ingestRoot(
      session,
      IngestOp(
        id: "root-before-session-create", sender: creatorPubkey, time: 905, sessionID: sessionID),
      url: "https://example.com/root-before-session-create",
      note: "arrived first")

    XCTAssertTrue(try fetchMessages(in: container.mainContext).isEmpty)
    XCTAssertTrue(
      try container.mainContext.fetch(FetchDescriptor<SessionEntity>()).isEmpty)

    ingestSessionCreate(
      session,
      IngestOp(
        id: "session-create-after-root-arrival", sender: creatorPubkey, time: 900,
        sessionID: sessionID),
      name: "Pending Root Session", members: [creatorPubkey, myPubkey])

    let sessions = try container.mainContext.fetch(
      FetchDescriptor<SessionEntity>())
    XCTAssertEqual(sessions.count, 1)
    XCTAssertEqual(sessions.first?.name, "Pending Root Session")
    XCTAssertEqual(
      try fetchMessages(in: container.mainContext).map(\.eventID),
      ["root-before-session-create"])
  }

  func testIngestSessionMembersBootstrapsMissingSessionAndReplaysPendingRoot() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let creatorPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let sessionID = "session-bootstrap-from-members"

    ingestRoot(
      session,
      IngestOp(
        id: "root-before-bootstrap-snapshot", sender: creatorPubkey, time: 1005, sessionID: sessionID),
      url: "https://example.com/root-before-bootstrap",
      note: "late add root")

    XCTAssertTrue(try fetchMessages(in: container.mainContext).isEmpty)

    ingestSessionMembers(
      session,
      IngestOp(
        id: "session-members-bootstrap", sender: creatorPubkey, time: 1000, sessionID: sessionID),
      members: [creatorPubkey, myPubkey],
      name: "Late Add Session")

    let sessionEntity = try XCTUnwrap(
      container.mainContext.fetch(FetchDescriptor<SessionEntity>()).first)
    XCTAssertEqual(sessionEntity.name, "Late Add Session")
    XCTAssertEqual(sessionEntity.createdByPubkey, creatorPubkey)
    XCTAssertEqual(
      try fetchMessages(in: container.mainContext).map(\.eventID),
      ["root-before-bootstrap-snapshot"])
  }

  func testIngestQueuesReactionUntilRootArrives() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let creatorPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let peerPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let sessionID = "session-pending-reaction"
    let rootEventID = "root-arrives-after-reaction"

    ingestSessionCreate(
      session,
      IngestOp(
        id: "session-create-pending-reaction", sender: creatorPubkey, time: 800, sessionID: sessionID),
      name: "Orphan Reaction",
      members: [creatorPubkey, myPubkey, peerPubkey])
    ingestReaction(
      session,
      IngestOp(id: "reaction-before-root", sender: peerPubkey, time: 810, sessionID: sessionID),
      rootID: rootEventID)

    XCTAssertTrue(try fetchReactions(in: container.mainContext).isEmpty)

    ingestRoot(
      session, IngestOp(id: rootEventID, sender: creatorPubkey, time: 805, sessionID: sessionID),
      url: "https://example.com/root-arrives-after-reaction")

    let reactions = try fetchReactions(in: container.mainContext)
    XCTAssertEqual(reactions.count, 1)
    let reaction = try XCTUnwrap(reactions.first)
    XCTAssertEqual(reaction.postID, rootEventID)
    XCTAssertEqual(reaction.senderPubkey, peerPubkey)
    XCTAssertTrue(reaction.isActive)
  }

  func testLocalSendConfirmationResolvesEarlierReactionsAndDeletionsWithoutAnEcho() async throws {
    for deleted in [false, true] {
      let (session, container) = try makeSession(
        disableNostrStartup: false, hasConnectedRelays: { true },
        sendPayload: { _, _ in SentPayloadReceipt(rumorEventID: "post", publishedEventIDs: []) })
      try session.identityService.createNewIdentity()
      let owner = try XCTUnwrap(session.identityService.pubkeyHex)
      let peer = try TestKeyMaterialFactory.makePubkeyHex()
      let target = try insertSessionFixture(
        in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner, peer])
      let timestamp = Date.now.timeIntervalSince1970
      ingestReaction(
        session, IngestOp(id: "early", sender: peer, time: timestamp, sessionID: target.sessionID), rootID: "post")
      if deleted {
        ingestRootDelete(
          session, IngestOp(id: "delete", sender: owner, time: timestamp, sessionID: target.sessionID), rootID: "post")
      }
      XCTAssertEqual(session.pendingIncomingMessages.count, deleted ? 2 : 1)
      let sent = await session.createSessionPostAwaitingRelay(
        url: "https://example.com", note: nil, session: target, reviewedPeerPubkeys: [peer])
      XCTAssertEqual(sent, !deleted)
      XCTAssertTrue(session.pendingIncomingMessages.isEmpty)
      XCTAssertEqual(try fetchMessages(in: container.mainContext).count, deleted ? 0 : 1)
      XCTAssertEqual(try fetchReactions(in: container.mainContext).map(\.lastEventID), deleted ? [] : ["early"])
    }
  }

  func testSavingMembershipReplaysPostsWaitingForTheNewMember() async throws {
    let peer = try TestKeyMaterialFactory.makePubkeyHex()
    weak var sendingSession: AppSession?
    let (session, container) = try makeSession(
      disableNostrStartup: false, hasConnectedRelays: { true },
      sendPayload: { payload, _ in
        let current = try XCTUnwrap(sendingSession)
        let post = IngestOp(id: "post", sender: peer, time: TimeInterval(payload.timestamp), sessionID: "session")
        self.ingestRoot(current, post, url: "https://example.com")
        XCTAssertEqual(current.pendingIncomingMessages.map(\.eventID), ["post"])
        return SentPayloadReceipt(rumorEventID: "members", publishedEventIDs: [])
      })
    sendingSession = session
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    ingestSessionCreate(
      session, IngestOp(id: "create", sender: owner, time: 100, sessionID: "session"),
      name: "friends", members: [owner])
    let target = try XCTUnwrap(session.messageStore.session(sessionID: "session", ownerPubkey: owner))
    let saved = await session.updateSessionMembersAwaitingRelay(
      session: target, basedOn: SessionEditSnapshot(target, members: [owner]), memberNPubs: [peer])
    XCTAssertTrue(saved)
    XCTAssertTrue(session.pendingIncomingMessages.isEmpty)
    XCTAssertEqual(try fetchMessages(in: container.mainContext).map(\.eventID), ["post"])
  }

  func testIngestRootPostRejectsMismatchedPayloadRootID() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let creatorPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let peerPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let sessionID = "session-rootid-guard"

    ingestSessionCreate(
      session,
      IngestOp(
        id: "session-create-rootid-guard", sender: creatorPubkey, time: 900, sessionID: sessionID),
      name: "Root ID Guard",
      members: [creatorPubkey, myPubkey, peerPubkey])

    session.persistIncoming(
      makeIncomingMessage(
        eventID: "root-event-id",
        senderPubkey: peerPubkey,
        createdAt: Date(timeIntervalSince1970: 910),
        payload: LinkstrPayload(
          conversationID: sessionID,
          rootID: "payload-root-id",
          kind: .root,
          url: "https://example.com/root-mismatch",
          note: nil,
          timestamp: 910
        )))

    XCTAssertTrue(try fetchMessages(in: container.mainContext).isEmpty)
  }

  func testReactionStateUsesEventIDTiebreakForEqualTimestamp() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let creatorPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let peerPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let sessionID = "session-reaction-tiebreak"
    let rootEventID = "root-for-reaction-tiebreak"

    ingestSessionCreate(
      session,
      IngestOp(
        id: "session-create-reaction-tiebreak", sender: creatorPubkey, time: 1000,
        sessionID: sessionID),
      name: "Reaction Tiebreak",
      members: [creatorPubkey, myPubkey, peerPubkey])
    ingestRoot(
      session, IngestOp(id: rootEventID, sender: peerPubkey, time: 1005, sessionID: sessionID),
      url: "https://example.com/reaction-tiebreak")
    ingestReaction(
      session, IngestOp(id: "reaction-z", sender: peerPubkey, time: 1010, sessionID: sessionID),
      rootID: rootEventID,
      active: false)
    ingestReaction(
      session, IngestOp(id: "reaction-a", sender: peerPubkey, time: 1010, sessionID: sessionID),
      rootID: rootEventID,
      active: true)

    let reactions = try fetchReactions(in: container.mainContext)
    XCTAssertEqual(reactions.count, 1)
    XCTAssertFalse(try XCTUnwrap(reactions.first).isActive)
  }

  func testFollowListUsesEventIDTiebreakForEqualTimestamp() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let winnerPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let loserPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let tieDate = Date(timeIntervalSince1970: 1100)

    session.persistIncomingFollowList(
      ReceivedFollowList(
        eventID: "follow-a", authorPubkey: myPubkey,
        followedPubkeys: [winnerPubkey], createdAt: tieDate))
    session.persistIncomingFollowList(
      ReceivedFollowList(
        eventID: "follow-z", authorPubkey: myPubkey,
        followedPubkeys: [loserPubkey], createdAt: tieDate))

    let contacts = try fetchContacts(in: container.mainContext)
    XCTAssertEqual(contacts.count, 1)
    XCTAssertEqual(contacts.first?.targetPubkey, winnerPubkey)
  }

  func testFollowListRecencyPersistsAcrossAppRestart() throws {
    let relaySettingsUserDefaults = makeRelaySettingsUserDefaults()
    let (session, container) = try makeSession(
      relaySettingsUserDefaults: relaySettingsUserDefaults)
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let nsec = try session.identityService.revealNsec()
    let winnerPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let stalePubkey = try TestKeyMaterialFactory.makePubkeyHex()

    session.persistIncomingFollowList(
      ReceivedFollowList(
        eventID: "follow-restart-fresh", authorPubkey: myPubkey,
        followedPubkeys: [winnerPubkey],
        createdAt: Date(timeIntervalSince1970: 1200)))

    let restartedSession = AppSession(
      modelContext: container.mainContext,
      relaySettingsUserDefaults: relaySettingsUserDefaults,
      testingOverrides: {
        var overrides = AppSession.TestingOverrides()
        overrides.skipNostrNetworkStartup = true
        return overrides
      }())
    restartedSession.importNsec(nsec)

    restartedSession.persistIncomingFollowList(
      ReceivedFollowList(
        eventID: "follow-restart-stale", authorPubkey: myPubkey,
        followedPubkeys: [stalePubkey],
        createdAt: Date(timeIntervalSince1970: 1190)))

    let contacts = try fetchContacts(in: container.mainContext)
    XCTAssertEqual(contacts.count, 1)
    XCTAssertEqual(contacts.first?.targetPubkey, winnerPubkey)
  }

  func testIncomingDuplicateOutgoingRootMergesPublishedTransportEventIDs() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let peerPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let sessionID = "session-merge-root-wrappers"
    _ = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: myPubkey,
      createdByPubkey: myPubkey,
      memberPubkeys: [myPubkey, peerPubkey], sessionID: sessionID)

    let rootPost = try makeMessage(
      eventID: "root-merge-wrapper", conversationID: sessionID,
      senderPubkey: myPubkey,
      ownerPubkey: myPubkey,
      publishedTransportEventIDs: ["giftwrap-root-a"])
    container.mainContext.insert(rootPost)
    try container.mainContext.save()

    ingestRoot(
      session,
      IngestOp(
        id: "root-merge-wrapper", sender: myPubkey, time: Date.now.timeIntervalSince1970,
        sessionID: sessionID),
      url: "https://example.com/root-merge-wrapper",
      note: "hello", transportEventID: "giftwrap-root-b")

    let messages = try fetchMessages(in: container.mainContext)
    XCTAssertEqual(messages.count, 1)
    XCTAssertEqual(
      Set(try XCTUnwrap(messages.first).publishedTransportEventIDs),
      Set(["giftwrap-root-a", "giftwrap-root-b"]))
  }

  func testPendingRootMergesTransportEventIDsAcrossDuplicateWrappers() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let senderPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let sessionID = "session-pending-root-merge-wrappers"
    let rootEventID = "root-pending-merge-wrapper"

    ingestRoot(
      session, IngestOp(id: rootEventID, sender: senderPubkey, time: 2_200, sessionID: sessionID),
      url: "https://example.com/root-pending-merge-wrapper",
      transportEventID: "giftwrap-pending-root-a", source: .historical)
    ingestRoot(
      session, IngestOp(id: rootEventID, sender: senderPubkey, time: 2_200, sessionID: sessionID),
      url: "https://example.com/root-pending-merge-wrapper",
      transportEventID: "giftwrap-pending-root-b", source: .historical)

    XCTAssertTrue(try fetchMessages(in: container.mainContext).isEmpty)

    ingestSessionCreate(
      session,
      IngestOp(
        id: "session-create-after-pending-root-wrapper-merge", sender: senderPubkey, time: 2_190,
        sessionID: sessionID),
      name: "Pending Root Wrapper Merge",
      members: [senderPubkey, myPubkey], source: .historical)

    let messages = try fetchMessages(in: container.mainContext)
    XCTAssertEqual(messages.count, 1)
    XCTAssertEqual(
      Set(try XCTUnwrap(messages.first).publishedTransportEventIDs),
      Set(["giftwrap-pending-root-a", "giftwrap-pending-root-b"]))
  }
}
