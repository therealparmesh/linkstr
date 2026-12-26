import SwiftData
import SwiftUI
import UIKit
import XCTest

@testable import linkstr

@MainActor
final class NotificationNavigationTests: AppSessionTestCase {
  func testDeliveredAlertMatchingUsesPostTargetsAndLeavesUnrelatedAlertsAlone() {
    let payloads: [([AnyHashable: Any], Bool)] = [
      (["conversation_id": "session", "type": "new_post", "event_id": "post"], true),
      (["conversation_id": "session", "type": "new_post", "event_id": "second"], true),
      (
        ["conversation_id": "session", "type": "new_emoji_reaction", "post_id": "post", "event_id": "reaction"],
        true
      ),
      (["conversation_id": "other", "type": "new_post", "event_id": "post"], false),
      (["conversation_id": "session", "type": "new_post", "event_id": "other"], false),
      (["conversation_id": "session", "type": "new_emoji_reaction", "event_id": "post"], false),
      (["conversation_id": "session", "type": "unknown", "post_id": "post"], false),
      (["conversation_id": "session", "type": "new_post", "event_id": 42], false)
    ]
    for (payload, expected) in payloads {
      XCTAssertEqual(
        PushNotificationService.referencesPosts(payload, sessionID: "session", postIDs: ["post", "second"]),
        expected)
    }
  }

  func testNotificationDestinationsValidateIDsAndPreserveLegacyFallback() {
    let cases: [([AnyHashable: Any], [AppRoute]?)] = [
      ([:], nil),
      (["conversation_id": 42], nil),
      (["conversation_id": " \n"], nil),
      (["conversation_id": " session "], [.session("session")]),
      (["conversation_id": "session", "type": "new_post", "post_id": "ignored"], [.session("session")]),
      (["conversation_id": "session", "type": "new_emoji_reaction", "event_id": "reaction"], [.session("session")]),
      (["conversation_id": "session", "type": "new_emoji_reaction", "post_id": " "], [.session("session")]),
      (
        ["conversation_id": "session", "type": "new_emoji_reaction", "post_id": " post ", "event_id": "reaction"],
        [.session("session", scrollToPostID: "post")]
      )
    ]
    for (payload, expected) in cases {
      XCTAssertEqual(SessionNavigationRequest(notification: payload)?.path, expected)
    }
  }

  func testLatestTapSurvivesMalformedInputAndStaleAcknowledgement() throws {
    let notifications = PushNotificationService()
    notifications.enqueueNavigation(userInfo: ["conversation_id": "session"])
    let first = try XCTUnwrap(notifications.pendingNavigation)
    notifications.enqueueNavigation(userInfo: ["conversation_id": "session"])
    let second = try XCTUnwrap(notifications.pendingNavigation)
    XCTAssertNotEqual(first.id, second.id)
    notifications.clearPendingNavigation(id: first.id)
    notifications.enqueueNavigation(userInfo: ["conversation_id": " "])
    XCTAssertEqual(notifications.pendingNavigation, second)
    notifications.clearPendingNavigation(id: second.id)
    XCTAssertNil(notifications.pendingNavigation)
  }

  func testColdStartupAndSubsequentTapsReplaceTheVisibleNavigationStack() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    for sessionID in ["session", "other-session"] {
      _ = try insertSessionFixture(
        in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner,
        memberPubkeys: [owner], sessionID: sessionID
      )
    }
    let notifications = PushNotificationService()
    let deepLinks = DeepLinkHandler()
    let reaction: [AnyHashable: Any] = [
      "conversation_id": "session", "type": "new_emoji_reaction", "post_id": "post"
    ]
    notifications.enqueueNavigation(userInfo: ["conversation_id": "other-session"])

    let host = try showHostedView(
      RootView(pushNotifications: notifications)
        .environmentObject(session)
        .environmentObject(deepLinks)
        .modelContainer(container))

    await waitUntil { session.pendingSessionNavigationRequest?.sessionID == "other-session" }
    notifications.enqueueNavigation(userInfo: reaction)
    await waitUntil { session.pendingSessionNavigationRequest?.postID == "post" }
    session.didFinishBoot = true
    await waitUntil {
      self.navigationController(in: host)?.viewControllers.count == 2
        && session.pendingSessionNavigationRequest == nil
    }
    let coldTargetView = try XCTUnwrap(navigationController(in: host)?.topViewController?.view)
    try await verifyLatePostScrollsWithoutOpening(
      in: container.mainContext, owner: owner, sessionID: "session", postID: "post", targetView: coldTargetView)

