import UIKit
import XCTest

@testable import linkstr

final class DeepLinkCodecTests: XCTestCase {
  @MainActor
  func testSharedLinkExtractorExtractsURLFromAttachmentsAndText() async throws {
    let urlItem = NSExtensionItem()
    urlItem.attributedTitle = NSAttributedString(string: "automatic page title")
    urlItem.attributedContentText = NSAttributedString(string: "watch this")
    let url = try XCTUnwrap(NSURL(string: "https://example.com/demo"))
    urlItem.attachments = [NSItemProvider(object: url)]

    let textItem = NSExtensionItem()
    textItem.attributedContentText = NSAttributedString(string: "watch https://example.com/from-text now")

    let prioritizedItem = NSExtensionItem()
    let primaryURL = try XCTUnwrap(NSURL(string: "https://example.com/primary"))
    prioritizedItem.attachments = [
      NSItemProvider(object: "caption mentioning https://example.com/caption" as NSString),
      NSItemProvider(object: primaryURL)
    ]

    func extract(_ items: [Any]) async -> String? {
      await withCheckedContinuation { continuation in
        SharedLinkExtractor.extract(from: items) { continuation.resume(returning: $0) }
      }
    }

    let fromAttachment = await extract([urlItem])
    XCTAssertEqual(fromAttachment, "https://example.com/demo")
    let fromText = await extract([textItem])
    XCTAssertEqual(fromText, "https://example.com/from-text")
    let prioritized = await extract([prioritizedItem])
    XCTAssertEqual(prioritized, "https://example.com/primary")
  }

  @MainActor
  func testDelayedDraftCompletionPreservesAReplacementRequest() throws {
    let handler = DeepLinkHandler()
    let firstShareURL = try XCTUnwrap(
      LinkstrDeepLinkCodec.makeShareAppDeepLink(url: "https://example.com/same"))
    XCTAssertTrue(handler.handle(url: firstShareURL))
    let originalShare = try XCTUnwrap(handler.pendingShareDraft)
    XCTAssertTrue(handler.isCurrentShareDraft(originalShare))

    // Re-sharing the exact same URL creates a distinct draft identity.
    XCTAssertTrue(handler.handle(url: firstShareURL))
    let sameURLReplacement = try XCTUnwrap(handler.pendingShareDraft)
    XCTAssertEqual(sameURLReplacement.url, originalShare.url)
    XCTAssertNotEqual(sameURLReplacement.id, originalShare.id)
    XCTAssertFalse(handler.isCurrentShareDraft(originalShare))
    XCTAssertTrue(handler.isCurrentShareDraft(sameURLReplacement))
    handler.clearShareDraft(matching: originalShare)
    XCTAssertEqual(handler.pendingShareDraft, sameURLReplacement)

    // Replacing with a different URL also preserves the newest draft.
    let latestShare = try XCTUnwrap(
      LinkstrDeepLinkCodec.makeShareAppDeepLink(url: "https://example.com/latest"))
    XCTAssertTrue(handler.handle(url: latestShare))
    let replacementShare = try XCTUnwrap(handler.pendingShareDraft)
    handler.clearShareDraft(matching: sameURLReplacement)
    XCTAssertEqual(handler.pendingShareDraft, replacementShare)
    handler.clearShareDraft(matching: replacementShare)
    XCTAssertNil(handler.pendingShareDraft)

    let firstSaveURL = try XCTUnwrap(
      LinkstrDeepLinkCodec.makeMediaSaveAppDeepLink(url: "https://example.com/same.mp4"))
    XCTAssertTrue(handler.handle(url: firstSaveURL))
    let originalSave = try XCTUnwrap(handler.pendingMediaSaveDraft)
    XCTAssertTrue(handler.handle(url: firstSaveURL))
    let sameURLSaveReplacement = try XCTUnwrap(handler.pendingMediaSaveDraft)
    XCTAssertNotEqual(sameURLSaveReplacement.id, originalSave.id)
    XCTAssertFalse(handler.isCurrentMediaSaveDraft(originalSave))
    handler.clearMediaSaveDraft(matching: originalSave)
    XCTAssertEqual(handler.pendingMediaSaveDraft, sameURLSaveReplacement)
    handler.clearMediaSaveDraft(matching: sameURLSaveReplacement)
    XCTAssertNil(handler.pendingMediaSaveDraft)
  }

  @MainActor
  func testShareBackWaitsForDismissalAndKeepsLatestValidLink() async throws {
    try await verifyShareBack(container: nil)
  }

  @MainActor
  func testShareBackDismissesContainerHoldingActivityController() async throws {
    try await verifyShareBack(container: UIViewController())
  }

  @MainActor
  func testClearingRoutesCancelsHandoffWaitingForShareSheetDismissal() async throws {
    try await verifyShareBack(container: UIViewController(), cancelPending: true)
  }

