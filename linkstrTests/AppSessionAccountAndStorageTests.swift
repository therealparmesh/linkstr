import NostrSDK
import SwiftData
import XCTest

@testable import linkstr

@MainActor
final class AppSessionAccountAndStorageTests: AppSessionTestCase {
  private struct CleanupFailure: LocalizedError {
    var errorDescription: String? {
      "couldn't remove account keys from this device."
    }
  }

  func testLogOutClearLocalDataRemovesContactsAndMessages() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let npub = try TestKeyMaterialFactory.makeNPub()
    let didAdd = await session.addContact(npub: npub, alias: "Alice")
    XCTAssertTrue(didAdd)

    let message = try makeMessage(
      eventID: "message-1",
      conversationID: "conversation-1",
      senderPubkey: "peer",
      receiverPubkey: "me",
      ownerPubkey: try XCTUnwrap(session.identityService.pubkeyHex)
    )
    container.mainContext.insert(message)
    try container.mainContext.save()
    XCTAssertEqual(try fetchAccountStates(in: container.mainContext).count, 1)

    session.logOut(clearLocalData: true)

    XCTAssertNil(session.identityService.keypair)
    XCTAssertTrue(try fetchContacts(in: container.mainContext).isEmpty)
    XCTAssertTrue(try fetchMessages(in: container.mainContext).isEmpty)
    XCTAssertTrue(try fetchAccountStates(in: container.mainContext).isEmpty)
  }

  func testLogOutWithoutClearingLocalDataKeepsContactsAndMessages() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let npub = try TestKeyMaterialFactory.makeNPub()
    let didAdd = await session.addContact(npub: npub, alias: "Alice")
    XCTAssertTrue(didAdd)

    let message = try makeMessage(
      eventID: "message-2",
      conversationID: "conversation-2",
      senderPubkey: "peer",
      receiverPubkey: "me",
      ownerPubkey: try XCTUnwrap(session.identityService.pubkeyHex)
    )
    container.mainContext.insert(message)
    try container.mainContext.save()

    session.logOut(clearLocalData: false)

    XCTAssertNil(session.identityService.keypair)
    XCTAssertEqual(try fetchContacts(in: container.mainContext).count, 1)
    XCTAssertEqual(try fetchMessages(in: container.mainContext).count, 1)
  }

  func testCreateAccountRequiresBackupAcknowledgementBeforeLeavingOnboarding() throws {
    let (session, _) = try makeSession()

    session.createAccount()

    XCTAssertTrue(session.hasIdentity)
    XCTAssertTrue(session.shouldShowOnboarding)
    XCTAssertEqual(
      session.pendingCreatedAccountNsec,
      try session.identityService.revealNsec()
    )

    session.completePendingAccountCreation()

    XCTAssertFalse(session.shouldShowOnboarding)
    XCTAssertNil(session.pendingCreatedAccountNsec)
  }

  func testDeleteAccountClearsLocalDataAndIdentityWhenNostrNetworkIsDisabled() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let ownerPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let npub = try TestKeyMaterialFactory.makeNPub()

    let didAdd = await session.addContact(npub: npub, alias: "Alice")
    XCTAssertTrue(didAdd)

    let message = try makeMessage(
      eventID: "message-delete-account",
      conversationID: "conversation-delete-account",
      senderPubkey: "peer",
      ownerPubkey: ownerPubkey
    )
    container.mainContext.insert(message)

    let reaction = try SessionReactionEntity(
      ownerPubkey: ownerPubkey,
      sessionID: "conversation-delete-account",
      postID: "message-delete-account",
      emoji: "🔥",
      senderPubkey: "peer",
      isActive: true,
      eventID: "reaction-delete-account"
    )
    container.mainContext.insert(reaction)
    try container.mainContext.save()

    XCTAssertEqual(try fetchContacts(in: container.mainContext).count, 1)
    XCTAssertEqual(try fetchMessages(in: container.mainContext).count, 1)
    XCTAssertEqual(try fetchReactions(in: container.mainContext).count, 1)
    XCTAssertEqual(try fetchAccountStates(in: container.mainContext).count, 1)

    let didDelete = await session.deleteAccountAwaitingRelay()

    XCTAssertTrue(didDelete)
    XCTAssertNil(session.identityService.keypair)
    XCTAssertTrue(try fetchContacts(in: container.mainContext).isEmpty)
    XCTAssertTrue(try fetchMessages(in: container.mainContext).isEmpty)
    XCTAssertTrue(try fetchReactions(in: container.mainContext).isEmpty)
    XCTAssertTrue(try fetchAccountStates(in: container.mainContext).isEmpty)
  }

  func testDeleteAccountAwaitingRelayPublishesFollowListAndVanishBeforeLocalCleanup()
    async throws
  {
    var publishedFollowLists: [[String]] = []
    var publishedEventKinds: [Int] = []
    let (session, container) = try makeSession(
      disableNostrStartup: false,
      hasConnectedRelays: { true },
      publishFollowList: { followedPubkeys in
        publishedFollowLists.append(followedPubkeys)
        return "follow-list-delete-account"
      },
      publishRelayEvent: { event in
        publishedEventKinds.append(event.kind.rawValue)
        return "vanish-delete-account"
      }
    )
    try session.identityService.createNewIdentity()
    let ownerPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let npub = try TestKeyMaterialFactory.makeNPub()

    let didAdd = await session.addContact(npub: npub, alias: "Alice")
    XCTAssertTrue(didAdd)
    let message = try makeMessage(
      eventID: "message-delete-account-online",
      conversationID: "conversation-delete-account-online",
      senderPubkey: "peer",
      ownerPubkey: ownerPubkey
    )
    container.mainContext.insert(message)
    try container.mainContext.save()

    let didDelete = await session.deleteAccountAwaitingRelay(
      timeoutSeconds: shortRelayMutationTimeoutSeconds,
      pollIntervalSeconds: shortRelayMutationPollIntervalSeconds
    )

    XCTAssertTrue(didDelete)
    XCTAssertEqual(publishedFollowLists.last, [])
    XCTAssertEqual(publishedEventKinds, [62])
    XCTAssertNil(session.identityService.keypair)
    XCTAssertTrue(try fetchContacts(in: container.mainContext).isEmpty)
    XCTAssertTrue(try fetchMessages(in: container.mainContext).isEmpty)
  }

  func testDeleteAccountAwaitingRelayKeepsLocalDataWhenRelayPublishFails() async throws {
    let (session, container) = try makeSession(
      disableNostrStartup: false,
      hasConnectedRelays: { true },
      publishFollowList: { _ in "follow-list-delete-account" },
      publishRelayEvent: { _ in
        throw NostrServiceError.publishRejected("blocked: policy")
      }
    )
    try session.identityService.createNewIdentity()
    let ownerPubkey = try XCTUnwrap(session.identityService.pubkeyHex)
    let npub = try TestKeyMaterialFactory.makeNPub()

    let didAdd = await session.addContact(npub: npub, alias: "Alice")
    XCTAssertTrue(didAdd)
    let message = try makeMessage(
      eventID: "message-delete-account-failure",
      conversationID: "conversation-delete-account-failure",
      senderPubkey: "peer",
      ownerPubkey: ownerPubkey
    )
    container.mainContext.insert(message)
    try container.mainContext.save()

    let didDelete = await session.deleteAccountAwaitingRelay(
      timeoutSeconds: shortRelayMutationTimeoutSeconds,
      pollIntervalSeconds: shortRelayMutationPollIntervalSeconds
    )

    XCTAssertFalse(didDelete)
    let warning = try XCTUnwrap(session.takeComposeError())
    XCTAssertTrue(warning.contains("public follow list"))
    XCTAssertTrue(warning.contains("blocked: policy"))
    XCTAssertNotNil(session.identityService.keypair)
    XCTAssertEqual(try fetchContacts(in: container.mainContext).count, 1)
    XCTAssertEqual(try fetchMessages(in: container.mainContext).count, 1)
  }

  func testBootRetriesIdentityLoadBeforeShowingOnboarding() async throws {
    let keypair = try TestKeyMaterialFactory.makeKeypair()
    var loadAttempts = 0
    let (session, _) = try makeSession(
      loadIdentity: { identityService in
        loadAttempts += 1
        if loadAttempts == 1 {
          return .missing
        }
        try? identityService.importNsec(keypair.privateKey.nsec)
        return .loaded
      },
      identityRetryDelayNanoseconds: 0,
      skipPersistedFollowListStateLoad: true
    )

    await session.boot()

    XCTAssertTrue(session.didFinishBoot)
    XCTAssertTrue(session.hasIdentity)
    XCTAssertGreaterThanOrEqual(loadAttempts, 2)
  }

  func testLogOutClearLocalDataSurfacesCleanupFailure() throws {
    let (session, _) = try makeSession(
      clearLocalAccountData: { _ in
        throw CleanupFailure()
      }
    )
    try session.identityService.createNewIdentity()

    session.logOut(clearLocalData: true)

    XCTAssertNil(session.identityService.keypair)
    XCTAssertEqual(
      session.composeError,
      "signed out, but some local data could not be removed. couldn't remove account keys from this device."
    )
  }

  func testDeleteAccountAwaitingRelaySurfacesCleanupFailureAfterIdentityClears() async throws {
    let (session, _) = try makeSession(
      clearLocalAccountData: { _ in
        throw CleanupFailure()
      }
    )
    try session.identityService.createNewIdentity()

    let didDelete = await session.deleteAccountAwaitingRelay()

    XCTAssertFalse(didDelete)
    XCTAssertNil(session.identityService.keypair)
    XCTAssertEqual(
      session.composeError,
      "account deletion finished, but some local data could not be removed. "
        + "couldn't remove account keys from this device."
    )
  }

}