    try await verifyNotificationDismissesCovers(
      deepLinks: deepLinks, notifications: notifications, session: session, host: host)
    await verifyCrossRouteDeepLinkTransitions(deepLinks: deepLinks, host: host)
    deepLinks.clearPendingRoutes()
    await waitUntil { host.presentedViewController == nil }

    let beforeReaction = try XCTUnwrap(navigationController(in: host))
    notifications.enqueueNavigation(userInfo: reaction)
    let reactionStack = try await waitForReplacedStack(
      after: beforeReaction, notifications: notifications, session: session, host: host)
    notifications.enqueueNavigation(userInfo: reaction)
    let replacedStack = try await waitForReplacedStack(
      after: reactionStack, notifications: notifications, session: session, host: host)
    try await verifyRapidTapsLandOnLatestDestination(
      owner: owner, after: replacedStack, notifications: notifications, session: session, host: host)
  }

  private func verifyNotificationDismissesCovers(
    deepLinks: DeepLinkHandler, notifications: PushNotificationService, session: AppSession, host: UIViewController
  ) async throws {
    let present: [() -> Void] = [
      { deepLinks.pendingShareDraft = .init(url: "https://example.com/shared") },
      // Exercise the save recovery screen without depending on a remote download.
      { deepLinks.pendingMediaSaveDraft = .init(url: "invalid") },
      { _ = deepLinks.handle(url: URL(string: "linkstr://open?url=https%3A%2F%2Fexample.invalid")!) }
    ]
    let firstPayload: [AnyHashable: Any] = ["conversation_id": "session", "type": "new_post"]
    for showPresentation in present {
      showPresentation()
      await waitUntil { host.presentedViewController != nil }
      let previous = try XCTUnwrap(navigationController(in: host))
      notifications.enqueueNavigation(userInfo: firstPayload)
      _ = try await waitForReplacedStack(after: previous, notifications: notifications, session: session, host: host)
      await waitUntil { host.presentedViewController == nil }
      XCTAssertNil(deepLinks.pendingShareDraft)
      XCTAssertNil(deepLinks.pendingMediaSaveDraft)
      XCTAssertNil(deepLinks.pendingSharedURL)
    }
  }

  private func verifyCrossRouteDeepLinkTransitions(
    deepLinks: DeepLinkHandler, host: UIViewController
  ) async {
    XCTAssertTrue(deepLinks.handle(url: URL(string: "linkstr://open?url=https%3A%2F%2Fexample.invalid")!))
    await waitUntil { host.presentedViewController != nil && deepLinks.pendingSharedURL != nil }

    XCTAssertTrue(deepLinks.handle(url: URL(string: "linkstr://share?url=https%3A%2F%2Fexample.com%2Fshared")!))
    await waitUntil {
      host.presentedViewController != nil
        && deepLinks.pendingSharedURL == nil
        && deepLinks.pendingShareDraft?.url == "https://example.com/shared"
    }

    XCTAssertTrue(deepLinks.handle(url: URL(string: "linkstr://save?url=https%3A%2F%2Fexample.invalid")!))
    await waitUntil {
      host.presentedViewController != nil
        && deepLinks.pendingShareDraft == nil
        && deepLinks.pendingMediaSaveDraft?.url == "https://example.invalid"
    }
  }

  func testWatchButtonPrefersNewestIncomingUnreadThenNewestPost() throws {
    let owner = try TestKeyMaterialFactory.makePubkeyHex()
    let author = try TestKeyMaterialFactory.makePubkeyHex()
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    let posts = try (0..<4).map { index in
      try SessionMessageEntity(
        eventID: "post-\(index)", ownerPubkey: owner, conversationID: "session", rootID: "post-\(index)",
        kind: .root, senderPubkey: index == 0 ? owner : author, url: nil, note: nil,
        timestamp: .now.addingTimeInterval(Double(-index)), linkType: .generic
      )
    }
    posts[1].readAt = .now
    XCTAssertEqual(SessionPostsView.firstWatchPost(in: posts, ownerPubkey: owner)?.rootID, "post-2")
    posts[2].readAt = .now
    XCTAssertEqual(SessionPostsView.firstWatchPost(in: posts, ownerPubkey: owner)?.rootID, "post-3")
    posts[3].readAt = .now
    XCTAssertEqual(SessionPostsView.firstWatchPost(in: posts, ownerPubkey: owner)?.rootID, "post-0")
    XCTAssertNil(SessionPostsView.firstWatchPost(in: [], ownerPubkey: owner))
  }

  func testWatchStartsAtRequestedPostAndLeavesEarlierPostsUnread() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    let author = try TestKeyMaterialFactory.makePubkeyHex()
    let context = container.mainContext
    _ = try insertSessionFixture(
      in: context, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner, author],
      sessionID: "session"
    )
    let posts = try (0..<4).map { index in
      try SessionMessageEntity(
        eventID: "post-\(index)", ownerPubkey: owner, conversationID: "session", rootID: "post-\(index)",
        kind: .root, senderPubkey: author, url: nil, note: nil,
        timestamp: .now.addingTimeInterval(Double(-index)), linkType: .generic
      )
    }
    posts.forEach { context.insert($0) }
    try context.save()

    let host = try showHostedView(
      NavigationStack { SessionPostsView(ownerPubkey: owner, sessionID: "session", startingWatchPostID: "post-3") }
        .environmentObject(session).modelContainer(container))

    await waitUntil { posts[3].readAt != nil && self.hasScrolledList(in: host.view) }
    XCTAssertTrue(posts.prefix(3).allSatisfy { $0.readAt == nil })
  }
}

