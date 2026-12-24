import CoreImage
import Observation
import SwiftData
import SwiftUI
import UIKit
import XCTest

@testable import linkstr

extension AppSessionPresentationTests {
  @MainActor
  func testCancelledPhotoSaveStopsBeforeRequestingLibraryAccess() async {
    let save = Task { @MainActor in
      withUnsafeCurrentTask { $0?.cancel() }
      do {
        try await LocalMediaExportTarget(fileURL: URL(fileURLWithPath: "/missing-video.mp4")).saveToPhotos()
        XCTFail("a cancelled save must not reach Photos")
      } catch is CancellationError {
        // Cancellation takes precedence over permission and missing-file errors.
      } catch {
        XCTFail("expected cancellation, received \(error)")
      }
    }
    await save.value
  }

  @MainActor
  func testCachedDisplayValuesNotifyObserversWhenEdited() async throws {
    let owner = try TestKeyMaterialFactory.makePubkeyHex()
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    let post = try SessionMessageEntity(
      eventID: "preview", ownerPubkey: owner, conversationID: "session", rootID: "preview",
      kind: .root, senderPubkey: owner, url: "https://example.org", note: nil,
      timestamp: .now, linkType: .generic
    )
    let session = try SessionEntity(ownerPubkey: owner, sessionID: "session", name: "", createdByPubkey: owner)
    let contact = try ContactEntity(ownerPubkey: owner, targetPubkey: owner)
    let fields: [(String, () -> String?)] = [
      ("preview title", { post.metadataTitle }), ("thumbnail", { post.thumbnailURL }),
      ("session name", { session.name }), ("contact alias", { contact.localAlias })
    ]
    for value in ["updated", "", "updated again"] {
      let notifications = fields.map { name, read in
        _ = read()  // Warm the cache before SwiftUI subscribes on a later render.
        let notification = expectation(description: "\(name) changed to \(value)")
        withObservationTracking {
          _ = read()
        } onChange: {
          notification.fulfill()
        }
        return notification
      }
      let optionalValue = value.isEmpty ? nil : value
      try post.setMetadata(title: optionalValue, thumbnailURL: optionalValue)
      try session.updateName(value, updatedAt: .now)
      try contact.updateAlias(optionalValue)
      await fulfillment(of: notifications, timeout: 0.1)
      XCTAssertEqual(post.metadataTitle, optionalValue)
      XCTAssertEqual(post.thumbnailURL, optionalValue)
      XCTAssertEqual(session.name, value)
      XCTAssertEqual(contact.localAlias, optionalValue)
    }
  }
}