  @MainActor
  func testQueuedReplacementInvalidatesActiveDraftBeforeDismissalCompletes() async throws {
    let handler = DeepLinkHandler()
    let shareURL = try XCTUnwrap(LinkstrDeepLinkCodec.makeShareAppDeepLink(url: "https://example.com/same"))
    XCTAssertTrue(handler.handle(url: shareURL))
    let originalDraft = try XCTUnwrap(handler.pendingShareDraft)
    XCTAssertTrue(handler.isCurrentShareDraft(originalDraft))

    try await withPresentedShareSheet { _ in
      XCTAssertTrue(handler.handle(url: shareURL))
      XCTAssertEqual(handler.pendingShareDraft, originalDraft)
      XCTAssertFalse(handler.isCurrentShareDraft(originalDraft))
      handler.clearShareDraft(matching: originalDraft)
      XCTAssertEqual(handler.pendingShareDraft, originalDraft)

      let replaced = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          handler.pendingShareDraft != nil && handler.pendingShareDraft != originalDraft
        },
        object: nil
      )
      await fulfillment(of: [replaced], timeout: 5)
      let replacementDraft = try XCTUnwrap(handler.pendingShareDraft)
      XCTAssertEqual(replacementDraft.url, originalDraft.url)
      XCTAssertNotEqual(replacementDraft.id, originalDraft.id)
      XCTAssertTrue(handler.isCurrentShareDraft(replacementDraft))
    }
  }

  func testAppDeepLinkRoundtrip() throws {
    let urlString = "https://example.com/a%20b?first=1&next=a%2Bb#section"

    let deepLink = try XCTUnwrap(LinkstrDeepLinkCodec.makeAppDeepLink(url: urlString))
    let sourceURL = try XCTUnwrap(URL(string: urlString))
    XCTAssertEqual(LinkstrDeepLinkCodec.parseRoute(fromAppDeepLink: deepLink), .openURL(sourceURL))
    XCTAssertEqual(LinkstrDeepLinkCodec.webURL(fromInput: " \n\(deepLink)\n "), urlString)
    XCTAssertEqual(LinkstrDeepLinkCodec.webURL(fromInput: urlString), urlString)
    XCTAssertEqual(LinkstrDeepLinkCodec.webURL(fromInput: "example.com/post"), "https://example.com/post")
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: deepLink.absoluteString))
  }

  func testPostInputRejectsInvalidAndNestedDeepLinks() {
    XCTAssertEqual(
      LinkstrDeepLinkCodec.webURL(fromInput: "linkstr://open?url=https%3A%2F%2Fexample.com%2Fpost"),
      "https://example.com/post")
    for input in [
      "linkstr://open", "linkstr://watch?url=https://example.com/post",
      "linkstr://open/path?url=https://example.com/post",
      "linkstr://open?url=https://example.com/post trailing text",
      "linkstr://open?url=javascript%3Aalert(1)",
      "linkstr://open?url=linkstr%3A%2F%2Fopen%3Furl%3Dhttps%3A%2F%2Fexample.com",
      "ftp://example.com/post"
    ] {
      XCTAssertNil(LinkstrDeepLinkCodec.webURL(fromInput: input), input)
    }
  }

  func testShareDeepLinkRoundtrip() throws {
    let deepLink = try XCTUnwrap(
      LinkstrDeepLinkCodec.makeShareAppDeepLink(url: "example.com/watch")
    )

    let expectedURL = try XCTUnwrap(URL(string: "https://example.com/watch"))
    XCTAssertEqual(
      LinkstrDeepLinkCodec.parseRoute(fromAppDeepLink: deepLink),
      .share(expectedURL)
    )
    XCTAssertEqual(
      LinkstrDeepLinkCodec.parseRoute(
        fromAppDeepLink: URL(string: "linkstr://share?url=https%3A%2F%2Fexample.com%2Fwatch&note=ignored")!
      ),
      .share(expectedURL)
    )
    XCTAssertNil(LinkstrDeepLinkCodec.webURL(fromInput: deepLink.absoluteString))
  }

  func testMediaSaveDeepLinkRoundtrip() throws {
    let deepLink = try XCTUnwrap(
      LinkstrDeepLinkCodec.makeMediaSaveAppDeepLink(url: "example.com/video.mp4"))

    let expectedURL = try XCTUnwrap(URL(string: "https://example.com/video.mp4"))
    XCTAssertEqual(
      LinkstrDeepLinkCodec.parseRoute(fromAppDeepLink: deepLink),
      .mediaSave(expectedURL)
    )
    XCTAssertNil(LinkstrDeepLinkCodec.webURL(fromInput: deepLink.absoluteString))
  }

  func testAppDeepLinkRejectsUnexpectedSchemeOrHost() throws {
    let url = try XCTUnwrap(
      LinkstrDeepLinkCodec.makeAppDeepLink(url: "https://x.com/jack/status/20"))
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""

    let wrongScheme = URL(string: "https://open?\(query)")!
    XCTAssertNil(LinkstrDeepLinkCodec.parseRoute(fromAppDeepLink: wrongScheme))

    let wrongHost = URL(string: "linkstr://watch?\(query)")!
    XCTAssertNil(LinkstrDeepLinkCodec.parseRoute(fromAppDeepLink: wrongHost))

    let wrongPath = URL(string: "linkstr://open/deep?\(query)")!
    XCTAssertNil(LinkstrDeepLinkCodec.parseRoute(fromAppDeepLink: wrongPath))
  }

  func testAppDeepLinkRejectsNonWebPayloadURL() throws {
    XCTAssertNil(LinkstrDeepLinkCodec.makeAppDeepLink(url: "javascript:alert('xss')"))
    XCTAssertNil(LinkstrDeepLinkCodec.makeShareAppDeepLink(url: "javascript:alert('xss')"))
    XCTAssertNil(
      LinkstrDeepLinkCodec.makeMediaSaveAppDeepLink(url: "javascript:alert('xss')"))
  }

  func testShareDeepLinkRejectsMissingPayloadURL() {
    XCTAssertNil(
      LinkstrDeepLinkCodec.parseRoute(fromAppDeepLink: URL(string: "linkstr://share")!)
    )
    XCTAssertNil(
      LinkstrDeepLinkCodec.parseRoute(fromAppDeepLink: URL(string: "linkstr://share?note=hi")!)
    )
  }

  func testMediaSaveDeepLinkRejectsMissingPayloadURL() {
    XCTAssertNil(
      LinkstrDeepLinkCodec.parseRoute(
        fromAppDeepLink: URL(string: "linkstr://save")!)
    )
  }

  func testAppDeepLinkRejectsRemovedPayloadFormat() {
    let legacyURL = URL(
      string:
        "linkstr://open?p=eyJ1cmwiOiJodHRwczovL2V4YW1wbGUuY29tL3ZpZGVvIiwidGltZXN0YW1wIjoxLCJtZXNzYWdlR1VJRCI6ImFiYyJ9"
    )!

    XCTAssertNil(LinkstrDeepLinkCodec.parseRoute(fromAppDeepLink: legacyURL))
  }
}

