import SwiftData
import XCTest

@testable import linkstr

extension AppSessionContactAndRelayTests {
  func testRelayDiagnosticsSurviveRetriesAndClearOnRecovery() throws {
    let (session, container) = try makeSession()
    let relay = RelayEntity(url: "wss://relay.example.com")
    container.mainContext.insert(relay)
    session.updateRuntimeRelayStatus(relayURL: relay.url, status: .failed, message: "connection refused")
    for status in [RelayHealthStatus.connecting, .disconnected, .failed, .connecting] {
      session.updateRuntimeRelayStatus(relayURL: relay.url, status: status, message: nil)
      XCTAssertEqual(session.relayStatus(for: relay), status)
      XCTAssertEqual(session.relayErrorMessage(for: relay), "connection refused")
    }
    session.updateRuntimeRelayStatus(relayURL: relay.url, status: .failed, message: "timed out")
    XCTAssertEqual(session.relayErrorMessage(for: relay), "timed out")
    session.updateRuntimeRelayStatus(relayURL: relay.url, status: .connected, message: nil)
    XCTAssertNil(session.relayErrorMessage(for: relay))
  }

  func testBootUsesVirtualDefaultRelaysWhenStoreIsEmpty() async throws {
    let (session, container) = try makeSession()

    await session.boot()

    let expectedRelayURLs = [
      "wss://nostr.bitcoiner.social", "wss://relay.primal.net", "wss://nos.lol",
      "wss://nostr.mom", "wss://nostr.satoshisfrens.win"
    ]
    XCTAssertEqual(session.configuredRelays.map(\.url), expectedRelayURLs)
    XCTAssertTrue(try fetchPersistedRelays(in: container.mainContext).isEmpty)
  }

  func testBootPreservesUnmarkedPersistedRelayRows() async throws {
    let relaySettingsUserDefaults = makeRelaySettingsUserDefaults()
    let (session, container) = try makeSession(
      relaySettingsUserDefaults: relaySettingsUserDefaults
    )
    let unmarkedPersistedRelayURLs = [
      "wss://relay.damus.io",
      "wss://relay.primal.net",
      "wss://nos.lol",
      "wss://relay.snort.social",
      "wss://nostr.satoshisfrens.win"
    ]

    unmarkedPersistedRelayURLs.forEach { container.mainContext.insert(RelayEntity(url: $0)) }
    try container.mainContext.save()

    await session.boot()

    XCTAssertEqual(session.configuredRelays.map(\.url), unmarkedPersistedRelayURLs)
    XCTAssertEqual(
      try fetchPersistedRelays(in: container.mainContext).map(\.url), unmarkedPersistedRelayURLs)
  }

  func testAddingCustomRelayRejectsInvalidAddressesAndBacksUpValidSettings() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()

    for invalid in [
      "https://invalid-relay.example.com", "wss://", "wss://user:pass@relay.example.com",
      "wss://relay.example.com:0", "wss://relay.example.com:65536", "wss://[::1]:18446744073709551616"
    ] {
      XCTAssertFalse(session.addRelay(url: invalid), invalid)
    }
    XCTAssertTrue(try fetchPersistedRelays(in: container.mainContext).isEmpty)

    session.addRelay(url: "wss://relay.example.com")
    var relays = try fetchPersistedRelays(in: container.mainContext)
    XCTAssertEqual(relays.count, RelayDefaults.urls.count + 1)
    XCTAssertEqual(
      Set(relays.map(\.url)),
      Set(RelayDefaults.urls).union(["wss://relay.example.com"])
    )
    XCTAssertTrue(relays.allSatisfy(\.isEnabled))
    XCTAssertEqual(
      Set(session.configuredRelays.map(\.url)),
      Set(RelayDefaults.urls).union(["wss://relay.example.com"])
    )