final class AppSessionPresentationTests: XCTestCase {
  @MainActor
  func testThumbnailCacheKeepsDistinctSizesAndEvictsBoth() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
    let cache = ThumbnailImageCache.shared
    defer {
      try? FileManager.default.removeItem(at: url)
      cache.removeImage(at: url.path)
    }
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 360))
    let data = renderer.pngData { context in
      UIColor.blue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
    }
    try data.write(to: url)

    async let firstRow = cache.loadImageAsync(at: url.path, size: .listRow)
    async let secondRow = cache.loadImageAsync(at: url.path, size: .listRow)
    let (row, duplicateRow) = await (firstRow, secondRow)
    XCTAssertTrue(row === duplicateRow)
    let preview = await cache.loadImageAsync(at: url.path)
    XCTAssertEqual(row?.cgImage?.width, 256)
    XCTAssertEqual(preview?.cgImage?.width, 512)

    try FileManager.default.removeItem(at: url)
    cache.removeImage(at: url.path)
    let removedRow = await cache.loadImageAsync(at: url.path, size: .listRow)
    let removedPreview = await cache.loadImageAsync(at: url.path)
    XCTAssertNil(removedRow)
    XCTAssertNil(removedPreview)
  }

  func testPreviewTitleOmitsSourcePlaceholdersAndPreservesRealTitles() {
    let youtube = "https://youtu.be/aqz-KE-bpKQ"
    XCTAssertNil(LinkstrPostPreview.displayTitle("- YouTube", for: youtube))
    XCTAssertNil(LinkstrPostPreview.displayTitle(youtube, for: youtube))
    XCTAssertNil(LinkstrPostPreview.displayTitle("  |  ", for: youtube))
    XCTAssertEqual(
      LinkstrPostPreview.displayTitle("Big Buck Bunny - YouTube", for: youtube), "Big Buck Bunny - YouTube"
    )
    XCTAssertNil(LinkstrPostPreview.displayTitle("X", for: "https://x.com/jack/status/20"))
    let tiktok = "https://www.tiktok.com/@scout2015/video/6718335390845095173"
    XCTAssertEqual(
      LinkstrPostPreview.displayTitle("TikTok · Scout, Suki & Stella", for: tiktok), "Scout, Suki & Stella"
    )
    XCTAssertNil(LinkstrPostPreview.displayTitle("TikTok · ", for: tiktok))
    XCTAssertEqual(LinkstrPostPreview.displayTitle("Scout · Stella", for: tiktok), "Scout · Stella")
    XCTAssertNil(LinkstrPostPreview.displayTitle("Example.org", for: "https://example.org"))
    XCTAssertEqual(LinkstrPostPreview.displayTitle("Example Domain", for: "https://example.org"), "Example Domain")
    for url in ["https://vm.tiktok.com/ZM8abcdef/", "https://www.instagram.com/p/C1234567890/"] {
      XCTAssertTrue(LinkstrPostPreview.expectsThumbnail(for: url), url)
    }
    for url in ["https://www.tiktok.com/@muse", "https://x.com/jack/status/20", "https://example.org"] {
      XCTAssertFalse(LinkstrPostPreview.expectsThumbnail(for: url), url)
    }
  }

  @MainActor
  func testThemedQRCodePreservesItsPayload() throws {
    let payload = "npub1example"
    let image = try XCTUnwrap(QRCodeGenerator.image(for: payload)?.cgImage)
    let detector = try XCTUnwrap(
      CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
    )
    let codes = detector.features(in: CIImage(cgImage: image)).compactMap { $0 as? CIQRCodeFeature }

    XCTAssertEqual(codes.first?.messageString, payload)
  }

  func testReactionHoldCanPauseAndReverseWithoutDraggingBelowTheStartingEmoji() {
    let hold = ReactionHold(emoji: "🔥")
    hold.move(to: -3)
    XCTAssertEqual(hold.speed, 0)

    hold.move(to: -24)
    let slow = hold.speed
    XCTAssertGreaterThan(slow, 0)
    hold.move(to: -160)
    XCTAssertGreaterThan(hold.speed, slow)

    hold.move(to: -90)
    XCTAssertEqual(hold.speed, 0)
    hold.move(to: -24)
    XCTAssertLessThan(hold.speed, 0)
  }

  func testReactionSummaryReadOnlyBadgeTextHidesSingleReactionAndCapsAtTenPlus() {
    XCTAssertNil(
      ReactionSummary(emoji: "🔥", count: 1, includesCurrentUser: false).readOnlyBadgeText
    )
    XCTAssertEqual(
      ReactionSummary(emoji: "🔥", count: 2, includesCurrentUser: false).readOnlyBadgeText,
      "2"
    )
    XCTAssertEqual(
      ReactionSummary(emoji: "🔥", count: 10, includesCurrentUser: false).readOnlyBadgeText,
      "10"
    )
    XCTAssertEqual(
      ReactionSummary(emoji: "🔥", count: 11, includesCurrentUser: false).readOnlyBadgeText,
      "10+"
    )
  }

  func testTwitterStatusResponseParserExtractsPreviewFromVXPath() throws {
    XCTAssertFalse(TwitterStatusMediaSummary.empty.hasResolvedStatus)
    XCTAssertFalse(TwitterStatusMediaSummary.empty.isCacheable)
    let json = try jsonObject(
      from: """
        {
          "user_name": "frankie",
          "user_screen_name": "FrankieIsLost",
          "text": "watching the skyline drift by",
          "mediaURLs": ["https://pbs.twimg.com/media/HCsD9p5XwAAANE6.jpg"],
          "media_extended": [
            {
              "type": "image",
              "thumbnail_url": "https://pbs.twimg.com/media/HCsD9p5XwAAANE6.jpg",
              "url": "https://pbs.twimg.com/media/HCsD9p5XwAAANE6.jpg"
            }
          ]
        }
        """
    )

    let summary = TwitterStatusResponseParser.mediaSummary(from: json)
    XCTAssertTrue(summary.hasResolvedStatus)
    XCTAssertTrue(summary.isCacheable)
    var partial = summary
    partial.isComplete = false
    XCTAssertTrue(partial.hasResolvedStatus)
    XCTAssertFalse(partial.isCacheable)
    XCTAssertFalse(summary.hasVideo)
    XCTAssertEqual(summary.preview?.title, "frankie (@FrankieIsLost)")
    XCTAssertEqual(summary.preview?.bodyText, "watching the skyline drift by")
    XCTAssertEqual(
      summary.preview?.imageURL?.absoluteString,
      "https://pbs.twimg.com/media/HCsD9p5XwAAANE6.jpg"
    )
  }

  func testTwitterStatusResponseParserExtractsPreviewFromFXPath() throws {
    let json = try jsonObject(
      from: """
        {
          "tweet": {
            "text": "rainy night drive",
            "author": {
              "name": "AlphaFox",
              "screen_name": "alphafox"
            },
            "media": {
              "photos": [
                {
                  "type": "photo",
                  "url": "https://pbs.twimg.com/media/example-photo.jpg?name=orig",
                  "width": 951,
                  "height": 419
                }
              ]
            }
          }
        }
        """
    )

    let summary = TwitterStatusResponseParser.mediaSummary(from: json)
    XCTAssertTrue(summary.hasResolvedStatus)
    XCTAssertFalse(summary.hasVideo)
    XCTAssertEqual(summary.preview?.title, "AlphaFox (@alphafox)")
    XCTAssertEqual(summary.preview?.bodyText, "rainy night drive")
    XCTAssertEqual(
      summary.preview?.imageURL?.absoluteString,
      "https://pbs.twimg.com/media/example-photo.jpg?name=orig"
    )
  }

  func testTwitterStatusResponseParserFindsNestedVideoURLs() throws {
    let json: [String: Any] = [
      "tweet": [
        "media": [
          "unexpected_shape": [
            [
              "nested": [
                "source": "https://video.twimg.com/ext_tw_video/20/pu/vid/1280x720/sample.mp4"
              ]
            ]
          ]
        ]
      ]
    ]

    let summary = TwitterStatusResponseParser.mediaSummary(from: json)

    XCTAssertTrue(summary.hasVideo)
    XCTAssertEqual(
      summary.candidateURLs.map(\.absoluteString),
      ["https://video.twimg.com/ext_tw_video/20/pu/vid/1280x720/sample.mp4"]
    )
  }

  func testTwitterRootMediaKeepsDistinctSignedURLsInOrder() {
    let first = "https://video.twimg.com/Clip.mp4?sig=Ab%2FC"
    let second = "https://video.twimg.com/clip.mp4?sig=Ab%2FC"
    let third = "https://video.twimg.com/Clip.mp4?sig=ab%2FC"
    let json: [String: Any] = [
      "media_extended": [first, second, first, third].map { ["type": "video", "url": $0] }
    ]

    let summary = TwitterStatusResponseParser.mediaSummary(from: json)

    XCTAssertTrue(summary.hasVideo)
    XCTAssertEqual(summary.candidateURLs.map(\.absoluteString), [first, second, third])
    XCTAssertNil(summary.preview?.imageURL)
  }

  func testQuotedVideoIsUsedOnlyWhenTheOuterPostHasNoMedia() {
    let clip = "https://video.twimg.com/clip.mp4"
    var tweet: [String: Any] = [
      "text": "watch the finish",
      "quote": ["media": ["videos": [["type": "video", "url": clip]]]]
    ]
    let textQuote = TwitterStatusResponseParser.mediaSummary(from: ["tweet": tweet])
    XCTAssertEqual(textQuote.candidateURLs.map(\.absoluteString), [clip])
    XCTAssertEqual(textQuote.preview?.bodyText, "watch the finish")
    tweet["media"] = ["photos": [["type": "photo", "url": "https://pbs.twimg.com/media/outer.jpg"]]]
    let photoQuote = TwitterStatusResponseParser.mediaSummary(from: ["tweet": tweet])
    XCTAssertFalse(photoQuote.hasVideo)
    XCTAssertTrue(photoQuote.candidateURLs.isEmpty)
  }

  func testContactAvatarInitialsPreferFirstAndLastWords() {
    XCTAssertEqual(
      LinkstrAvatarStyleResolver.contactInitials(for: "John Ronald Reuel Tolkien"),
      "JT"
    )
    XCTAssertEqual(
      LinkstrAvatarStyleResolver.contactInitials(for: "Ada Lovelace"),
      "AL"
    )
    XCTAssertEqual(
      LinkstrAvatarStyleResolver.contactInitials(for: "Madonna"),
      "MA"
    )
    XCTAssertEqual(
      LinkstrAvatarStyleResolver.contactInitials(for: "   "),
      "?"
    )
  }

  private func jsonObject(from raw: String) throws -> [String: Any] {
    let data = try XCTUnwrap(raw.data(using: .utf8))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }
}

