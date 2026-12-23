import Observation
import SwiftData
import UIKit
import XCTest

@testable import linkstr

@MainActor
final class MetadataLifetimeTests: AppSessionTestCase {
  func testRefreshNotifiesThumbnailViewWhenImageReplacesSameFile() async throws {
    let file = ManagedLocalFileScope.shared.thumbnailFileURL(for: UUID().uuidString, fileExtension: "png")
    defer {
      try? FileManager.default.removeItem(at: file)
      ThumbnailImageCache.shared.removeImage(at: file.path)
    }
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10))
    let oldImage = renderer.pngData { context in
      UIColor.blue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
    }
    let newImage = renderer.pngData { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
    }
    try oldImage.write(to: file, options: .atomic)
    let (session, container) = try makeSession(fetchLinkPreview: { _ in
      do { try newImage.write(to: file, options: .atomic) } catch { XCTFail("\(error)") }
      ThumbnailImageCache.shared.removeImage(at: file.path)
      return LinkPreviewData(title: "same title", thumbnailPath: file.path)
    })
    let owner = try signedInOwner(for: session)
    let post = try makePost("thumbnail", owner: owner, context: container.mainContext)
    try post.setMetadata(title: "same title", thumbnailURL: file.path)
    try container.mainContext.save()
    let previousTaskID = post.encryptedThumbnailURL
    let changed = expectation(description: "thumbnail view reloads")
    withObservationTracking {
      _ = post.encryptedThumbnailURL
    } onChange: {
      changed.fulfill()
    }

    let result = await session.refreshPostMetadata(post)

    XCTAssertEqual(result, .updated)
    XCTAssertNotEqual(post.encryptedThumbnailURL, previousTaskID)
    XCTAssertEqual(post.thumbnailURL, file.path)
    XCTAssertEqual(try Data(contentsOf: file), newImage)
    await fulfillment(of: [changed], timeout: 0.1)
  }

  func testInterruptedManualRefreshCannotApplyALatePreviewOrClearCurrentError() async throws {
    for deletesPost in [false, true] {
      var release: CheckedContinuation<LinkPreviewData?, Never>?
      let started = expectation(description: "manual preview started")
      let (session, container) = try makeSession(fetchLinkPreview: { _ in
        await withCheckedContinuation {
          release = $0; started.fulfill()
        }
      })
      let owner = try signedInOwner(for: session)
      let post = try makePost("manual", owner: owner, context: container.mainContext)
      try post.setMetadata(title: "saved preview", thumbnailURL: nil)
      try container.mainContext.save()
      let refresh = Task { await session.refreshPostMetadata(post) }
      await fulfillment(of: [started], timeout: asyncExpectationTimeoutSeconds)
      let storageID = post.storageID
      if deletesPost {
        container.mainContext.delete(post)
        try container.mainContext.save()
      } else {
        refresh.cancel()
      }
      session.composeError = "current screen error"
      release?.resume(returning: LinkPreviewData(title: "late preview", thumbnailPath: nil))
      let result = await refresh.value

      XCTAssertEqual(result, .interrupted)
      if deletesPost {
        XCTAssertNil(try session.messageStore.message(storageID: storageID))
      } else {
        XCTAssertEqual(post.metadataTitle, "saved preview")
      }
      XCTAssertEqual(session.composeError, "current screen error")
      XCTAssertNil(session.metadataRefreshRetryAfterByStorageID[storageID])
    }
  }

  func testResetStopsOldPreviewWorkerFromTakingOverTheNewQueue() async throws {
    var oldRelease: CheckedContinuation<LinkPreviewData?, Never>?
    var newRelease: CheckedContinuation<LinkPreviewData?, Never>?
    let oldStarted = expectation(description: "old preview started")
    let newStarted = expectation(description: "new preview started")
    let overtookNewRequest = expectation(description: "queued preview started before active preview finished")
    overtookNewRequest.isInverted = true
    var newIsWaiting = true
    let (session, container) = try makeSession(fetchLinkPreview: { url in
      switch url {
      case "old":
        return await withCheckedContinuation {
          oldRelease = $0; oldStarted.fulfill()
        }
      case "new":
        return await withCheckedContinuation {
          newRelease = $0; newStarted.fulfill()
        }
      default:
        if newIsWaiting { overtookNewRequest.fulfill() }
        return LinkPreviewData(title: "queued preview", thumbnailPath: nil)
      }
    })
    let owner = try signedInOwner(for: session)
    let posts = try ["old", "new", "queued"].map { try makePost($0, owner: owner, context: container.mainContext) }
    session.refreshMetadataForVisiblePostIfNeeded(posts[0])
    await fulfillment(of: [oldStarted], timeout: asyncExpectationTimeoutSeconds)
    session.resetRuntimeSessionState()
    session.refreshMetadataForVisiblePostIfNeeded(posts[1])
    session.refreshMetadataForVisiblePostIfNeeded(posts[2])
    await fulfillment(of: [newStarted], timeout: asyncExpectationTimeoutSeconds)
    oldRelease?.resume(returning: LinkPreviewData(title: "stale preview", thumbnailPath: nil))
    await fulfillment(of: [overtookNewRequest], timeout: 0.1)
    XCTAssertNil(posts[0].metadataTitle)
    XCTAssertEqual(session.activeMetadataRefreshStorageID, posts[1].storageID)
    XCTAssertEqual(session.enqueuedMetadataStorageIDs, Set(posts.dropFirst().map(\.storageID)))
    newIsWaiting = false
    newRelease?.resume(returning: LinkPreviewData(title: "new preview", thumbnailPath: nil))
    let deadline = Date(timeIntervalSinceNow: asyncExpectationTimeoutSeconds)
    while !session.enqueuedMetadataStorageIDs.isEmpty, Date() < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(posts[1].metadataTitle, "new preview")
    XCTAssertEqual(posts[2].metadataTitle, "queued preview")
    XCTAssertTrue(session.enqueuedMetadataStorageIDs.isEmpty)
  }

  private func signedInOwner(for session: AppSession) throws -> String {
    try session.identityService.createNewIdentity()
    return try XCTUnwrap(session.identityService.pubkeyHex)
  }

  private func makeSavedThumbnailFile() throws -> URL {
    let url = makeManagedThumbnailURL()
    try Data("thumb".utf8).write(to: url, options: .atomic)
    return url
  }

  private func makePost(
    _ id: String, owner: String, context: ModelContext, url: String? = nil,
    linkType: LinkType = .generic, title: String? = nil, thumbnailPath: String? = nil
  ) throws -> SessionMessageEntity {
    let post = try SessionMessageEntity(
      eventID: id, ownerPubkey: owner, conversationID: "session", rootID: id, kind: .root,
      senderPubkey: owner, url: url ?? id, note: nil, timestamp: .now, linkType: linkType,
      thumbnailURL: thumbnailPath, metadataTitle: title
    )
    context.insert(post)
    try context.save()
    return post
  }
}