extension AppSessionAccountAndStorageTests {
  func testSessionDeletionPreservesCacheFilesReferencedByAnotherAccount() throws {
    let (session, container) = try makeSession()
    let firstOwner = try TestKeyMaterialFactory.makePubkeyHex()
    let secondOwner = try TestKeyMaterialFactory.makePubkeyHex()
    let thumbnailURL = makeManagedThumbnailURL()
    let videoURL = makeManagedVideoURL()
    defer {
      try? FileManager.default.removeItem(at: thumbnailURL)
      try? FileManager.default.removeItem(at: videoURL)
    }
    try Data("shared thumbnail".utf8).write(to: thumbnailURL)
    try Data("shared video".utf8).write(to: videoURL)
    for (owner, label) in [(firstOwner, "first"), (secondOwner, "second")] {
      try insertRetainedAccountStorageFixture(
        in: container.mainContext, ownerPubkey: owner, label: label,
        thumbnailURL: thumbnailURL, cachedMediaURL: videoURL)
    }

    try session.messageStore.applySessionDeletion(
      ownerPubkey: firstOwner, sessionID: "session-first", deletedByPubkey: firstOwner,
      updatedAt: .now, eventID: "delete-first")
    XCTAssertTrue(FileManager.default.fileExists(atPath: thumbnailURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))
    XCTAssertEqual(try fetchMessages(in: container.mainContext).map(\.ownerPubkey), [secondOwner])

    try session.messageStore.clearAllSessionData(ownerPubkey: secondOwner)
    XCTAssertFalse(FileManager.default.fileExists(atPath: thumbnailURL.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: videoURL.path))
  }