@MainActor
final class PostDetailMenuTests: AppSessionTestCase {
  private struct MenuCase { let name, postID: String; let canDelete: Bool; let expectedMenus: Int }

  func testPostDetailOptionsMenuAppearsOnlyWhenActionsExist() async throws {
    let (session, container) = try makeSession()
    try session.identityService.createNewIdentity()
    session.refreshIdentityState()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    _ = try insertSessionFixture(
      in: container.mainContext, ownerPubkey: owner, createdByPubkey: owner, memberPubkeys: [owner], sessionID: "s"
    )
    for (id, url) in [("post-link", "https://example.org/watch/demo"), ("post-missing", nil as String?)] {
      container.mainContext.insert(
        try SessionMessageEntity(
          eventID: id, ownerPubkey: owner, conversationID: "s", rootID: id,
          kind: .root, senderPubkey: owner, url: url, note: "note", timestamp: .now, linkType: .generic
        ))
    }
    try container.mainContext.save()
    let cases = [
      MenuCase(name: "link_owner", postID: "post-link", canDelete: true, expectedMenus: 1),
      MenuCase(name: "link_other", postID: "post-link", canDelete: false, expectedMenus: 1),
      MenuCase(name: "missing_owner", postID: "post-missing", canDelete: true, expectedMenus: 1),
      MenuCase(name: "missing_other", postID: "post-missing", canDelete: false, expectedMenus: 0)
    ]
    for menuCase in cases {
      try await assertMenuButtons(menuCase, owner: owner, session: session, container: container)
    }
  }