    session.addRelay(url: "wss://relay.example.com/")
    XCTAssertEqual(session.composeError, "that relay is already in your list.")
    relays = try fetchPersistedRelays(in: container.mainContext)
    XCTAssertEqual(relays.count, RelayDefaults.urls.count + 1)
    let data = try await session.prepareBackup()
    let backup = try await session.backupWorker.decode(data)
    XCTAssertEqual(Set(backup.settings.relays.map(\.url)), Set(RelayDefaults.urls + ["wss://relay.example.com"]))
  }

  func testBackupRejectsStoredRelayCredentialsAndKeepsLegacyPorts() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let privateRelay = "wss://user:pass@relay.example.com"
    let legacyRelay = "wss://other.example.com:65536"
    for url in [privateRelay, legacyRelay] {
      container.mainContext.insert(RelayEntity(url: url))
    }
    do {
      _ = try await session.prepareBackup()
      XCTFail("backup included a relay with login details")
    } catch { XCTAssertEqual(error as? BackupError, .invalidSavedRelay) }

    try session.relayStore.removeRelay(url: privateRelay)
    let data = try await session.prepareBackup()
    let backup = try await session.backupWorker.decode(data)
    XCTAssertEqual(backup.settings.relays.map(\.url), [legacyRelay])
  }

  func testRelayMutationsMaterializeDefaultsAndPreserveCustomEmptyState() async throws {
    let (session, container) = try makeSession()

    await session.boot()

    let firstRelay = try XCTUnwrap(session.configuredRelays.first)
    session.toggleRelay(firstRelay)
    var relays = try fetchPersistedRelays(in: container.mainContext)
    XCTAssertEqual(relays.count, RelayDefaults.urls.count)
    XCTAssertFalse(relays.contains(where: { $0.url == firstRelay.url && $0.isEnabled }))

    for relay in session.configuredRelays {
      session.removeRelay(relay)
    }

    relays = try fetchPersistedRelays(in: container.mainContext)
    XCTAssertTrue(relays.isEmpty)
    XCTAssertTrue(session.configuredRelays.isEmpty)
  }

  func testRestoreDefaultRelaysReturnsToVirtualDefaults() async throws {
    let (session, container) = try makeSession()

    await session.boot()
    session.addRelay(url: "wss://custom.example.com")
    var relays = try fetchPersistedRelays(in: container.mainContext)
    XCTAssertEqual(relays.count, RelayDefaults.urls.count + 1)

    session.restoreDefaultRelays()
    relays = try fetchPersistedRelays(in: container.mainContext)

    XCTAssertTrue(relays.isEmpty)
    XCTAssertEqual(session.configuredRelays.map(\.url), RelayDefaults.urls)
  }

  func testIdentifiesRelayConnectionAlertMessages() throws {
    let (session, _) = try makeSession()

    let connectionAlerts = [
      session.relayOfflineMessage, session.noEnabledRelaysMessage,
      session.relayReadOnlyMessage, session.relaySendTimeoutMessage,
      NostrServiceError.publishTimedOut.localizedDescription
    ]
    for message in connectionAlerts {
      XCTAssertTrue(session.isRelayConnectionAlertMessage(message), message)
    }

    let deletionWarning = "session deleted, but older relay copies of its posts may remain."
    XCTAssertFalse(session.isRelayConnectionAlertMessage(deletionWarning))
  }

  private func bootWithRelay(onStart: @escaping () -> Void) async throws -> (AppSession, RelayEntity) {
    var overrides = AppSession.TestingOverrides()
    overrides.disableNostrStartup = false
    overrides.skipNostrNetworkStartup = true
    let started = expectation(description: "initial relay startup")
    var initial = true
    overrides.onNostrStart = {
      if initial {
        initial = false
        started.fulfill()
      } else {
        onStart()
      }
    }
    let (session, container) = try makeSession(testingOverrides: overrides)
    try session.identityService.createNewIdentity()
    let relay = RelayEntity(url: "wss://relay.example.com")
    container.mainContext.insert(relay)
    try container.mainContext.save()
    await session.boot()
    await fulfillment(of: [started], timeout: asyncExpectationTimeoutSeconds)
    return (session, relay)
  }

  func testBackgroundClearsRuntimeRelayStateBeforeForegroundRebuild() async throws {
    let restarted = expectation(description: "relay restarted")
    let (session, relay) = try await bootWithRelay { restarted.fulfill() }
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .connected)
    XCTAssertEqual(session.relayStatus(for: relay), .connected)
    let sourceService = session.nostrService
    session.handleAppDidLeaveForeground()
    XCTAssertTrue(session.nostrService === sourceService)
    XCTAssertEqual(session.relayStatus(for: relay), .disconnected)
    session.handleAppDidBecomeActive()
    await fulfillment(of: [restarted], timeout: asyncExpectationTimeoutSeconds)
    XCTAssertEqual(session.relayStatus(for: relay), .disconnected)
  }

  func testForegroundStartupOnlyStartsOncePerForegroundEntryWhenNoRelayBecomesHealthy() async throws {
    let resumed = expectation(description: "restart after background")
    let duplicate = expectation(description: "unexpected extra startup")
    duplicate.isInverted = true
    var expectingResume = false
    let (session, relay) = try await bootWithRelay {
      if expectingResume {
        expectingResume = false
        resumed.fulfill()
      } else {
        duplicate.fulfill()
      }
    }
    XCTAssertEqual(session.relayStatus(for: relay), .disconnected)
    session.handleAppDidBecomeActive()
    await Task.yield()
    session.handleAppDidLeaveForeground()
    await Task.yield()
    expectingResume = true
    session.handleAppDidBecomeActive()
    await fulfillment(of: [resumed], timeout: asyncExpectationTimeoutSeconds)
    await fulfillment(of: [duplicate], timeout: 0.15)
  }

  private func sessionAfterOfflineToast() throws -> (AppSession, RelayEntity) {
    let (session, container) = try makeSession(passiveOfflineToastGraceInterval: 0.01)
    let relay = RelayEntity(url: "wss://relay.example.com")
    container.mainContext.insert(relay)
    try container.mainContext.save()

    session.beginForegroundCycle()
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .connected)
    session.simulateRuntimeRelayStatusForTesting(
      relayURL: relay.url,
      status: .failed,
      message: "relay dropped"
    )

    let firstToastDeadline = Date(timeIntervalSinceNow: asyncExpectationTimeoutSeconds)
    while session.composeError != "you’re offline. waiting for a relay connection.",
      Date() < firstToastDeadline
    {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }

    XCTAssertEqual(session.composeError, "you’re offline. waiting for a relay connection.")

    return (session, relay)
  }

  func testPassiveOfflineToastDoesNotLoopAcrossForegroundRelayFlaps() throws {
    let (session, relay) = try sessionAfterOfflineToast()
    session.composeError = nil
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .connected)
    session.simulateRuntimeRelayStatusForTesting(
      relayURL: relay.url,
      status: .failed,
      message: "relay dropped again"
    )

    let secondToastDeadline = Date(timeIntervalSinceNow: 0.2)
    while session.composeError == nil, Date() < secondToastDeadline {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }

    XCTAssertNil(session.composeError)
  }

  func testPassiveOfflineToastRearmsOnNextForegroundCycle() throws {
    let (session, relay) = try sessionAfterOfflineToast()
    session.composeError = nil
    session.beginForegroundCycle()
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .connected)
    session.simulateRuntimeRelayStatusForTesting(
      relayURL: relay.url,
      status: .failed,
      message: "relay dropped after reopen"
    )

    let secondToastDeadline = Date(timeIntervalSinceNow: asyncExpectationTimeoutSeconds)
    while session.composeError != "you’re offline. waiting for a relay connection.",
      Date() < secondToastDeadline
    {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }

    XCTAssertEqual(session.composeError, "you’re offline. waiting for a relay connection.")
  }

  func testPassiveOfflineToastWaitsThroughInitialForegroundReconnectGrace() throws {
    let (session, container) = try makeSession(passiveOfflineToastGraceInterval: 0.1)
    let relay = RelayEntity(url: "wss://relay.example.com")
    container.mainContext.insert(relay)
    try container.mainContext.save()

    session.beginForegroundCycle()
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .connected)
    session.simulateRuntimeRelayStatusForTesting(
      relayURL: relay.url,
      status: .failed,
      message: "relay dropped during reconnect"
    )

    XCTAssertNil(session.composeError)

    let toastDeadline = Date(timeIntervalSinceNow: asyncExpectationTimeoutSeconds)
    while session.composeError != "you’re offline. waiting for a relay connection.",
      Date() < toastDeadline
    {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }

    XCTAssertEqual(session.composeError, "you’re offline. waiting for a relay connection.")
  }

  func testForegroundCycleClearsStaleOfflineToast() throws {
    let (session, _) = try makeSession(passiveOfflineToastGraceInterval: 0.01)

    session.composeError = "you’re offline. waiting for a relay connection."

    session.beginForegroundCycle()

    XCTAssertNil(session.composeError)
  }
}