  func testTemporaryStorageBlocksCleanupBeforeSignOutOrPublication() async throws {
    let (session, _) = try makeSession(
      disableNostrStartup: false, hasConnectedRelays: { true },
      publishFollowList: { _ in
        XCTFail("unexpected follow list"); return "follows"
      },
      publishRelayEvent: { _ in
        XCTFail("unexpected deletion"); return "vanish"
      })
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    session.isUsingRecoveryStore = true
    session.logOut(clearLocalData: true)
    XCTAssertEqual(session.identityService.pubkeyHex, owner)
    XCTAssertNotNil(session.takeComposeError())
    let deleted = await session.deleteAccountAwaitingRelay()
    XCTAssertFalse(deleted)
    XCTAssertEqual(session.identityService.pubkeyHex, owner)
    XCTAssertNotNil(session.takeComposeError())
    session.logOut(clearLocalData: false)
    XCTAssertNil(session.identityService.pubkeyHex)
  }

  func testReplacingRelayServiceStopsPendingAccountDeletion() async throws {
    for waitingForVanish in [false, true] {
      var release: CheckedContinuation<Void, Never>?
      var vanishCount = 0
      let started = expectation(description: "account publication started")
      let pause = {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          release = continuation
          started.fulfill()
        }
      }
      let (session, _) = try makeSession(
        disableNostrStartup: false, hasConnectedRelays: { true },
        publishFollowList: { _ in
          if !waitingForVanish { await pause() }
          return "empty-list"
        },
        publishRelayEvent: { _ in
          vanishCount += 1
          if waitingForVanish { await pause() }
          return "vanish"
        },
        clearLocalAccountData: { _ in XCTFail("stale deletion cleared local data") }
      )
      try session.identityService.createNewIdentity()
      let owner = try XCTUnwrap(session.identityService.pubkeyHex)
      let deletion = Task { await session.deleteAccountAwaitingRelay() }
      await fulfillment(of: [started], timeout: asyncExpectationTimeoutSeconds)
      session.replaceNostrService()
      session.composeError = "current message"
      release?.resume()
      let didDelete = await deletion.value

      XCTAssertFalse(didDelete)
      XCTAssertEqual(vanishCount, waitingForVanish ? 1 : 0)
      XCTAssertEqual(session.identityService.pubkeyHex, owner)
      XCTAssertEqual(session.composeError, "current message")
    }
  }
}