extension MetadataLifetimeTests {
  func testVisibleMetadataRefreshUpgradesOutdatedProvidersAndSkipsUnchangedProviders() async throws {
    var requestedURLs: [String] = []
    let (session, container) = try makeSession(fetchLinkPreview: { url in
      requestedURLs.append(url)
      return LinkPreviewData(title: "Upgraded Creator", thumbnailPath: nil)
    })
    let owner = try signedInOwner(for: session)
    let thumbnail = try makeSavedThumbnailFile()
    let twitter = try makePost(
      "twitter", owner: owner, context: container.mainContext, linkType: .twitter,
      title: "Existing Tweet", thumbnailPath: thumbnail.path
    )
    let instagram = try makePost(
      "instagram", owner: owner, context: container.mainContext, linkType: .instagram,
      title: "Legacy IG", thumbnailPath: thumbnail.path
    )
    XCTAssertFalse(session.needsMetadataRefresh(twitter))
    XCTAssertTrue(session.needsMetadataRefresh(instagram))

    session.refreshMetadataForVisiblePostIfNeeded(twitter)
    session.refreshMetadataForVisiblePostIfNeeded(instagram)
    await session.metadataRefreshTask?.value

    XCTAssertEqual(requestedURLs, ["instagram"])
    XCTAssertNil(twitter.metadataPreviewVersion)
    XCTAssertEqual(instagram.metadataTitle, "Upgraded Creator")
    XCTAssertEqual(instagram.metadataPreviewVersion, 2)
    XCTAssertFalse(session.needsMetadataRefresh(instagram))

    session.refreshMetadataForVisiblePostIfNeeded(instagram)
    await session.metadataRefreshTask?.value
    XCTAssertEqual(requestedURLs, ["instagram"])
  }

  func testVisibleMetadataUpgradeStampsVersionForUnchangedGenericFallbackTitle() async throws {
    var requestCount = 0
    let (session, container) = try makeSession(fetchLinkPreview: { _ in
      requestCount += 1
      return LinkPreviewData(title: "My Playlist - YouTube", thumbnailPath: nil)
    })
    let owner = try signedInOwner(for: session)
    let thumbnail = try makeSavedThumbnailFile()
    let post = try makePost(
      "youtube-playlist", owner: owner, context: container.mainContext,
      url: "https://www.youtube.com/playlist?list=PLabc_X-2", linkType: .youtube,
      title: "My Playlist - YouTube", thumbnailPath: thumbnail.path
    )

    session.refreshMetadataForVisiblePostIfNeeded(post)
    await session.metadataRefreshTask?.value

    XCTAssertEqual(requestCount, 1)
    XCTAssertEqual(post.metadataTitle, "My Playlist - YouTube")
    XCTAssertEqual(post.thumbnailURL, thumbnail.path)
    XCTAssertEqual(post.metadataPreviewVersion, 2)
    XCTAssertFalse(session.needsMetadataRefresh(post))
    XCTAssertFalse(container.mainContext.hasChanges)
    XCTAssertNil(session.metadataRefreshRetryAfterByStorageID[post.storageID])

    session.refreshMetadataForVisiblePostIfNeeded(post)
    await session.metadataRefreshTask?.value
    XCTAssertEqual(requestCount, 1)
  }