private extension DeepLinkCodecTests {
  @MainActor
  func withPresentedShareSheet(
    container: UIViewController? = nil,
    body: (UIViewController) async throws -> Void
  ) async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKeyWindow = scene.windows.first { !$0.isHidden && $0.windowLevel == .normal }
    let window = UIWindow(windowScene: scene)
    let host = UIViewController()
    window.rootViewController = host
    window.makeKeyAndVisible()

    func cleanup() async {
      if let presented = host.presentedViewController {
        if !presented.isBeingDismissed {
          host.dismiss(animated: false)
        }
        let deadline = Date().addingTimeInterval(5)
        while host.presentedViewController != nil, Date() < deadline {
          try? await Task.sleep(for: .milliseconds(20))
        }
      }
      window.isHidden = true
      window.rootViewController = nil
      window.windowScene = nil
      previousKeyWindow?.makeKeyAndVisible()
      await Task.yield()
    }

    let shareSheet = UIActivityViewController(
      activityItems: [URL(string: "https://example.com")!], applicationActivities: nil)
    shareSheet.popoverPresentationController?.sourceView = host.view
    if let container {
      container.addChild(shareSheet)
      shareSheet.didMove(toParent: container)
    }
    await withCheckedContinuation { continuation in
      host.present(container ?? shareSheet, animated: false) { continuation.resume() }
    }

    do {
      try await body(host)
    } catch {
      await cleanup()
      throw error
    }
    await cleanup()
  }

  @MainActor
  func verifyShareBack(container: UIViewController?, cancelPending: Bool = false) async throws {
    try await withPresentedShareSheet(container: container) { host in
      let handler = DeepLinkHandler()
      let first = try XCTUnwrap(LinkstrDeepLinkCodec.makeShareAppDeepLink(url: "https://example.com/first"))
      let latest = try XCTUnwrap(LinkstrDeepLinkCodec.makeShareAppDeepLink(url: "https://example.com/latest"))
      XCTAssertTrue(handler.handle(url: first))
      XCTAssertNil(handler.pendingShareDraft)
      XCTAssertTrue(handler.handle(url: latest))
      XCTAssertFalse(handler.handle(url: URL(string: "linkstr://share?url=ftp://example.com")!))
      if cancelPending { handler.clearPendingRoutes() }

      let completed = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in handler.pendingShareDraft != nil }, object: nil)
      completed.isInverted = cancelPending
      await fulfillment(of: [completed], timeout: cancelPending ? 1 : 5)
      XCTAssertNil(host.presentedViewController)
      XCTAssertEqual(handler.pendingShareDraft?.url, cancelPending ? nil : "https://example.com/latest")
    }
  }
}