extension NotificationNavigationTests {
  func testNativeBackSwipeEnablesInteractivePopOnPushedViewsAndRestoresDelegate() async throws {
    let model = BackSwipeTestModel()
    let host = try showHostedView(
      BackSwipeTestHarness(model: model) {
        Color.clear.toolbarVisibility(.hidden, for: .navigationBar).linkstrNativeBackSwipe()
      })
    let nav = try XCTUnwrap(navigationController(in: host))
    let gesture = try XCTUnwrap(nav.interactivePopGestureRecognizer)
    let originalDelegate = gesture.delegate

    let pan = UIPanGestureRecognizer()
    model.attachRootBackSwipe = true
    await waitUntil { gesture.delegate !== originalDelegate }
    XCTAssertEqual(nav.viewControllers.count, 1)
    XCTAssertEqual(gesture.delegate?.gestureRecognizerShouldBegin?(gesture), false)
    XCTAssertEqual(gesture.delegate?.gestureRecognizer?(gesture, shouldBeRequiredToFailBy: pan), false)
    model.attachRootBackSwipe = false
    await waitUntil { gesture.delegate === originalDelegate }

    model.path = [1]
    await waitUntil {
      nav.viewControllers.count == 2 && nav.transitionCoordinator == nil && gesture.delegate !== originalDelegate
    }
    let delegate = try XCTUnwrap(gesture.delegate)
    XCTAssertTrue(gesture.isEnabled && delegate.gestureRecognizerShouldBegin?(gesture) == true)
    XCTAssertEqual(delegate.gestureRecognizer?(gesture, shouldBeRequiredToFailBy: pan), true)
    XCTAssertEqual(
      delegate.gestureRecognizer?(gesture, shouldBeRequiredToFailBy: UIScreenEdgePanGestureRecognizer()), false)
    XCTAssertEqual(delegate.gestureRecognizer?(gesture, shouldBeRequiredToFailBy: gesture), false)

    weak let poppedController = nav.viewControllers.last
    model.path = []
    await waitUntil { nav.viewControllers.count == 1 && gesture.delegate === originalDelegate }
    await waitUntil { poppedController == nil }
  }

  func testWatchOverlayDisablesNavigationPopAndRestoresItOnExit() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    let context = container.mainContext
    _ = try insertSessionFixture(
      in: context, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner], sessionID: "session")
    let post = try SessionMessageEntity(
      eventID: "post-0", ownerPubkey: owner, conversationID: "session", rootID: "post-0",
      kind: .root, senderPubkey: owner, url: nil, note: nil, timestamp: .now, linkType: .generic)
    context.insert(post)
    try context.save()

    let model = BackSwipeTestModel()
    let host = try showHostedView(
      BackSwipeTestHarness(model: model) {
        SessionPostsView(ownerPubkey: owner, sessionID: "session", startingWatchPostID: "post-0")
      }.environmentObject(session).modelContainer(container))
    let nav = try XCTUnwrap(navigationController(in: host))
    let navGesture = try XCTUnwrap(nav.interactivePopGestureRecognizer)
    let originalNavDelegate = navGesture.delegate

    model.path = [1]
    await waitUntil {
      nav.viewControllers.count == 2 && nav.transitionCoordinator == nil
        && self.watchEdgeRecognizer(in: nav.topViewController?.view) != nil
        && navGesture.delegate !== originalNavDelegate
        && navGesture.delegate?.gestureRecognizerShouldBegin?(navGesture) == false
    }
    let pan = UIPanGestureRecognizer()
    let watchGesture = try XCTUnwrap(watchEdgeRecognizer(in: nav.topViewController?.view))
    XCTAssertTrue(watchGesture.isEnabled && watchGesture.edges == .left)
    XCTAssertEqual(navGesture.delegate?.gestureRecognizer?(navGesture, shouldBeRequiredToFailBy: pan), false)
    context.delete(post)
    try context.save()
    await waitUntil {
      self.watchEdgeRecognizer(in: nav.topViewController?.view) == nil
        && navGesture.delegate?.gestureRecognizerShouldBegin?(navGesture) == true
        && navGesture.delegate?.gestureRecognizer?(navGesture, shouldBeRequiredToFailBy: pan) == true
    }
  }

  func testConversationsViewResetsArchivedModeWhenLastArchivedSessionClears() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    let archived = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner,
      memberPubkeys: [owner], sessionID: "archived-only"
    )
    archived.isArchived = true
    try container.mainContext.save()

    var showingArchived = true
    _ = try showHostedView(
      ConversationsView(
        ownerPubkey: owner,
        isShowingArchivedSessions: Binding(get: { showingArchived }, set: { showingArchived = $0 }),
        createSession: {}, openSession: { _ in }
      ).environmentObject(session).modelContainer(container)
    )
    archived.isArchived = false
    try container.mainContext.save()
    await waitUntil { !showingArchived }
  }
}

