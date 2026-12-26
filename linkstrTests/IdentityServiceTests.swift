import XCTest

@testable import linkstr

@MainActor
final class IdentityServiceTests: AppSessionTestCase {
  func testCreateRevealAndClearIdentityRoundTrip() throws {
    let service = IdentityService()

    try service.createNewIdentity()
    let nsec = try service.revealNsec()

    XCTAssertNotNil(service.keypair)
    XCTAssertTrue(nsec.hasPrefix("nsec1"))
    XCTAssertNotNil(service.npub)
    XCTAssertNotNil(service.pubkeyHex)

    try service.clearIdentity()
    XCTAssertNil(service.keypair)
    XCTAssertThrowsError(try service.revealNsec()) { error in
      switch error {
      case IdentityError.identityMissing:
        break
      case KeychainStoreError.readFailed:
        // Simulator keychain can return entitlement errors after clear.
        break
      default:
        XCTFail("Expected identityMissing/readFailed, got \(error)")
      }
    }
  }

  func testImportNsecPersistsAndCanBeReloaded() throws {
    let source = try TestKeyMaterialFactory.makeKeypair()
    let originalNsec = source.privateKey.nsec

    let importing = IdentityService()
    try importing.importNsec(originalNsec)
    XCTAssertEqual(importing.keypair?.privateKey.nsec, originalNsec)

    let reloaded = IdentityService()
    reloaded.loadIdentity()
    XCTAssertEqual(reloaded.keypair?.privateKey.nsec, originalNsec)
  }

  func testImportInvalidNsecThrowsIdentityError() {
    let service = IdentityService()
    XCTAssertThrowsError(try service.importNsec("not-a-real-nsec")) { error in
      guard case IdentityError.invalidNsec = error else {
        return XCTFail("Expected invalidNsec, got \(error)")
      }
    }
  }

  func testBootIdentityFailureBlocksAccountOverwriteUntilRetryRecovers() async throws {
    let keypair = try TestKeyMaterialFactory.makeKeypair()
    var result: IdentityService.LoadResult = .failed
    let (session, _) = try makeSession(
      loadIdentity: { identityService in
        guard result == .loaded else { return result }
        try? identityService.importNsec(keypair.privateKey.nsec)
        return .loaded
      },
      identityRetryDelayNanoseconds: 0,
      skipPersistedFollowListStateLoad: true
    )

    await session.boot()
    await session.nostrStartupTask?.value
    XCTAssertFalse(session.hasIdentity)
    XCTAssertNotNil(session.identityLoadError)

    session.createAccount()
    XCTAssertNil(session.identityService.keypair)
    XCTAssertNil(session.pendingCreatedAccountNsec)

    result = .loaded
    session.retryIdentityRecovery()
    await session.nostrStartupTask?.value
    XCTAssertNil(session.identityLoadError)
    XCTAssertTrue(session.hasIdentity)
    XCTAssertEqual(session.identityService.pubkeyHex, keypair.publicKey.hex)
  }

  func testCreateAccountRecoversLateArrivingKeychainIdentityWithoutOverwriting() async throws {
    let keypair = try TestKeyMaterialFactory.makeKeypair()
    var syncedIdentityAvailable = false
    let (session, _) = try makeSession(
      loadIdentity: { identityService in
        guard syncedIdentityAvailable else { return .missing }
        try? identityService.importNsec(keypair.privateKey.nsec)
        return .loaded
      },
      identityRetryDelayNanoseconds: 0,
      skipPersistedFollowListStateLoad: true
    )

    await session.boot()
    await session.nostrStartupTask?.value
    XCTAssertFalse(session.hasIdentity)
    XCTAssertNil(session.identityLoadError)

    syncedIdentityAvailable = true
    session.createAccount()
    XCTAssertTrue(session.hasIdentity)
    XCTAssertEqual(session.identityService.pubkeyHex, keypair.publicKey.hex)
    XCTAssertNil(session.pendingCreatedAccountNsec)
  }

  func testSupersedingIdentityRetryRecoversWhilePreviousRetryIsSleeping() async throws {
    let keypair = try TestKeyMaterialFactory.makeKeypair()
    var result: IdentityService.LoadResult = .failed
    let firstAttemptRan = expectation(description: "first retry attempt ran")
    var fulfilledFirstAttempt = false
    let (session, _) = try makeSession(
      loadIdentity: { identityService in
        if !fulfilledFirstAttempt {
          fulfilledFirstAttempt = true
          firstAttemptRan.fulfill()
        }
        guard result == .loaded else { return result }
        try? identityService.importNsec(keypair.privateKey.nsec)
        return .loaded
      },
      identityRetryDelayNanoseconds: 500_000_000,
      skipPersistedFollowListStateLoad: true
    )

    session.didFinishBoot = true
    session.beginForegroundCycle()
    session.scheduleNostrStartup(maxAttempts: 2)
    await fulfillment(of: [firstAttemptRan], timeout: asyncExpectationTimeoutSeconds)

    result = .loaded
    session.handleProtectedDataDidBecomeAvailable()
    await session.nostrStartupTask?.value

    XCTAssertTrue(session.hasIdentity)
    XCTAssertNil(session.identityLoadError)
    XCTAssertEqual(session.identityService.pubkeyHex, keypair.publicKey.hex)
  }
}
