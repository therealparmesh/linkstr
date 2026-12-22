import NostrSDK
import SwiftData
import XCTest

@testable import linkstr

extension AppSessionContactAndRelayTests {
  func testCancelledRelayWaitStopsWithoutSettingAnOfflineError() async throws {
    let (session, _) = try makeSession(disableNostrStartup: false, hasConnectedRelays: { false })
    try session.identityService.createNewIdentity()
    let finished = expectation(description: "cancelled relay wait")
    let waiting = Task {
      do {
        try await session.prepareRelayMutationIfNeeded(timeoutSeconds: 2, pollIntervalSeconds: 0.05)
        XCTFail("cancelled relay wait must not succeed")
      } catch is CancellationError {
        XCTAssertNil(session.composeError)
      } catch {
        XCTFail("unexpected error: \(error)")
      }
      finished.fulfill()
    }
    await Task.yield()
    waiting.cancel()
    await fulfillment(of: [finished], timeout: 1)
  }

  func testUpdateOwnProfileNameRejectsOverlongNames() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let invalidName = String(repeating: "a", count: NostrProfileMetadata.maxChosenNameLength + 1)

    let result = await session.performFormMutation { await session.updateOwnProfileName(invalidName) }

    XCTAssertFalse(result.didSucceed)
    XCTAssertNil(session.composeError)
    XCTAssertEqual(
      result.errorMessage,
      "profile name must be \(NostrProfileMetadata.maxChosenNameLength) characters or fewer."
    )
    XCTAssertNil(session.currentProfileName)
    XCTAssertTrue(try fetchAccountStates(in: container.mainContext).isEmpty)
  }

  func testBootRestoresPersistedOwnProfileNameState() async throws {
    let relaySettingsUserDefaults = makeRelaySettingsUserDefaults()
    let (session, container) = try makeSession(
      disableNostrStartup: false,
      hasConnectedRelays: { true },
      publishRelayEvent: { event in event.id },
      relaySettingsUserDefaults: relaySettingsUserDefaults
    )
    try session.identityService.createNewIdentity()

    let didSave = await session.updateOwnProfileName(
      "Restored Name",
      timeoutSeconds: shortRelayMutationTimeoutSeconds,
      pollIntervalSeconds: shortRelayMutationPollIntervalSeconds
    )
    XCTAssertTrue(didSave)

    var restoredOverrides = AppSession.TestingOverrides()
    restoredOverrides.skipNostrNetworkStartup = true
    let restoredSession = AppSession(
      modelContext: container.mainContext,
      relaySettingsUserDefaults: relaySettingsUserDefaults,
      testingOverrides: restoredOverrides
    )

    await restoredSession.boot()

    XCTAssertEqual(restoredSession.currentProfileName, "Restored Name")
  }

  func testBootRestoresContactNamesWithoutSuppressingRefreshOrPersistingNonContacts() async throws {
    let relaySettingsUserDefaults = makeRelaySettingsUserDefaults()
    let (session, container) = try makeSession(
      relaySettingsUserDefaults: relaySettingsUserDefaults
    )
    try session.identityService.createNewIdentity()
    let participantPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let contactKeypair = try TestKeyMaterialFactory.makeKeypair()
    let didAdd = await session.addContact(npub: contactKeypair.publicKey.npub, alias: "")
    XCTAssertTrue(didAdd)
    session.persistIncomingProfileMetadata(
      try makeIncomingProfileMetadata(
        eventID: "profile-restored-contact",
        authorPubkey: contactKeypair.publicKey.hex,
        createdAt: Date(timeIntervalSince1970: 250),
        chosenName: "Saved Contact Name"
      )
    )

    session.persistIncomingProfileMetadata(
      try makeIncomingProfileMetadata(
        eventID: "profile-restored-non-contact",
        authorPubkey: participantPubkey,
        createdAt: Date(timeIntervalSince1970: 260),
        chosenName: "Restored Session Peer"
      )
    )

    var restoredOverrides = AppSession.TestingOverrides()
    restoredOverrides.skipNostrNetworkStartup = true
    var requests: [[String]] = []
    restoredOverrides.requestProfileMetadata = { pubkeys in
      requests.append(pubkeys)
      return true
    }
    let restoredSession = AppSession(
      modelContext: container.mainContext,
      relaySettingsUserDefaults: relaySettingsUserDefaults,
      testingOverrides: restoredOverrides
    )

    await restoredSession.boot()

    let restoredIdentity = restoredSession.resolvedIdentity(for: participantPubkey)
    XCTAssertEqual(restoredIdentity.displayName, LinkstrResolvedIdentity.shortenedNPub(restoredIdentity.npub))
    let contact = try XCTUnwrap(fetchContacts(in: container.mainContext).first)
    XCTAssertEqual(restoredSession.resolvedIdentity(for: contact).displayName, "Saved Contact Name")
    XCTAssertTrue(requests.isEmpty)
    restoredSession.requestRemoteProfilesIfNeeded(pubkeyHexes: [contact.targetPubkey])
    restoredSession.requestRemoteProfilesIfNeeded(pubkeyHexes: [contact.targetPubkey])
    XCTAssertEqual(requests, [[contact.targetPubkey]])
  }

  func testIdentityAvatarUsesAliasThenProfileNameWithoutTreatingKeyAsName() throws {
    struct IdentityCase {
      let alias: String?
      let profile: String?
      let expected: String?
    }
    let pubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let cases = [
      IdentityCase(alias: " My friend ", profile: "Alice", expected: "My friend"),
      IdentityCase(alias: "   ", profile: " Alice ", expected: "Alice"),
      IdentityCase(alias: "   ", profile: "   ", expected: nil),
      IdentityCase(alias: nil, profile: nil, expected: nil)
    ]
    for item in cases {
      let identity = LinkstrResolvedIdentity(
        localAlias: item.alias, chosenName: item.profile, pubkeyHex: pubkey
      )
      XCTAssertEqual(identity.avatarName, item.expected)
      XCTAssertEqual(identity.showsNPubLine, item.expected != nil)
      if item.expected == nil {
        XCTAssertEqual(identity.displayName, "\(identity.npub.prefix(12))…\(identity.npub.suffix(8))")
      }
    }
  }

  func testRemoveContactPublishesUpdatedFollowListBeforeLocalRemoval() async throws {
    var publishedFollowLists: [[String]] = []
    var removalPublication: CheckedContinuation<Void, Never>?
    let removalStarted = expectation(description: "contact removal publication")
    let (session, container) = try makeSession(
      disableNostrStartup: false,
      hasConnectedRelays: { true },
      publishFollowList: { followedPubkeys in
        publishedFollowLists.append(followedPubkeys)
        if publishedFollowLists.count == 3 {
          await withCheckedContinuation {
            removalPublication = $0
            removalStarted.fulfill()
          }
        }
        return "follow-list-remove-contact"
      }
    )
    try session.identityService.createNewIdentity()
    let firstNPub = try TestKeyMaterialFactory.makeNPub()
    let secondNPub = try TestKeyMaterialFactory.makeNPub()

    let didAddFirst = await session.addContact(npub: firstNPub, alias: "First")
    XCTAssertTrue(didAddFirst)
    let didAddSecond = await session.addContact(npub: secondNPub, alias: "Second")
    XCTAssertTrue(didAddSecond)

    let contactsBeforeDelete = try fetchContacts(in: container.mainContext)
    let firstContact = try XCTUnwrap(contactsBeforeDelete.first { $0.npub == firstNPub })
    let secondContact = try XCTUnwrap(contactsBeforeDelete.first { $0.npub == secondNPub })

    let removal = Task {
      await session.removeContact(
        firstContact,
        timeoutSeconds: shortRelayMutationTimeoutSeconds,
        pollIntervalSeconds: shortRelayMutationPollIntervalSeconds
      )
    }
    await fulfillment(of: [removalStarted], timeout: asyncExpectationTimeoutSeconds)
    XCTAssertEqual(
      Set(try fetchContacts(in: container.mainContext).map(\.npub)), Set([firstNPub, secondNPub]))
    removalPublication?.resume()
    let didRemove = await removal.value

    XCTAssertTrue(didRemove)
    XCTAssertEqual(publishedFollowLists.last, [secondContact.targetPubkey])

    let contactsAfterDelete = try fetchContacts(in: container.mainContext)
    XCTAssertEqual(contactsAfterDelete.map(\.targetPubkey), [secondContact.targetPubkey])
  }

  func testRemoveContactKeepsLocalDataWhenFollowListPublishFails() async throws {
    var publishCount = 0
    let (session, container) = try makeSession(
      disableNostrStartup: false,
      hasConnectedRelays: { true },
      publishFollowList: { _ in
        publishCount += 1
        if publishCount > 1 {
          throw NostrServiceError.publishRejected("blocked: policy")
        }
        return "follow-list-add-contact"
      }
    )
    try session.identityService.createNewIdentity()
    let npub = try TestKeyMaterialFactory.makeNPub()

    let didAdd = await session.addContact(npub: npub, alias: "Alice")
    XCTAssertTrue(didAdd)

    let contact = try XCTUnwrap(fetchContacts(in: container.mainContext).first)
    let didRemove = await session.removeContact(
      contact,
      timeoutSeconds: shortRelayMutationTimeoutSeconds,
      pollIntervalSeconds: shortRelayMutationPollIntervalSeconds
    )

    XCTAssertFalse(didRemove)
    XCTAssertEqual(session.composeError, "blocked: policy")
    XCTAssertEqual(try fetchContacts(in: container.mainContext).count, 1)
  }

  func testNonCreatorArchiveFailurePreservesVisibilityAndReportsError() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.keypair)
    let creator = try TestKeyMaterialFactory.makePubkeyHex()
    let target = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner.publicKey.hex, createdByPubkey: creator,
      memberPubkeys: [owner.publicKey.hex, creator])
    let preference = PrivatePreference.archive(sessionID: target.sessionID, archived: false)
    let store = session.privatePreferenceStore
    try store.save(preference, keypair: owner)
    let record = try XCTUnwrap(store.record(for: preference, keypair: owner))
    record.eventData = Data()
    try container.mainContext.save()

    XCTAssertFalse(session.canManageSession(for: target))
    XCTAssertFalse(session.setSessionArchived(sessionID: target.sessionID, archived: true))
    XCTAssertFalse(target.isArchived)
    XCTAssertEqual(session.takeComposeError(), "couldn’t read the saved archive setting for this session.")
  }

  func testSetSessionArchivedAffectsSessionMessages() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let ownerPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let conversationID = "session-archive"

    let rootInTargetSession = try makeMessage(
      eventID: "root-1",
      conversationID: conversationID,
      senderPubkey: "sender-a",
      receiverPubkey: "sender-b",
      ownerPubkey: ownerPubkey
    )
    let rootInDifferentSession = try makeMessage(
      eventID: "root-2",
      conversationID: "session-other",
      senderPubkey: "sender-b",
      receiverPubkey: "sender-a",
      ownerPubkey: ownerPubkey
    )

    container.mainContext.insert(rootInTargetSession)
    container.mainContext.insert(rootInDifferentSession)
    try container.mainContext.save()

    XCTAssertTrue(session.setSessionArchived(sessionID: conversationID, archived: true))
    XCTAssertTrue(rootInTargetSession.isArchived)
    XCTAssertFalse(rootInDifferentSession.isArchived)

    XCTAssertTrue(session.setSessionArchived(sessionID: conversationID, archived: false))
    XCTAssertFalse(rootInTargetSession.isArchived)
    XCTAssertFalse(rootInDifferentSession.isArchived)
  }

  func testMarkRootPostReadMarksOnlyInboundRootForThatPost() throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let myPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let peerPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let conversationID = "session-mark-root"

    let inbound = try makeMessage(
      eventID: "inbound", conversationID: conversationID, senderPubkey: peerPubkey, ownerPubkey: myPubkey)
    let outbound = try makeMessage(
      eventID: "outbound", conversationID: conversationID, senderPubkey: myPubkey, ownerPubkey: myPubkey)
    let other = try makeMessage(
      eventID: "other", conversationID: conversationID, senderPubkey: peerPubkey, ownerPubkey: myPubkey)
    let reply = try makeMessage(
      eventID: "old-reply", conversationID: conversationID, senderPubkey: peerPubkey, ownerPubkey: myPubkey)
    reply.kindRaw = "reply"
    reply.rootID = inbound.rootID
    [inbound, outbound, other, reply].forEach(container.mainContext.insert)
    try container.mainContext.save()

    session.markRootPostRead(postID: inbound.rootID)
    session.markRootPostRead(postID: outbound.rootID)

    XCTAssertNotNil(inbound.readAt)
    XCTAssertNil(outbound.readAt)
    XCTAssertNil(other.readAt)
    XCTAssertNil(reply.readAt)
  }
}