@MainActor @Observable
private final class BackSwipeTestModel {
  var path: [Int] = []
  var attachRootBackSwipe = false
}

private struct BackSwipeTestHarness<Destination: View>: View {
  @Bindable var model: BackSwipeTestModel
  @ViewBuilder let destination: () -> Destination

  var body: some View {
    NavigationStack(path: $model.path) {
      Color.clear
        .background { if model.attachRootBackSwipe { Color.clear.linkstrNativeBackSwipe() } }
        .toolbarVisibility(.hidden, for: .navigationBar)
        .navigationDestination(for: Int.self) { _ in destination() }
    }
  }
}

private extension NotificationNavigationTests {
  func waitForReplacedStack(
    after previous: UINavigationController,
    notifications: PushNotificationService, session: AppSession, host: UIViewController
  ) async throws -> UINavigationController {
    await waitUntil {
      guard let current = self.navigationController(in: host) else { return false }
      return current !== previous
        && current.viewControllers.count == 2
        && notifications.pendingNavigation == nil
        && session.pendingSessionNavigationRequest == nil
    }
    return try XCTUnwrap(navigationController(in: host))
  }

  func verifyRapidTapsLandOnLatestDestination(
    owner: String, after replacedStack: UINavigationController,
    notifications: PushNotificationService, session: AppSession, host: UIViewController
  ) async throws {
    // Use an uninserted post_id for the first tap so only landing on other-session/other-post can scroll.
    notifications.enqueueNavigation(
      userInfo: ["conversation_id": "session", "type": "new_emoji_reaction", "post_id": "stale-post"])
    notifications.enqueueNavigation(
      userInfo: ["conversation_id": "other-session", "type": "new_emoji_reaction", "post_id": "other-post"])
    let rapidStack = try await waitForReplacedStack(
      after: replacedStack, notifications: notifications, session: session, host: host)
    let targetView = try XCTUnwrap(rapidStack.topViewController?.view)
    try await verifyLatePostScrollsWithoutOpening(
      in: session.modelContext, owner: owner, sessionID: "other-session", postID: "other-post", targetView: targetView)
  }

  func verifyLatePostScrollsWithoutOpening(
    in context: ModelContext, owner: String, sessionID: String, postID: String, targetView: UIView
  ) async throws {
    for index in 0..<40 {
      let id = "\(sessionID)-filler-\(index)"
      context.insert(
        try SessionMessageEntity(
          eventID: id, ownerPubkey: owner, conversationID: sessionID, rootID: id,
          kind: .root, senderPubkey: owner, url: nil, note: nil, timestamp: .now, linkType: .generic
        ))
    }
    let post = try SessionMessageEntity(
      eventID: postID, ownerPubkey: owner, conversationID: sessionID, rootID: postID,
      kind: .root, senderPubkey: String(repeating: "b", count: 64), url: nil, note: nil,
      timestamp: .now.addingTimeInterval(-60), linkType: .generic
    )
    context.insert(post)
    try context.save()
    await waitUntil { self.hasScrolledList(in: targetView) }
    XCTAssertNil(post.readAt, "notification scrolling must not open the post detail")
  }

  func hasScrolledList(in view: UIView) -> Bool {
    if let scroll = view as? UIScrollView, scroll.contentOffset.y > 500 { return true }
    return view.subviews.contains { self.hasScrolledList(in: $0) }
  }

  func watchEdgeRecognizer(in view: UIView?) -> UIScreenEdgePanGestureRecognizer? {
    view?.gestureRecognizers?.compactMap { $0 as? UIScreenEdgePanGestureRecognizer }.first
  }
}
