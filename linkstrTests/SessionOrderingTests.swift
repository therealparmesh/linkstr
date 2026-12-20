import SwiftData
import XCTest

@testable import linkstr

@MainActor
final class SessionOrderingTests: AppSessionTestCase {
  func testSessionCreationUsesThePublishedTimestampForMembership() async throws {
    var sent: LinkstrPayload?
    let (session, container) = try makeSession(
      disableNostrStartup: false, hasConnectedRelays: { true },
      sendPayload: { payload, _ in
        sent = payload
        return SentPayloadReceipt(rumorEventID: "creation", publishedEventIDs: [])
      }
    )
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let created = await session.createSessionAwaitingRelay(name: "Session", memberNPubs: [])
    let payload = try XCTUnwrap(sent)
    let target = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<SessionEntity>()).first)
    let timestamp = Date(timeIntervalSince1970: TimeInterval(payload.timestamp))

    XCTAssertTrue(created)
    XCTAssertEqual(target.membershipStateUpdatedAt, timestamp)
    XCTAssertTrue(
      try session.messageStore.isMemberActive(
        sessionID: target.sessionID, ownerPubkey: owner, memberPubkey: owner, at: timestamp
      ))
  }

  func testSequentialMembershipUpdatesKeepTheirOrderOnTheWire() async throws {
    var payloads: [LinkstrPayload] = []
    let (session, container) = try makeSession(
      disableNostrStartup: false, hasConnectedRelays: { true },
      sendPayload: { payload, _ in
        payloads.append(payload)
        return SentPayloadReceipt(rumorEventID: "update-\(payloads.count)", publishedEventIDs: [])
      }
    )
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let target = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner]
    )
    let first = await session.updateSessionMembersAwaitingRelay(
      session: target, basedOn: .init(target, members: [owner]), memberNPubs: [], sessionName: "First")
    let second = await session.updateSessionMembersAwaitingRelay(
      session: target, basedOn: .init(target, members: [owner]), memberNPubs: [], sessionName: "Second")
    let firstPayload = try XCTUnwrap(payloads.first)
    let secondPayload = try XCTUnwrap(payloads.last)

    XCTAssertTrue(first && second)
    XCTAssertEqual(payloads.count, 2)
    XCTAssertGreaterThan(secondPayload.timestamp, firstPayload.timestamp)
    XCTAssertEqual(target.membershipStateUpdatedAt, Date(timeIntervalSince1970: TimeInterval(secondPayload.timestamp)))
    XCTAssertEqual(target.name, "Second")
  }

  func testMembershipCompletionAcceptsItsOwnEchoButPreservesNewerSnapshots() async throws {
    for newerSnapshot in [false, true] {
      var sent: LinkstrPayload?
      var release: CheckedContinuation<Void, Never>?
      let started = expectation(description: "membership publication started")
      let (session, container) = try makeSession(
        disableNostrStartup: false, hasConnectedRelays: { true },
        sendPayload: { payload, _ in
          sent = payload
          await withCheckedContinuation {
            release = $0
            started.fulfill()
          }
          return SentPayloadReceipt(rumorEventID: "local-update", publishedEventIDs: [])
        }
      )
      try session.identityService.createNewIdentity()
      let owner = try XCTUnwrap(session.identityService.pubkeyHex)
      let target = try insertSessionFixture(
        in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner]
      )
      let publication = Task {
        await session.updateSessionMembersAwaitingRelay(
          session: target, basedOn: .init(target, members: [owner]), memberNPubs: [], sessionName: "Local")
      }
      await fulfillment(of: [started], timeout: asyncExpectationTimeoutSeconds)
      let payload = try XCTUnwrap(sent)
      let timestamp = payload.timestamp + (newerSnapshot ? 10 : 0)
      let outcome = session.persistIncomingSessionMembers(
        ReceivedDirectMessage(
          eventID: newerSnapshot ? "remote-update" : "local-update", transportEventID: nil, senderPubkey: owner,
          payload: LinkstrPayload(
            conversationID: target.sessionID, rootID: "update", kind: .sessionMembers,
            url: nil, note: nil, timestamp: timestamp, sessionName: newerSnapshot ? "Remote" : "Local",
            memberPubkeys: [owner]
          ), createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)), source: .historical
        ))
      release?.resume()
      let didUpdate = await publication.value

      XCTAssertEqual(outcome, .applied)
      XCTAssertEqual(didUpdate, !newerSnapshot)
      XCTAssertEqual(target.name, newerSnapshot ? "Remote" : "Local")
    }
  }

  func testStaleEditCannotRestoreRemovedMembersOrUndoRemoteChanges() async throws {
    for change in ["remove", "add", "rename", "revision"] {
      var published = false
      let (session, container) = try makeSession(
        disableNostrStartup: false, hasConnectedRelays: { true },
        sendPayload: { _, _ in
          published = true
          return SentPayloadReceipt(rumorEventID: "unexpected", publishedEventIDs: [])
        })
      try session.identityService.createNewIdentity()
      let owner = try XCTUnwrap(session.identityService.pubkeyHex)
      let peer = try TestKeyMaterialFactory.makePubkeyHex()
      let members: Set<String> = change == "add" ? [owner] : [owner, peer]
      let target = try insertSessionFixture(
        in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: Array(members))
      let original = SessionEditSnapshot(target, members: members)
      let updated = change == "remove" ? [owner] : [owner, peer]
      _ = try session.applySessionSnapshotLocally(
        .init(
          ownerPubkey: owner, sessionID: target.sessionID, createdByPubkey: owner,
          sessionName: change == "rename" ? "Remote" : target.name, memberPubkeys: updated,
          updatedAt: .now, eventID: "remote"))
      let saved = await session.updateSessionMembersAwaitingRelay(
        session: target, basedOn: original, memberNPubs: Array(members), sessionName: "Local")
      XCTAssertFalse(saved, change)
      XCTAssertFalse(published, change)
      XCTAssertEqual(
        Set(try session.activeMemberPubkeys(sessionID: target.sessionID, ownerPubkey: owner)), Set(updated))
      XCTAssertEqual(target.name, change == "rename" ? "Remote" : "Test Session")
    }
  }

  func testMemberChangeWhileWaitingForRelayCancelsPublication() async throws {
    let relay = ReconnectingRelay()
    let (session, container) = try makeSession(
      disableNostrStartup: false, hasConnectedRelays: relay.isConnected,
      sendPayload: { _, _ in
        XCTFail("a stale change must not reach a relay")
        throw CancellationError()
      })
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let peer = try TestKeyMaterialFactory.makePubkeyHex()
    let target = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner, peer])
    container.mainContext.insert(RelayEntity(url: "wss://relay.example.invalid"))
    try container.mainContext.save()
    let original = SessionEditSnapshot(target, members: [owner, peer])
    let task = Task {
      await session.updateSessionMembersAwaitingRelay(
        session: target, basedOn: original, memberNPubs: [peer], sessionName: "Local",
        timeoutSeconds: 1, pollIntervalSeconds: 0.05)
    }
    await fulfillment(of: [relay.waiting], timeout: asyncExpectationTimeoutSeconds)
    XCTAssertTrue(
      try session.applySessionSnapshotLocally(
        .init(
          ownerPubkey: owner, sessionID: target.sessionID, createdByPubkey: target.createdByPubkey, sessionName: nil,
          memberPubkeys: [owner], updatedAt: .now, eventID: "remote")))
    relay.connected = true
    let saved = await task.value
    XCTAssertFalse(saved)
    XCTAssertEqual(session.composeError, "this session changed on another device. review it and try again.")
  }

  func testEditorKeepsOnlyExplicitChangesAcrossSync() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let removed = try TestKeyMaterialFactory.makePubkeyHex()
    let added = try TestKeyMaterialFactory.makePubkeyHex()
    let target = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner, removed])
    var draft = SessionEditDraft()
    draft.sync(.init(target, members: [owner, removed]))
    try target.updateName("Remote", updatedAt: .now)
    draft.sync(.init(target, members: [owner, added]))
    XCTAssertEqual(draft.members, [owner, added])
    XCTAssertEqual(draft.name, "Remote")
    XCTAssertFalse(draft.hasChanges)
    XCTAssertFalse(draft.needsReview)

    draft.name = "Local"
    draft.sync(.init(target, members: [owner]))
    XCTAssertEqual(draft.members, [owner])
    XCTAssertEqual(draft.name, "Local")
    XCTAssertTrue(draft.needsReview)

    draft.name = "Remote"
    draft.members.insert(added)
    try target.updateName("New name", updatedAt: .now)
    draft.sync(.init(target, members: [owner, removed]))
    XCTAssertEqual(draft.name, "New name")
    XCTAssertEqual(draft.members, [owner, removed, added])
    XCTAssertTrue(draft.needsReview)
    draft.sync(.init(target, members: [owner, removed, added]))
    XCTAssertFalse(draft.hasChanges)
    XCTAssertFalse(draft.needsReview)
  }
}
