import SwiftData
import XCTest

@testable import linkstr

// MARK: - Read state and reaction guard tests

extension AppSessionIngestTests {

  func testMarkSessionReadOnlyChangesCurrentIncomingPostsAndPreservesLateReplay() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let peer = try TestKeyMaterialFactory.makePubkeyHex()
    let other = try TestKeyMaterialFactory.makePubkeyHex()
    for sessionID in ["selected", "other"] {
      ingestSessionCreate(
        session,
        IngestOp(
          id: "create-\(sessionID)", sender: owner, time: 10,
          sessionID: sessionID), name: sessionID, members: [owner, peer])
      ingestRoot(
        session, IngestOp(id: "root-\(sessionID)", sender: peer, time: 20, sessionID: sessionID),
        url: "https://example.com/\(sessionID)")
    }
    ingestRoot(
      session, IngestOp(id: "outgoing", sender: owner, time: 20, sessionID: "selected"),
      url: "https://example.com/outgoing")
    let foreign = try SessionMessageEntity(
      eventID: "foreign", ownerPubkey: other, conversationID: "selected", rootID: "foreign", kind: .root,
      senderPubkey: peer, receiverPubkey: other, url: "https://example.com/foreign", note: nil, timestamp: .now,
      isArchived: false, linkType: .generic)
    container.mainContext.insert(foreign)
    try container.mainContext.save()
    let date = Date(timeIntervalSince1970: 100)
    XCTAssertEqual(
      try session.messageStore.markSessionRead(sessionID: "selected", ownerPubkey: owner, at: date),
      ["root-selected"])
    XCTAssertTrue(try session.messageStore.markSessionRead(sessionID: "selected", ownerPubkey: owner, at: .now).isEmpty)
    ingestRoot(
      session, IngestOp(id: "root-selected", sender: peer, time: 20, sessionID: "selected"),
      url: "https://example.com/selected")
    ingestRoot(
      session, IngestOp(id: "late", sender: peer, time: 20, sessionID: "selected"),
      url: "https://example.com/late", source: .historical)
    let posts = Dictionary(uniqueKeysWithValues: try fetchMessages(in: container.mainContext).map { ($0.eventID, $0) })
    XCTAssertEqual(posts["root-selected"]?.readAt, date)
    XCTAssertNil(posts["root-other"]?.readAt)
    XCTAssertNil(posts["foreign"]?.readAt)
    XCTAssertNil(posts["late"]?.readAt)
    XCTAssertEqual(posts["outgoing"]?.readAt, Date(timeIntervalSince1970: 20))
  }

  func testOnlyHistoricalPostsDuringTheInitialEmptyStoreRestoreStartRead() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let creator = try TestKeyMaterialFactory.makePubkeyHex()
    let peer = try TestKeyMaterialFactory.makePubkeyHex()
    ingestSessionCreate(
      session, IngestOp(id: "create", sender: creator, time: 100, sessionID: "history"),
      name: "History", members: [creator, owner, peer], source: .historical)

    ingestRoot(
      session, IngestOp(id: "live", sender: peer, time: 400, sessionID: "history"),
      url: "https://example.com/live")
    ingestRoot(
      session, IngestOp(id: "initial", sender: peer, time: 200, sessionID: "history"),
      url: "https://example.com/initial", source: .historical)
    session.finishInitialHistoricalRestore()
    ingestRoot(
      session, IngestOp(id: "late", sender: peer, time: 300, sessionID: "history"),
      url: "https://example.com/late", source: .historical)

    let posts = try fetchMessages(in: container.mainContext)
    XCTAssertEqual(Set(posts.map(\.eventID)), ["initial", "live", "late"])
    XCTAssertEqual(posts.filter { $0.readAt != nil }.map(\.eventID), ["initial"])
  }

  func testIngestReactionDoesNotAffectRootReadState() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let creatorPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let peerPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let sessionID = "session-reaction-read-state"
    let rootID = "root-reaction-read-state"
    let expectedReadAt = Date(timeIntervalSince1970: 1930)

    ingestSessionCreate(
      session,
      IngestOp(
        id: "session-create-reaction-read-state", sender: creatorPubkey, time: 1928,
        sessionID: sessionID),
      name: "Reaction Read State",
      members: [creatorPubkey, myPubkey, peerPubkey])
    ingestRoot(
      session, IngestOp(id: rootID, sender: peerPubkey, time: 1929, sessionID: sessionID),
      url: "https://example.com/reaction-read-state")

    let root = try XCTUnwrap(
      fetchMessages(in: container.mainContext).first)
    root.readAt = expectedReadAt
    try container.mainContext.save()

    ingestReaction(
      session,
      IngestOp(id: "reaction-read-state", sender: creatorPubkey, time: 1931, sessionID: sessionID),
      rootID: rootID, emoji: "🔥")

    XCTAssertEqual(root.readAt, expectedReadAt)
  }

  func testIngestRejectsReactionsFromRemovedMembersIncludingBackdatedEvents() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let creatorPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let peerPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let sessionID = "session-reaction-backdated-inactive"
    let rootEventID = "root-backdated-reaction-target"

    ingestSessionCreate(
      session,
      IngestOp(
        id: "session-create-backdated-reaction-guard", sender: creatorPubkey, time: 1700,
        sessionID: sessionID),
      name: "Backdated Reaction Guard",
      members: [creatorPubkey, myPubkey, peerPubkey])
    ingestRoot(
      session, IngestOp(id: rootEventID, sender: creatorPubkey, time: 1704, sessionID: sessionID),
      url: "https://example.com/backdated-reaction-target")
    ingestSessionMembers(
      session,
      IngestOp(
        id: "session-members-remove-backdated-reaction-peer", sender: creatorPubkey, time: 1710,
        sessionID: sessionID),
      members: [creatorPubkey, myPubkey])
    for timestamp in [1705.0, 1715.0] {
      ingestReaction(
        session,
        IngestOp(
          id: "reaction-from-removed-peer-\(timestamp)", sender: peerPubkey, time: timestamp,
          sessionID: sessionID),
        rootID: rootEventID)

      XCTAssertTrue(try fetchReactions(in: container.mainContext).isEmpty, "timestamp: \(timestamp)")
    }
  }
}