  func testVisibleMetadataUpgradeDoesNotStampVersionOnNilOrEmptyPreview() async throws {
    let responses: [LinkPreviewData?] = [
      nil,
      LinkPreviewData(title: "   ", thumbnailPath: nil),
      LinkPreviewData(title: "Recovered Creator", thumbnailPath: nil)
    ]
    var requestCount = 0
    let (session, container) = try makeSession(
      metadataRefreshRetryInterval: 60,
      fetchLinkPreview: { _ in
        defer { requestCount += 1 }
        return responses[requestCount]
      }
    )
    let owner = try signedInOwner(for: session)
    let thumbnail = try makeSavedThumbnailFile()
    let post = try makePost(
      "tiktok-offline", owner: owner, context: container.mainContext, linkType: .tiktok,
      title: "Old Title", thumbnailPath: thumbnail.path
    )

    session.refreshMetadataForVisiblePostIfNeeded(post)
    await session.metadataRefreshTask?.value
    XCTAssertEqual(requestCount, 1)
    XCTAssertNil(post.metadataPreviewVersion)
    XCTAssertEqual(post.metadataTitle, "Old Title")
    XCTAssertGreaterThan(try XCTUnwrap(session.metadataRefreshRetryAfterByStorageID[post.storageID]), .now)

    session.refreshMetadataForVisiblePostIfNeeded(post)
    await session.metadataRefreshTask?.value
    XCTAssertEqual(requestCount, 1)

    let emptyResult = try await session.refreshMetadata(for: post)
    XCTAssertEqual(emptyResult, .unavailable)
    XCTAssertEqual(requestCount, 2)
    XCTAssertNil(post.metadataPreviewVersion)
    XCTAssertEqual(post.metadataTitle, "Old Title")

    session.metadataRefreshRetryAfterByStorageID[post.storageID] = .distantPast
    session.refreshMetadataForVisiblePostIfNeeded(post)
    await session.metadataRefreshTask?.value
    XCTAssertEqual(requestCount, 3)
    XCTAssertEqual(post.metadataTitle, "Recovered Creator")
    XCTAssertEqual(post.metadataPreviewVersion, 2)
    XCTAssertNil(session.metadataRefreshRetryAfterByStorageID[post.storageID])
  }

  func testMetadataRefreshRejectsBareProviderPlaceholderTitles() async throws {
    let junkByURL = [
      "https://www.instagram.com/reel/abc/": "Instagram",
      "https://www.youtube.com/watch?v=aqz-KE-bpKQ": "- YouTube",
      "https://x.com/jack/status/20": "X"
    ]
    let (session, container) = try makeSession(
      metadataRefreshRetryInterval: 60,
      fetchLinkPreview: { LinkPreviewData(title: junkByURL[$0], thumbnailPath: nil) }
    )
    let owner = try signedInOwner(for: session)
    let thumbnail = try makeSavedThumbnailFile()

    func check(
      _ id: String, _ url: String, _ linkType: LinkType, _ existing: String, force: Bool = false
    ) async throws {
      let post = try makePost(
        id, owner: owner, context: container.mainContext, url: url,
        linkType: linkType, title: existing, thumbnailPath: thumbnail.path
      )
      let result = try await session.refreshMetadata(for: post, force: force)
      XCTAssertEqual(result, .unavailable, id)
      XCTAssertEqual(post.metadataTitle, existing, id)
      XCTAssertNil(post.metadataPreviewVersion, id)
      if !force {
        XCTAssertGreaterThan(try XCTUnwrap(session.metadataRefreshRetryAfterByStorageID[post.storageID]), .now, id)
      }
    }
    try await check("ig", "https://www.instagram.com/reel/abc/", .instagram, "maya")
    try await check("yt", "https://www.youtube.com/watch?v=aqz-KE-bpKQ", .youtube, "Big Buck Bunny")
    try await check("x", "https://x.com/jack/status/20", .twitter, "jack (@jack)", force: true)
  }

