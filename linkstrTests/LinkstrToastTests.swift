import NostrSDK
import SwiftData
import SwiftUI
import UIKit
import XCTest

@testable import linkstr

@MainActor
final class LinkstrToastTests: AppSessionTestCase {
  private struct CleanupFailure: LocalizedError {
    var errorDescription: String? { "couldn't remove account keys from this device." }
  }

  func testOldToastCannotDismissReplacementRelayAlert() throws {
    let presenter = LinkstrToastPresenter()
    presenter.show("note saved", isSuccess: true)
    let previous = try XCTUnwrap(presenter.message?.id)
    presenter.show("offline", isSuccess: false, opensRelaySettings: true)
    let current = try XCTUnwrap(presenter.message?.id)

    presenter.dismiss(previous)
    XCTAssertEqual(presenter.message?.id, current)
    presenter.dismiss(current, tapped: true)
    XCTAssertNil(presenter.message)
    XCTAssertNotNil(presenter.relaySettingsRequest)
  }

  func testPresenterDismissesOnlyObsoleteErrorsAndPreservesUnrelatedToasts() {
    let presenter = LinkstrToastPresenter()

    presenter.show("invalid secret key (nsec).", isSuccess: false, scope: nil)
    presenter.dismissErrors(outside: "account:a")
    XCTAssertNil(presenter.message)

    presenter.show("key copied for 1 minute", isSuccess: true, scope: "account:a")
    presenter.dismissErrors(outside: nil)
    XCTAssertEqual(presenter.message?.text, "key copied for 1 minute")

    presenter.show("signed out, but cleanup failed", isSuccess: false, scope: nil)
    presenter.dismissErrors(outside: nil)
    XCTAssertEqual(presenter.message?.text, "signed out, but cleanup failed")

    presenter.dismissError(matching: ["invalid secret key (nsec)."])
    XCTAssertEqual(presenter.message?.text, "signed out, but cleanup failed")

    presenter.dismissError(matching: ["signed out, but cleanup failed"])
    XCTAssertNil(presenter.message)
  }

  func testInvalidKeyErrorClearsAfterCreatingOrImportingAccount() async throws {
    let (session, container) = try makeSession()
    session.didFinishBoot = true
    let toasts = LinkstrToastPresenter()
    let host = try showRootView(session: session, container: container, toasts: toasts)

    session.importNsec("not-a-valid-key")
    await waitUntil { toasts.message?.text == IdentityError.invalidNsec.localizedDescription }

    session.createAccount()
    await waitUntil { session.hasIdentity && toasts.message == nil }

    // While still on onboarding's "save your key" step, relay alerts must not offer dead settings navigation.
    session.composeError = session.noEnabledRelaysMessage
    await waitUntil {
      toasts.message?.text == session.noEnabledRelaysMessage && toasts.message?.opensRelaySettings == false
    }

    LinkstrToast.showSuccess("key copied for 1 minute")
    await waitUntil { toasts.message?.text == "key copied for 1 minute" }

    session.completePendingAccountCreation()
    await waitUntil { self.navigationController(in: host) != nil }
    XCTAssertEqual(toasts.message?.text, "key copied for 1 minute")

    session.logOut(clearLocalData: false)
    await waitUntil { self.navigationController(in: host) == nil }

    session.importNsec("still-invalid")
    await waitUntil { toasts.message?.text == IdentityError.invalidNsec.localizedDescription }

    let validKeypair = try XCTUnwrap(Keypair())
    session.importNsec(validKeypair.privateKey.nsec)
    await waitUntil { self.navigationController(in: host) != nil && toasts.message == nil }
  }

  func testCompletePendingAccountCreationWithProfileNameRespectsPublishOutcome() async throws {
    var shouldFailPublish = true
    let (session, _) = try makeSession(
      disableNostrStartup: false,
      hasConnectedRelays: { true },
      publishRelayEvent: { event in
        if shouldFailPublish { throw NostrServiceError.publishRejected("blocked: policy") }
        return event.id
      }
    )
    session.createAccount()
    let pendingNsec = try XCTUnwrap(session.pendingCreatedAccountNsec)

    let failed = await session.completePendingAccountCreation(profileName: "alex")
    XCTAssertFalse(failed)
    XCTAssertEqual(session.pendingCreatedAccountNsec, pendingNsec)
    XCTAssertTrue(session.shouldShowOnboarding)

    shouldFailPublish = false
    let succeeded = await session.completePendingAccountCreation(profileName: "alex")
    XCTAssertTrue(succeeded)
    XCTAssertNil(session.pendingCreatedAccountNsec)
    XCTAssertFalse(session.shouldShowOnboarding)
    XCTAssertEqual(session.currentProfileName, "alex")
  }

