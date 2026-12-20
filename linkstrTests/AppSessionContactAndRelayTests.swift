import NostrSDK
import SwiftData
import XCTest

@testable import linkstr

@MainActor
final class AppSessionContactAndRelayTests: AppSessionTestCase {
  func testAddContactStoresTrimmedValues() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let npub = try TestKeyMaterialFactory.makeNPub()

    let didAdd = await session.addContact(npub: "  \(npub)  ", alias: "  Alice  ")
    XCTAssertTrue(didAdd)

    let contacts = try fetchContacts(in: container.mainContext)
    XCTAssertEqual(contacts.count, 1)
    XCTAssertEqual(contacts.first?.npub, npub)
    XCTAssertEqual(contacts.first?.localAlias, "Alice")
    XCTAssertNotEqual(contacts.first?.encryptedAlias, "Alice")
  }

  func testAddingOwnKeyCannotPublishOrCreateAContact() async throws {
    let (session, container) = try makeSession(
      publishFollowList: { _ in
        XCTFail("a self-follow must never be published")
        return "self"
      })
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.keypair?.publicKey)
    let added = await session.addContact(npub: owner.npub, alias: "myself")
    XCTAssertFalse(added)
    XCTAssertNotNil(session.takeComposeError())
    let ensured = await session.ensureContact(pubkey: owner.hex)
    XCTAssertFalse(ensured)
    XCTAssertTrue(try fetchContacts(in: container.mainContext).isEmpty)
  }

  func testContactAddedDuringReconnectKeepsSyncedAliasWithoutPublishingAgain() async throws {
    let relay = ReconnectingRelay()
    let (session, container) = try makeSession(
      disableNostrStartup: false,
      hasConnectedRelays: relay.isConnected,
      publishFollowList: { _ in
        XCTFail("the remote list already includes this contact")
        return "local"
      })
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let peer = try TestKeyMaterialFactory.makePubkeyHex()
    container.mainContext.insert(RelayEntity(url: "wss://relay.example.invalid"))
    try container.mainContext.save()
    let addition = Task { await session.addContact(npub: peer, alias: "", pollIntervalSeconds: 0.05) }
    await fulfillment(of: [relay.waiting], timeout: asyncExpectationTimeoutSeconds)
    try session.applyFollowListState(
      .init(eventID: "remote", authorPubkey: owner, followedPubkeys: [peer], createdAt: .now),
      aliasChange: .alias(pubkey: peer, name: "Rafa"))
    relay.connected = true
    let added = await addition.value
    XCTAssertTrue(added)
    let contact = try XCTUnwrap(fetchContacts(in: container.mainContext).first)
    XCTAssertEqual(contact.localAlias, "Rafa")
    let conflictingAdd = await session.addContact(npub: peer, alias: "Old draft")
    XCTAssertFalse(conflictingAdd)
    XCTAssertEqual(contact.localAlias, "Rafa")
    XCTAssertTrue(session.updateContactAlias(.init(contact), alias: "Confirmed"))
    XCTAssertEqual(contact.localAlias, "Confirmed")
    XCTAssertEqual(session.latestAppliedFollowListEventID, "remote")
  }

  func testUpdateContactAliasCanSetAndClearAlias() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let npub = try TestKeyMaterialFactory.makeNPub()

    let didAdd = await session.addContact(npub: npub, alias: "Alice")
    XCTAssertTrue(didAdd)

    let contacts = try fetchContacts(in: container.mainContext)
    let alice = try XCTUnwrap(contacts.first)

    let didUpdate = session.updateContactAlias(.init(alice), alias: "Alice Updated")
    XCTAssertTrue(didUpdate)
    XCTAssertEqual(session.resolvedIdentity(for: alice).displayName, "Alice Updated")

    let didClearAlias = session.updateContactAlias(.init(alice), alias: "   ")
    XCTAssertTrue(didClearAlias)
    XCTAssertNil(alice.localAlias)
    XCTAssertEqual(session.resolvedIdentity(for: alice).displayName, LinkstrResolvedIdentity.shortenedNPub(alice.npub))
  }

  func testIncomingProfileMetadataBecomesFallbackDisplayNameUntilAliased() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let npub = try TestKeyMaterialFactory.makeNPub()

    let didAdd = await session.addContact(npub: npub, alias: "")
    XCTAssertTrue(didAdd)

    let initialContact = try XCTUnwrap(fetchContacts(in: container.mainContext).first)
    session.persistIncomingProfileMetadata(
      try makeIncomingProfileMetadata(
        eventID: "profile-alice",
        authorPubkey: initialContact.targetPubkey,
        createdAt: Date(timeIntervalSince1970: 120),
        chosenName: "Alice From Nostr"
      )
    )

    let initialIdentity = session.resolvedIdentity(for: initialContact)
    XCTAssertEqual(initialIdentity.displayName, "Alice From Nostr")
    XCTAssertEqual(initialIdentity.chosenName, "Alice From Nostr")
    XCTAssertNil(initialIdentity.aliasedChosenName)

    let didUpdateAlias = session.updateContactAlias(.init(initialContact), alias: "Alice Local")
    XCTAssertTrue(didUpdateAlias)
    session.resetRemoteProfileStateInMemory()
    let resolvedIdentity = session.resolvedIdentity(for: initialContact)
    XCTAssertEqual(resolvedIdentity.displayName, "Alice Local")
    XCTAssertEqual(resolvedIdentity.aliasedChosenName, "Alice From Nostr")
    let rows = [
      ContactPresentation(pubkey: initialContact.targetPubkey, identity: resolvedIdentity, contact: initialContact)
    ]
    for query in ["  LOCAL  ", "from nostr", npub] {
      XCTAssertEqual(ContactPresentation.filtered(rows, query: query).map(\.id), [initialContact.targetPubkey])
    }
    XCTAssertTrue(ContactPresentation.filtered(rows, query: "bob smith").isEmpty)
  }

  func testIncomingProfileMetadataPreservesOrderingAndClearedNamesAcrossRestarts() async throws {
    let (session, container) = try makeSession(requestProfileMetadata: { _ in true })
    try session.identityService.createNewIdentity()
    let npub = try TestKeyMaterialFactory.makeNPub()

    let didAdd = await session.addContact(npub: npub, alias: "")
    XCTAssertTrue(didAdd)

    let contact = try XCTUnwrap(fetchContacts(in: container.mainContext).first)
    session.persistIncomingProfileMetadata(
      try makeIncomingProfileMetadata(
        eventID: "profile-new",
        authorPubkey: contact.targetPubkey,
        createdAt: Date(timeIntervalSince1970: 200),
        chosenName: "New Name"
      )
    )
    let cases: [(KnownProfileSnapshot, String?)] = [
      (.init(chosenName: "Old Name", updatedAt: Date(timeIntervalSince1970: 100), eventID: "profile-old"), "New Name"),
      (
        .init(chosenName: "Larger ID Tie", updatedAt: Date(timeIntervalSince1970: 200), eventID: "profile-z"),
        "New Name"
      ),
      (.init(chosenName: nil, updatedAt: Date(timeIntervalSince1970: 200), eventID: "profile-a"), nil),
      (.init(chosenName: "New Name", updatedAt: Date(timeIntervalSince1970: 200), eventID: "profile-new"), nil),
      (
        .init(chosenName: "Updated Name", updatedAt: Date(timeIntervalSince1970: 201), eventID: "profile-next"),
        "Updated Name"
      )
    ]
    for (profile, expectedName) in cases {
      session.resetRemoteProfileStateInMemory()
      session.requestRemoteProfilesIfNeeded(pubkeyHexes: [contact.targetPubkey])
      XCTAssertTrue(session.inFlightRemoteProfilePubkeys.contains(contact.targetPubkey))
      session.persistIncomingProfileMetadata(
        try makeIncomingProfileMetadata(
          eventID: try XCTUnwrap(profile.eventID),
          authorPubkey: contact.targetPubkey,
          createdAt: profile.updatedAt,
          chosenName: profile.chosenName
        )
      )

      XCTAssertEqual(session.resolvedIdentity(for: contact).chosenName, expectedName)
      XCTAssertEqual(contact.nostrProfileName, expectedName)
      XCTAssertEqual(session.remoteProfilesByPubkey[contact.targetPubkey], contact.profileSnapshot)
      XCTAssertFalse(session.inFlightRemoteProfilePubkeys.contains(contact.targetPubkey))
      XCTAssertFalse(session.pendingRemoteProfilePubkeys.contains(contact.targetPubkey))
    }
  }

  func testIncomingProfileMetadataCachesNamesForNonContacts() async throws {
    let (session, _) = try makeSession()
    try session.identityService.createNewIdentity()
    let participantPubkey = try TestKeyMaterialFactory.makePubkeyHex()

    session.persistIncomingProfileMetadata(
      try makeIncomingProfileMetadata(
        eventID: "profile-non-contact",
        authorPubkey: participantPubkey,
        createdAt: Date(timeIntervalSince1970: 220),
        chosenName: "Session Peer"
      )
    )

    XCTAssertEqual(session.remoteProfilesByPubkey.count, 1)
    XCTAssertEqual(session.remoteProfilesByPubkey[participantPubkey]?.chosenName, "Session Peer")
    XCTAssertEqual(session.resolvedIdentity(for: participantPubkey).displayName, "Session Peer")
  }

  func testAddContactAppliesCachedKnownProfileMetadataImmediately() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let keypair = try TestKeyMaterialFactory.makeKeypair()

    session.persistIncomingProfileMetadata(
      try makeIncomingProfileMetadata(
        eventID: "profile-before-follow",
        authorPubkey: keypair.publicKey.hex,
        createdAt: Date(timeIntervalSince1970: 240),
        chosenName: "Known Before Follow"
      )
    )

    let didAdd = await session.addContact(npub: keypair.publicKey.npub, alias: "")
    XCTAssertTrue(didAdd)

    session.resetRemoteProfileStateInMemory()
    let contact = try XCTUnwrap(fetchContacts(in: container.mainContext).first)
    let identity = session.resolvedIdentity(for: contact)
    XCTAssertEqual(identity.chosenName, "Known Before Follow")
    XCTAssertEqual(identity.displayName, "Known Before Follow")
  }

  func testRequestRemoteProfilesIfNeededCoalescesImmediateDuplicateRequests() async throws {
    var requestedPubkeyBatches: [[String]] = []
    let (session, _) = try makeSession(
      requestProfileMetadata: { requestedPubkeys in
        requestedPubkeyBatches.append(requestedPubkeys.sorted())
        return true
      }
    )
    try session.identityService.createNewIdentity()
    let firstPubkey = try TestKeyMaterialFactory.makePubkeyHex()
    let secondPubkey = try TestKeyMaterialFactory.makePubkeyHex()

    session.requestRemoteProfilesIfNeeded(pubkeyHexes: [firstPubkey, secondPubkey, firstPubkey])
    session.requestRemoteProfilesIfNeeded(pubkeyHexes: [firstPubkey, secondPubkey])

    XCTAssertEqual(requestedPubkeyBatches.count, 1)
    let requestedPubkeys = try XCTUnwrap(requestedPubkeyBatches.first)
    XCTAssertEqual(requestedPubkeys, [firstPubkey, secondPubkey].sorted())
  }

  func testRequestRemoteProfilesIfNeededDoesNotRetainSessionAcrossRetryDelay() async throws {
    weak var weakSession: AppSession?
    var requestedPubkeyBatches: [[String]] = []
    var sessionAndContainer: (AppSession, ModelContainer)? = try makeSession(
      requestProfileMetadata: { requestedPubkeys in
        requestedPubkeyBatches.append(requestedPubkeys.sorted())
        return true
      }
    )
    weakSession = sessionAndContainer?.0

    do {
      let session = try XCTUnwrap(sessionAndContainer?.0)
      try session.identityService.createNewIdentity()
      let pubkey = try TestKeyMaterialFactory.makePubkeyHex()

      session.requestRemoteProfilesIfNeeded(pubkeyHexes: [pubkey])
      XCTAssertEqual(requestedPubkeyBatches, [[pubkey]])
    }

    sessionAndContainer = nil
    for _ in 0..<5 {
      await Task.yield()
    }

    XCTAssertNil(weakSession)
  }

  func testRequestRemoteProfilesIfNeededRetriesWhenLookupPathBecomesAvailable() async throws {
    var allowRequests = false
    var requestedPubkeyBatches: [[String]] = []
    let (session, _) = try makeSession(
      requestProfileMetadata: { requestedPubkeys in
        guard allowRequests else { return false }
        requestedPubkeyBatches.append(requestedPubkeys.sorted())
        return true
      },
      remoteProfileLookupRetryNanoseconds: shortRemoteProfileLookupRetryNanoseconds
    )
    try session.identityService.createNewIdentity()
    let pubkey = try TestKeyMaterialFactory.makePubkeyHex()

    session.requestRemoteProfilesIfNeeded(pubkeyHexes: [pubkey])
    XCTAssertTrue(requestedPubkeyBatches.isEmpty)

    allowRequests = true
    session.simulateRuntimeRelayStatusForTesting(
      relayURL: "wss://relay.example", status: .connected)

    XCTAssertEqual(requestedPubkeyBatches, [[pubkey]])
  }
}