  func testVisibleMetadataUpgradeReplacesTitleAndPreservesUsableTitleOnThumbnailOnlyUpgrade() async throws {
    let replacementThumb = try makeSavedThumbnailFile()
    let tikTokURL = "https://www.tiktok.com/@muse/video/7596114833477537054"
    let (session, container) = try makeSession(
      metadataRefreshRetryInterval: 60,
      fetchLinkPreview: {
        $0 == tikTokURL
          ? LinkPreviewData(title: "Muse", thumbnailPath: nil)
          : LinkPreviewData(title: nil, thumbnailPath: replacementThumb.path)
      }
    )
    let owner = try signedInOwner(for: session)
    let existingThumb = try makeSavedThumbnailFile()
    let replaced = try makePost(
      "replace", owner: owner, context: container.mainContext, url: tikTokURL, linkType: .tiktok,
      title: "Watch the full video now!", thumbnailPath: existingThumb.path
    )
    let preserved = try makePost(
      "preserve", owner: owner, context: container.mainContext, url: "https://www.instagram.com/reel/good/",
      linkType: .instagram, title: "maya", thumbnailPath: existingThumb.path
    )
    let clearedJunk = try makePost(
      "clear-junk", owner: owner, context: container.mainContext, url: "https://www.instagram.com/reel/junk/",
      linkType: .instagram, title: "Instagram", thumbnailPath: existingThumb.path
    )

    for post in [replaced, preserved, clearedJunk] { session.refreshMetadataForVisiblePostIfNeeded(post) }
    await session.metadataRefreshTask?.value

    XCTAssertEqual(replaced.metadataTitle, "Muse")
    XCTAssertEqual(replaced.thumbnailURL, existingThumb.path)
    XCTAssertEqual(replaced.metadataPreviewVersion, 2)
    XCTAssertFalse(session.needsMetadataRefresh(replaced))

    XCTAssertEqual(preserved.metadataTitle, "maya")
    XCTAssertEqual(preserved.thumbnailURL, replacementThumb.path)
    XCTAssertEqual(preserved.metadataPreviewVersion, 2)
    XCTAssertFalse(session.needsMetadataRefresh(preserved))

    XCTAssertNil(clearedJunk.metadataTitle)
    XCTAssertEqual(clearedJunk.thumbnailURL, replacementThumb.path)
    XCTAssertEqual(clearedJunk.metadataPreviewVersion, 2)
    XCTAssertTrue(session.needsMetadataRefresh(clearedJunk))
    XCTAssertGreaterThan(try XCTUnwrap(session.metadataRefreshRetryAfterByStorageID[clearedJunk.storageID]), .now)
  }
}

final class LinkMetadataRefreshPolicyTests: XCTestCase {
  func testPreviewVersioningRefreshesOnlyUpgradedProvidersUntilStamped() {
    XCTAssertEqual(LinkMetadataRefreshPolicy.baselinePreviewVersion, 1)
    func needsRefresh(_ linkType: LinkType, version: Int?) -> Bool {
      LinkMetadataRefreshPolicy.needsRefresh(
        linkType: linkType, title: "Title", thumbnailPath: "/tmp/thumb.png",
        previewVersion: version, fileExists: { _ in true }
      )
    }

    for linkType: LinkType in [.twitter, .rumble, .telegram, .facebook, .generic] {
      XCTAssertEqual(LinkMetadataRefreshPolicy.currentPreviewVersion(for: linkType), 1, linkType.rawValue)
      for version: Int? in [nil, 1] {
        XCTAssertFalse(needsRefresh(linkType, version: version), "\(linkType.rawValue) v\(String(describing: version))")
      }
    }

    for linkType: LinkType in [.tiktok, .youtube, .instagram] {
      XCTAssertEqual(LinkMetadataRefreshPolicy.currentPreviewVersion(for: linkType), 2, linkType.rawValue)
      for outdated: Int? in [nil, 1] {
        let label = "\(linkType.rawValue) v\(String(describing: outdated))"
        XCTAssertTrue(needsRefresh(linkType, version: outdated), label)
      }
      XCTAssertFalse(needsRefresh(linkType, version: 2), "\(linkType.rawValue) v2")
    }
  }

  func testMissingTitleOrThumbnailPolicyCases() {
    func needsRefresh(
      _ linkType: LinkType, title: String? = "Title", path: String? = "/t.png",
      version: Int? = nil, exists: Bool = true
    ) -> Bool {
      LinkMetadataRefreshPolicy.needsRefresh(
        linkType: linkType, title: title, thumbnailPath: path,
        previewVersion: version, fileExists: { _ in exists }
      )
    }
    XCTAssertTrue(needsRefresh(.generic, title: "   "))
    XCTAssertTrue(needsRefresh(.tiktok, path: nil, version: 2, exists: false))
    XCTAssertTrue(needsRefresh(.twitter, path: nil, exists: false))
    XCTAssertFalse(needsRefresh(.generic, path: nil, exists: false))
    XCTAssertTrue(needsRefresh(.instagram, version: 2, exists: false))
    XCTAssertFalse(needsRefresh(.twitter))
  }
}