  func testSignOutClearsPreviousAccountErrorsWhilePreservingCleanupFailure() async throws {
    let (session, container) = try makeSession(
      clearLocalAccountData: { _ in throw CleanupFailure() }
    )
    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    session.didFinishBoot = true
    let toasts = LinkstrToastPresenter()
    let host = try showRootView(session: session, container: container, toasts: toasts)

    session.composeError = session.relayOfflineMessage
    await waitUntil {
      toasts.message?.text == session.relayOfflineMessage && toasts.message?.opensRelaySettings == true
    }

    session.logOut(clearLocalData: false)
    await waitUntil { self.navigationController(in: host) == nil && toasts.message == nil }

    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    await waitUntil { self.navigationController(in: host) != nil }

    session.composeError = session.relayOfflineMessage
    await waitUntil { toasts.message?.text == session.relayOfflineMessage }

    session.logOut(clearLocalData: true)
    await waitUntil {
      self.navigationController(in: host) == nil
        && toasts.message?.text
          == "signed out, but some local data could not be removed. couldn't remove account keys from this device."
    }
  }

  func testRelayReconnectClearsStaleOfflineToastWithoutClearingOtherErrors() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    let relay = RelayEntity(url: "wss://relay.example.com")
    container.mainContext.insert(relay)
    try container.mainContext.save()
    try session.reloadRelayConfiguration()
    session.didFinishBoot = true

    let toasts = LinkstrToastPresenter()
    _ = try showRootView(session: session, container: container, toasts: toasts)

    session.composeError = session.relayOfflineMessage
    await waitUntil { toasts.message?.text == session.relayOfflineMessage }

    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .connected)
    await waitUntil { toasts.message == nil }

    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .disconnected)
    session.composeError = "unrelated error"
    await waitUntil { toasts.message?.text == "unrelated error" }

    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .connected)
    try? await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(toasts.message?.text, "unrelated error")
  }

  func testForegroundCycleAndRelayStatesDismissOnlyMatchingBlockingToasts() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    let relay = RelayEntity(url: "wss://relay.example.com", isEnabled: false)
    container.mainContext.insert(relay)
    try container.mainContext.save()
    try session.reloadRelayConfiguration()
    session.didFinishBoot = true

    func setRelayEnabled(_ enabled: Bool) throws {
      relay.isEnabled = enabled
      try container.mainContext.save()
      try session.reloadRelayConfiguration()
    }

    let toasts = LinkstrToastPresenter()
    _ = try showRootView(session: session, container: container, toasts: toasts)

    session.composeError = session.noEnabledRelaysMessage
    await waitUntil { toasts.message?.text == session.noEnabledRelaysMessage }
    try setRelayEnabled(true)
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .connecting)
    await waitUntil { toasts.message == nil }

    session.composeError = session.relayOfflineMessage
    await waitUntil { toasts.message?.text == session.relayOfflineMessage && session.composeError == nil }
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .readOnly)
    await waitUntil { toasts.message == nil }

    session.composeError = session.relayReadOnlyMessage
    await waitUntil { toasts.message?.text == session.relayReadOnlyMessage }
    // First outage replaces read-only with offline; disabling the last relay clears offline.
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .disconnected)
    await waitUntil { toasts.message?.text == session.relayOfflineMessage && session.composeError == nil }
    try setRelayEnabled(false)
    await waitUntil { toasts.message == nil }

    // A later .readOnly -> .offline transition in the same outage cycle clears stale read-only.
    try setRelayEnabled(true)
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .readOnly)
    session.composeError = session.relayReadOnlyMessage
    await waitUntil { toasts.message?.text == session.relayReadOnlyMessage && session.composeError == nil }
    session.simulateRuntimeRelayStatusForTesting(relayURL: relay.url, status: .disconnected)
    await waitUntil { toasts.message == nil }

    session.composeError = session.relayOfflineMessage
    await waitUntil { toasts.message?.text == session.relayOfflineMessage && session.composeError == nil }
    session.beginForegroundCycle()
    await waitUntil { toasts.message == nil }

    session.composeError = session.relayOfflineMessage
    await waitUntil { toasts.message?.text == session.relayOfflineMessage && session.composeError == nil }
    // Brief active -> inactive -> active interruption does not start a new foreground cycle.
    session.handleAppDidBecomeActive()
    try? await Task.sleep(for: .milliseconds(60))
    XCTAssertEqual(toasts.message?.text, session.relayOfflineMessage)

    session.handleAppDidLeaveForeground()
    session.handleAppDidBecomeActive()
    await waitUntil { toasts.message == nil }
  }

  private func showRootView(
    session: AppSession, container: ModelContainer,
    toasts: LinkstrToastPresenter,
    notifications: PushNotificationService? = nil,
    deepLinks: DeepLinkHandler? = nil
  ) throws -> UIViewController {
    try showHostedView(
      RootView(pushNotifications: notifications ?? PushNotificationService(), toasts: toasts)
        .environmentObject(session)
        .environmentObject(deepLinks ?? DeepLinkHandler())
        .modelContainer(container)
    )
  }
}