  private func assertMenuButtons(
    _ menuCase: MenuCase, owner: String, session: AppSession, container: ModelContainer
  ) async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.windows.first { !$0.isHidden && $0.windowLevel == .normal }
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: PostDetailView(
        ownerPubkey: owner, sessionID: "s", postID: menuCase.postID,
        sender: menuCase.canDelete ? "you" : "alex", contacts: [:], back: {},
        canDelete: menuCase.canDelete, watchInsets: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0),
        isCovered: false, delete: {}
      ).environmentObject(session).modelContainer(container))
    window.rootViewController = host
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      window.windowScene = nil
      previousKey?.makeKeyAndVisible()
    }
    let deadline = Date().addingTimeInterval(5)
    while !(hasScrollView(in: host.view) && menuButtons(in: host.view).count == menuCase.expectedMenus),
      Date() < deadline
    { try? await Task.sleep(for: .milliseconds(20)) }
    let buttons = menuButtons(in: host.view)
    XCTAssertTrue(hasScrollView(in: host.view), menuCase.name)
    XCTAssertEqual(buttons.count, menuCase.expectedMenus, menuCase.name)
    for button in buttons {
      XCTAssertEqual(button.bounds.size.width, LinkstrTheme.minimumInteractiveDimension, accuracy: 0.5, menuCase.name)
      XCTAssertEqual(button.bounds.size.height, LinkstrTheme.minimumInteractiveDimension, accuracy: 0.5, menuCase.name)
    }
  }

  private func hasScrollView(in view: UIView) -> Bool {
    view is UIScrollView || view.subviews.contains(where: hasScrollView(in:))
  }

  private func menuButtons(in view: UIView) -> [UIButton] {
    let here: [UIButton] =
      (view as? UIButton).map { $0.interactions.contains { $0 is UIContextMenuInteraction } ? [$0] : [] } ?? []
    return here + view.subviews.flatMap(menuButtons(in:))
  }
}