extension AppSessionContactAndRelayTests {
  func testDisconnectedRelayStatusIsAppliedImmediatelyAfterConnecting() throws {
    let (session, container) = try makeSession()
    let relay = RelayEntity(url: "wss://relay.example.com")
    container.mainContext.insert(relay)
    try container.mainContext.save()

    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .connected)
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .disconnected)

    XCTAssertEqual(session.relayStatus(for: relay), .disconnected)
  }

  func testStaleRelayCallbackDoesNotUpdateReplacementRuntime() async throws {
    let (session, container) = try makeSession()
    let relay = RelayEntity(url: "wss://relay.example.com")
    container.mainContext.insert(relay)
    try container.mainContext.save()
    session.beginForegroundCycle()
    let staleHandler = session.makeRelayStatusHandler()

    session.replaceNostrService()
    staleHandler(relay.url, .connected, nil)
    await Task.yield()

    XCTAssertEqual(session.relayStatus(for: relay), .disconnected)
  }

  func testRemoteProfileRetryStopsAfterProfileStateReset() async throws {
    var requestedPubkeyBatches: [[String]] = []
    let (session, _) = try makeSession(
      requestProfileMetadata: { requestedPubkeys in
        requestedPubkeyBatches.append(requestedPubkeys)
        return true
      },
      remoteProfileLookupRetryNanoseconds: shortRemoteProfileLookupRetryNanoseconds
    )
    let pubkey = try TestKeyMaterialFactory.makePubkeyHex()

    session.requestRemoteProfilesIfNeeded(pubkeyHexes: [pubkey])
    session.resetRemoteProfileStateInMemory()
    try await Task.sleep(nanoseconds: shortRemoteProfileLookupRetryNanoseconds * 2)

    XCTAssertEqual(requestedPubkeyBatches, [[pubkey]])
  }
}