extension LinkstrToastTests {
  func testRecoveryScreensAndAccountDeletionClearStaleToasts() async throws {
    var shouldFailCleanup = false
    let (session, container) = try makeSession(
      clearLocalAccountData: { _ in if shouldFailCleanup { throw CleanupFailure() } }
    )
    session.didFinishBoot = true
    let toasts = LinkstrToastPresenter()
    let host = try showRootView(session: session, container: container, toasts: toasts)

    session.composeError = "keychain write failed"
    await waitUntil { toasts.message?.text == "keychain write failed" }
    session.identityLoadError = "keychain locked"
    await waitUntil { toasts.message == nil }
    session.identityLoadError = nil

    session.importNsec("invalid")
    await waitUntil { toasts.message?.text == IdentityError.invalidNsec.localizedDescription }
    session.didFinishBoot = false
    session.restoreRecoveryError = "restore failed"
    await waitUntil { toasts.message == nil }
    session.restoreRecoveryError = nil
    session.didFinishBoot = true

    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    await waitUntil { self.navigationController(in: host) != nil }
    session.composeError = session.relayOfflineMessage
    await waitUntil { toasts.message?.text == session.relayOfflineMessage }
    let cleanDeleted = await session.deleteAccountAwaitingRelay()
    XCTAssertTrue(cleanDeleted)
    await waitUntil { self.navigationController(in: host) == nil && toasts.message == nil }

    shouldFailCleanup = true
    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    await waitUntil { self.navigationController(in: host) != nil }
    session.composeError = session.relayOfflineMessage
    await waitUntil { toasts.message?.text == session.relayOfflineMessage }

    let deleted = await session.deleteAccountAwaitingRelay()
    XCTAssertFalse(deleted)
    await waitUntil {
      self.navigationController(in: host) == nil
        && toasts.message?.text
          == "account deletion finished, but some local data could not be removed. "
          + "couldn't remove account keys from this device."
    }
  }

  func testConcurrentComposeErrorPresentsAfterFormMutationSucceeds() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    session.didFinishBoot = true
    let toasts = LinkstrToastPresenter()
    _ = try showRootView(session: session, container: container, toasts: toasts)

    let failed = await session.performFormMutation {
      session.composeError = "form validation failed"
      return false
    }
    XCTAssertEqual(failed.errorMessage, "form validation failed")
    try? await Task.sleep(for: .milliseconds(60))
    XCTAssertNil(toasts.message)

    let succeeded = await session.performFormMutation {
      session.composeError = session.relayOfflineMessage
      return true
    }
    XCTAssertTrue(succeeded.didSucceed)
    await waitUntil { toasts.message?.text == session.relayOfflineMessage && session.composeError == nil }
  }

  func testRelaySettingsAndNotificationNavigationReplaceVisibleStack() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    _ = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner,
      memberPubkeys: [owner], sessionID: "session"
    )
    let notifications = PushNotificationService()
    let deepLinks = DeepLinkHandler()
    let toasts = LinkstrToastPresenter()
    let host = try showRootView(
      session: session, container: container, toasts: toasts,
      notifications: notifications, deepLinks: deepLinks
    )
    session.didFinishBoot = true

    await waitUntil { self.navigationController(in: host)?.viewControllers.count == 1 }
    let initialNav = try XCTUnwrap(navigationController(in: host))
    let initialTabBar = try XCTUnwrap(tabBarController(in: initialNav))
    XCTAssertEqual(initialTabBar.selectedIndex, 0)

    deepLinks.pendingShareDraft = .init(url: "https://example.com/shared")
    await waitUntil { host.presentedViewController != nil }

    toasts.openRelaySettings()
    await waitUntil {
      guard let nav = self.navigationController(in: host) else { return false }
      return host.presentedViewController == nil
        && deepLinks.pendingShareDraft == nil
        && nav !== initialNav
        && nav.viewControllers.count == 2
    }
    let settingsNav = try XCTUnwrap(navigationController(in: host))
    settingsNav.popToRootViewController(animated: false)
    await waitUntil { self.tabBarController(in: settingsNav)?.selectedIndex == 2 }

    notifications.enqueueNavigation(userInfo: ["conversation_id": "session", "type": "new_post"])
    await waitUntil {
      guard let nav = self.navigationController(in: host) else { return false }
      return nav !== settingsNav
        && nav.viewControllers.count == 2
        && notifications.pendingNavigation == nil
        && session.pendingSessionNavigationRequest == nil
    }
    let sessionNav = try XCTUnwrap(navigationController(in: host))
    sessionNav.popToRootViewController(animated: false)
    await waitUntil { self.tabBarController(in: sessionNav)?.selectedIndex == 0 }
  }

  private func tabBarController(in controller: UIViewController?) -> UITabBarController? {
    guard let controller else { return nil }
    if let tabBar = controller as? UITabBarController { return tabBar }
    return controller.children.lazy.compactMap { self.tabBarController(in: $0) }.first
  }
}
