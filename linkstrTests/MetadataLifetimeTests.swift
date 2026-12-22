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
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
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
      try session.identityService.createNewIdentity()
      let owner = try XCTUnwrap(session.identityService.pubkeyHex)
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
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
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

  private func makeSavedThumbnailFile() throws -> URL {
    let url = makeManagedThumbnailURL()
    try Data("thumb".utf8).write(to: url, options: .atomic)
    return url
  }

  private func makePost(
    _ id: String,
    owner: String,
    context: ModelContext,
    linkType: LinkType = .generic,
    title: String? = nil,
    thumbnailPath: String? = nil,
    previewVersion: Int? = nil
  ) throws -> SessionMessageEntity {
    let post = try SessionMessageEntity(
      eventID: id, ownerPubkey: owner, conversationID: "session", rootID: id, kind: .root,
      senderPubkey: owner, url: id, note: nil, timestamp: .now, linkType: linkType,
      thumbnailURL: thumbnailPath, metadataTitle: title, metadataPreviewVersion: previewVersion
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
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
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

  func testVisibleMetadataUpgradeStampsVersionAndSavesWhenPreviewIsUnchanged() async throws {
    var requestCount = 0
    let (session, container) = try makeSession(fetchLinkPreview: { _ in
      requestCount += 1
      return LinkPreviewData(title: "Same Title", thumbnailPath: nil)
    })
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let thumbnail = try makeSavedThumbnailFile()
    let post = try makePost(
      "youtube-same", owner: owner, context: container.mainContext, linkType: .youtube,
      title: "Same Title", thumbnailPath: thumbnail.path
    )

    session.refreshMetadataForVisiblePostIfNeeded(post)
    await session.metadataRefreshTask?.value

    XCTAssertEqual(requestCount, 1)
    XCTAssertEqual(post.metadataTitle, "Same Title")
    XCTAssertEqual(post.thumbnailURL, thumbnail.path)
    XCTAssertEqual(post.metadataPreviewVersion, 2)
    XCTAssertFalse(container.mainContext.hasChanges)
    XCTAssertNil(session.metadataRefreshRetryAfterByStorageID[post.storageID])

    session.refreshMetadataForVisiblePostIfNeeded(post)
    await session.metadataRefreshTask?.value
    XCTAssertEqual(requestCount, 1)
  }

  func testVisibleMetadataUpgradeDoesNotStampVersionOnNilOrEmptyPreview() async throws {
    var requestCount = 0
    let (session, container) = try makeSession(
      metadataRefreshRetryInterval: 60,
      fetchLinkPreview: { _ in
        requestCount += 1
        switch requestCount {
        case 1: return nil
        case 2: return LinkPreviewData(title: "   ", thumbnailPath: nil)
        default: return LinkPreviewData(title: "Recovered Creator", thumbnailPath: nil)
        }
      }
    )
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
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

  func testVisibleMetadataUpgradeReplacesOrClearsStaleBadTitle() async throws {
    let replacementThumb = try makeSavedThumbnailFile()
    let (session, container) = try makeSession(fetchLinkPreview: { url in
      url == "replace"
        ? LinkPreviewData(title: "Real Creator", thumbnailPath: nil)
        : LinkPreviewData(title: nil, thumbnailPath: replacementThumb.path)
    })
    try session.identityService.createNewIdentity()
    let owner = try XCTUnwrap(session.identityService.pubkeyHex)
    let existingThumb = try makeSavedThumbnailFile()
    let replaced = try makePost(
      "replace", owner: owner, context: container.mainContext, linkType: .tiktok,
      title: "Watch the full video now!", thumbnailPath: existingThumb.path
    )
    let cleared = try makePost(
      "clear", owner: owner, context: container.mainContext, linkType: .tiktok,
      title: "Watch the full video now!", thumbnailPath: existingThumb.path
    )

    session.refreshMetadataForVisiblePostIfNeeded(replaced)
    session.refreshMetadataForVisiblePostIfNeeded(cleared)
    await session.metadataRefreshTask?.value

    XCTAssertEqual(replaced.metadataTitle, "Real Creator")
    XCTAssertEqual(replaced.metadataPreviewVersion, 2)
    XCTAssertNil(cleared.metadataTitle)
    XCTAssertEqual(cleared.thumbnailURL, replacementThumb.path)
    XCTAssertEqual(cleared.metadataPreviewVersion, 2)
  }
}

final class LinkMetadataRefreshPolicyTests: XCTestCase {
  func testPreviewVersioningRefreshesOnlyUpgradedProvidersUntilStamped() {
    XCTAssertEqual(LinkMetadataRefreshPolicy.baselinePreviewVersion, 1)

    let unchangedProviders: [LinkType] = [.twitter, .rumble, .telegram, .facebook, .generic]
    for linkType in unchangedProviders {
      XCTAssertEqual(LinkMetadataRefreshPolicy.currentPreviewVersion(for: linkType), 1, linkType.rawValue)
      for version: Int? in [nil, 1] {
        XCTAssertFalse(
          LinkMetadataRefreshPolicy.needsRefresh(
            linkType: linkType, title: "Title", thumbnailPath: "/tmp/thumb.png",
            previewVersion: version, fileExists: { _ in true }
          ),
          "\(linkType.rawValue) v\(String(describing: version))"
        )
      }
    }

    let upgradedProviders: [LinkType] = [.tiktok, .youtube, .instagram]
    for linkType in upgradedProviders {
      XCTAssertEqual(LinkMetadataRefreshPolicy.currentPreviewVersion(for: linkType), 2, linkType.rawValue)
      for outdated: Int? in [nil, 1] {
        XCTAssertTrue(
          LinkMetadataRefreshPolicy.needsRefresh(
            linkType: linkType, title: "Title", thumbnailPath: "/tmp/thumb.png",
            previewVersion: outdated, fileExists: { _ in true }
          ),
          "\(linkType.rawValue) v\(String(describing: outdated))"
        )
      }
      XCTAssertFalse(
        LinkMetadataRefreshPolicy.needsRefresh(
          linkType: linkType, title: "Title", thumbnailPath: "/tmp/thumb.png",
          previewVersion: 2, fileExists: { _ in true }
        ),
        "\(linkType.rawValue) v2"
      )
    }
  }

  private struct PolicyCase {
    let label: String
    let linkType: LinkType
    let title: String?
    let path: String?
    let version: Int?
    let exists: Bool
    let expected: Bool
  }

  func testMissingTitleOrThumbnailPolicyCases() {
    let cases: [PolicyCase] = [
      PolicyCase(
        label: "missing title refreshes", linkType: .generic, title: "   ",
        path: "/tmp/thumb.png", version: nil, exists: true, expected: true
      ),
      PolicyCase(
        label: "tiktok missing thumbnail refreshes lazily", linkType: .tiktok, title: "creator",
        path: nil, version: 2, exists: false, expected: true
      ),
      PolicyCase(
        label: "twitter missing thumbnail refreshes lazily", linkType: .twitter, title: "frankie",
        path: nil, version: nil, exists: false, expected: true
      ),
      PolicyCase(
        label: "generic missing thumbnail skips refresh", linkType: .generic, title: "Example title",
        path: nil, version: nil, exists: false, expected: false
      ),
      PolicyCase(
        label: "missing file on disk refreshes lazily", linkType: .instagram, title: "Example title",
        path: "/tmp/thumb.png", version: 2, exists: false, expected: true
      ),
      PolicyCase(
        label: "complete current preview skips refresh", linkType: .twitter, title: "AlphaFox",
        path: "/tmp/thumb.png", version: nil, exists: true, expected: false
      )
    ]

    for testCase in cases {
      XCTAssertEqual(
        LinkMetadataRefreshPolicy.needsRefresh(
          linkType: testCase.linkType, title: testCase.title, thumbnailPath: testCase.path,
          previewVersion: testCase.version, fileExists: { _ in testCase.exists }
        ),
        testCase.expected,
        testCase.label
      )
    }
  }
}
