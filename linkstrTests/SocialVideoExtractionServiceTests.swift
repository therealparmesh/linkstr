import XCTest

@testable import linkstr

final class SocialVideoExtractionServiceTests: XCTestCase {
  func testLocalCachingRejectsUnreadableMediaWithoutDeletingUnmanagedFiles() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
    let contents = Data("damaged-video".utf8)
    try contents.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    let media = PlayableMedia(playbackURL: file, headers: [:], isLocalFile: true)
    let result = await SocialVideoExtractionService.shared.cachePlayableMediaLocally(media)

    XCTAssertNil(result)
    XCTAssertEqual(try Data(contentsOf: file), contents)
  }

  func testFallbackAcceptsNewMediaDomainsButRejectsUnsafeDestinations() throws {
    let first = "https://new-edge.example.org:8443/clip.mp4?signature=a%2Fb%3D"
    let second = "https://new-edge.example.org:8443/clip.mp4?signature=A%2Fb%3D"
    let html = [first, first, "https://localhost/clip.mp4", second].joined(separator: " ")
    XCTAssertEqual(SocialVideoExtractionService.fallbackMediaURLs(in: html).map(\.absoluteString), [first, second])
    for raw in [
      "http://video.xx.fbcdn.net/video.mp4", "https://user@cdn.example.org/video.mp4",
      "file:///private/video.mp4",
      "https://127.0.0.1/video.mp4", "https://[::1]/video.mp4", "https://192.168.1.1/video.mp4",
      "https://localhost/video.mp4", "https://cdn.localhost./video.mp4", "https://device.local/video.mp4",
      "https://router.home.arpa/video.mp4"
    ] {
      XCTAssertFalse(WebNavigationGuard.allowsMedia(try XCTUnwrap(URL(string: raw))), raw)
    }
  }

  func testMediaHeadersOmitPrivateLinkDetailsWithoutChangingSignedPlaybackURL() throws {
    let source = try XCTUnwrap(URL(string: "https://example.com:9443/private%2Fpost?share=secret#note"))
    let clip = try XCTUnwrap(URL(string: "https://cdn.example.com/file.mp4?signature=abc"))
    let localClip = try XCTUnwrap(URL(string: "https://example.com:9443/file.mp4"))
    let otherPort = try XCTUnwrap(URL(string: "https://example.com/file.mp4"))
    let result = SocialVideoExtractionService.shared.resolvePlayableMedia(
      from: [clip, localClip, otherPort], sourceURL: source, userAgent: "test", cookies: []
    )
    guard case .ready(let candidates) = result else { return XCTFail("Expected a playable clip") }
    let media = try XCTUnwrap(candidates.first)
    XCTAssertEqual(media.playbackURL, clip)
    XCTAssertEqual(
      candidates.compactMap { $0.headers["Referer"] },
      ["https://example.com:9443/", "https://example.com:9443/private%2Fpost", "https://example.com:9443/"]
    )
    XCTAssertEqual(media.headers["Origin"], "https://example.com:9443")
  }

  func testGenericMediaDoesNotUseProviderIdentityRules() throws {
    let sourceURL = try XCTUnwrap(URL(string: "https://example.com/video/12345678"))
    let candidateURL = try XCTUnwrap(
      URL(string: "https://cdn.example.com/video/87654321/stream.mp4")
    )

    let result = SocialVideoExtractionService.shared.resolvePlayableMedia(
      from: [candidateURL],
      sourceURL: sourceURL,
      userAgent: "test",
      cookies: []
    )

    guard case .ready(let media) = result else {
      return XCTFail("Expected generic media to remain provider-independent")
    }
    XCTAssertEqual(media.map(\.playbackURL), [candidateURL])
  }

  func testDirectMediaURLsResolveWithoutPageScraping() async throws {
    for fileName in ["sample.mp4", "master.m3u8", "Logo-design.mov?Sig=aInitX"] {
      let url = try XCTUnwrap(URL(string: "https://cdn.example.com/videos/\(fileName)"))
      let state = await SocialVideoExtractionService.shared.extractPlayableMedia(from: url)

      guard case .ready(let media) = state else {
        XCTFail("Expected direct media to resolve: \(fileName)")
        continue
      }
      XCTAssertEqual(media.map(\.playbackURL), [url], fileName)
      XCTAssertFalse(try XCTUnwrap(media.first).isLocalFile, fileName)
    }
  }

  func testSignedVideoSurvivesRankingAlongsideIncidentalPageAssets() throws {
    let service = SocialVideoExtractionService.shared
    let clip = try XCTUnwrap(URL(string: "https://cdn.example.org/clip.mp4?sig=aInItX%2B&token=iCOn8Z#poster"))
    let logo = try XCTUnwrap(URL(string: "https://video.xx.fbcdn.net/Logo-design.mp4"))
    let segment = try XCTUnwrap(URL(string: "https://video.xx.fbcdn.net/init.mp4"))
    for (post, posterPath) in [
      ("https://www.instagram.com/p/Requested/", "poster.mp4"),
      ("https://www.facebook.com/reel/123456789/", "clip.mp4?type=thumbnail")
    ] {
      let page = try XCTUnwrap(URL(string: post))
      let poster = try XCTUnwrap(URL(string: "https://video.xx.fbcdn.net/\(posterPath)"))
      let ranked = service.rankCandidates([poster, clip, segment, logo], sourceURL: page)
      let result = service.resolvePlayableMedia(from: ranked, sourceURL: page, userAgent: "test", cookies: [])
      guard case .ready(let candidates) = result else { return XCTFail("Expected the signed clip for \(post)") }
      XCTAssertEqual(candidates.map(\.playbackURL), [clip], post)
    }
  }

  func testYouTubeHumanTimestampBecomesSeconds() {
    let strategy = URLClassifier.mediaStrategy(
      for: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=1h2m3s"
    )
    guard case .embedOnly(let embedURL) = strategy else {
      return XCTFail("Expected a YouTube embed")
    }
    XCTAssertEqual(
      embedURL.absoluteString,
      "https://www.youtube.com/embed/dQw4w9WgXcQ?playsinline=1&rel=0&start=3723"
    )
  }

  func testDedicatedEmbedURLsRejectOrdinaryProviderPages() {
    let facebookEmbedURL = URL(
      string:
        "https://www.facebook.com/plugins/post.php"
        + "?href=https%3A%2F%2Fwww.facebook.com%2Freel%2F123456789012345%2F"
    )!

    XCTAssertTrue(
      URLClassifier.isDedicatedEmbedURL(
        URL(string: "https://www.tiktok.com/player/v1/7596114833477537054")!
      )
    )
    XCTAssertTrue(
      URLClassifier.isDedicatedEmbedURL(
        URL(string: "https://www.instagram.com/reel/C7x5mYfP0R1/embed")!
      )
    )
    XCTAssertTrue(URLClassifier.isDedicatedEmbedURL(facebookEmbedURL))
    XCTAssertEqual(
      URLClassifier.mediaStrategy(for: facebookEmbedURL),
      .embedOnly(embedURL: facebookEmbedURL)
    )
    XCTAssertFalse(
      URLClassifier.isDedicatedEmbedURL(
        URL(string: "https://www.tiktok.com/@acct/video/7596114833477537054")!
      )
    )
    XCTAssertFalse(
      URLClassifier.isDedicatedEmbedURL(
        URL(string: "https://rumble.com/v5h7abc-sample-title.html")!
      )
    )
  }

  func testMediaPresentationGeometryUsesOnlyValidReportedSizes() {
    XCTAssertEqual(
      MediaPresentationGeometry.aspectRatio(for: CGSize(width: 1_080, height: 1_920)) ?? 0,
      CGFloat(9.0 / 16.0),
      accuracy: 0.0001
    )
    XCTAssertEqual(
      MediaPresentationGeometry.aspectRatio(for: CGSize(width: 1_920, height: 1_080)) ?? 0,
      CGFloat(16.0 / 9.0),
      accuracy: 0.0001
    )
    XCTAssertNil(MediaPresentationGeometry.aspectRatio(for: .zero))
  }

  func testFacebookOpaqueShareTokensAreNotGuessedAsCanonicalIDs() async {
    for sourceURL in [
      URL(string: "https://www.facebook.com/share/v/1AnBCzUqak/")!,
      URL(string: "https://www.facebook.com/share/r/1AnBCzUqak/")!
    ] {
      let fallback = await URLCanonicalizationService.shared.fallbackCanonicalFacebookURL(
        from: sourceURL
      )
      XCTAssertNil(fallback)
    }
  }
}

extension SocialVideoExtractionServiceTests {
  func testInstagramPageVideoExtractionIncludesCarouselAndRejectsRelatedPosts() {
    let html = """
      <script type="application/json">
      {
        "items": [
          {
            "code": "requestedPost",
            "if_not_gated_logged_out": {
              "code": "requestedPost",
              "carousel_media": [
                {
                  "image_versions2": {"candidates": []}
                },
                {
                  "video_versions": [
                    {"url": "https://scontent.cdninstagram.com/video/requested.mp4"}
                  ]
                }
              ]
            }
          },
          {
            "code": "relatedPost",
            "video_versions": [
              {"url": "https://scontent.cdninstagram.com/video/related.mp4"}
            ]
          }
        ]
      }
      </script>
      """

    let urls = SocialVideoExtractionService.extractInstagramPageVideoURLs(
      fromHTML: html,
      expectedPostID: "requestedPost"
    )

    XCTAssertEqual(
      urls.map(\.absoluteString),
      ["https://scontent.cdninstagram.com/video/requested.mp4"]
    )
  }

  func testTikTokExtractionLooksUpQueryOnlyIDsWithoutReplacingPostPathsOrShortLinks() throws {
    let id = "7432443124988906782"
    for key in ["aweme_id", "item_id", "group_id", "video_id"] {
      let source = try XCTUnwrap(URL(string: "https://m.tiktok.com/?utm_source=copy&\(key)=\(id)"))
      let page = try XCTUnwrap(SocialVideoExtractionService.tikTokExtractionPage(for: source))
      XCTAssertEqual(page.url.absoluteString, "https://www.tiktok.com/@_/video/\(id)")
      XCTAssertEqual(page.id, id)
    }

    for path in ["@acct/video/\(id)", "player/v1/\(id)"] {
      let source = try XCTUnwrap(URL(string: "https://www.tiktok.com/\(path)?item_id=123456789"))
      let page = try XCTUnwrap(SocialVideoExtractionService.tikTokExtractionPage(for: source))
      XCTAssertEqual(page.url, source)
      XCTAssertEqual(page.id, id)
    }
    let short = try XCTUnwrap(URL(string: "https://vm.tiktok.com/Zabc/?item_id=\(id)"))
    XCTAssertEqual(SocialVideoExtractionService.tikTokExtractionPage(for: short)?.url, short)
    let photo = try XCTUnwrap(URL(string: "https://www.tiktok.com/@acct/photo/\(id)?item_id=123456789"))
    XCTAssertNil(SocialVideoExtractionService.tikTokExtractionPage(for: photo))
  }

  func testTikTokPageVideoExtractionUsesTheVerifiedPostContainer() {
    let html = """
      <script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">
      {
        "__DEFAULT_SCOPE__": {
          "webapp.reflow.video.detail": {
            "itemInfo": {
              "itemStruct": {
                "id": "123456789",
                "video": {
                  "playAddr": "https://v16.tiktok.com/video/tos/requested.mp4?sig=Ab%2FC",
                  "downloadAddr": "https://v16.tiktok.com/video/tos/requested.mp4?sig=ab%2FC"
                }
              }
            }
          }
        },
        "related": {
          "id": "987654321",
          "video": {
            "id": "987654321",
            "playAddr": "https://v16.tiktok.com/video/tos/related.mp4"
          }
        }
      }
      </script>
      """

    let summary = SocialVideoExtractionService.extractTikTokPageMediaSummary(
      fromHTML: html + html,
      expectedVideoID: "123456789"
    )

    XCTAssertEqual(
      summary.videoURLs.map(\.absoluteString),
      [
        "https://v16.tiktok.com/video/tos/requested.mp4?sig=Ab%2FC",
        "https://v16.tiktok.com/video/tos/requested.mp4?sig=ab%2FC"
      ]
    )
    XCTAssertFalse(summary.confirmsNoVideo)
  }

  func testTikTokPageMediaSummaryRecognizesVerifiedImagePost() {
    let html = """
      <script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">
      {
        "__DEFAULT_SCOPE__": {
          "webapp.reflow.video.detail": {
            "itemInfo": {
              "itemStruct": {
                "id": "123456789",
                "video": {
                  "playAddr": "",
                  "downloadAddr": ""
                },
                "imagePost": {
                  "images": [{"imageURL": {"urlList": ["https://p16.tiktokcdn.com/photo.jpeg"]}}]
                }
              }
            }
          }
        },
        "related": {
          "id": "987654321",
          "video": {
            "playAddr": "https://v16.tiktok.com/video/tos/related.mp4"
          }
        }
      }
      </script>
      """

    let summary = SocialVideoExtractionService.extractTikTokPageMediaSummary(
      fromHTML: html,
      expectedVideoID: "123456789"
    )

    XCTAssertTrue(summary.videoURLs.isEmpty)
    XCTAssertTrue(summary.confirmsNoVideo)
  }

  func testFacebookPageVideoExtractionVerifiesKnownPostIdentity() throws {
    let sourceURL = try XCTUnwrap(
      URL(string: "https://www.facebook.com/reel/123456789012345/")
    )
    let videoURL = "https://video.xx.fbcdn.net/video/requested.mp4"
    let matchingHTML = """
      <meta property="og:url" content="https://www.facebook.com/reel/123456789012345/">
      <meta property="og:video" content="\(videoURL)">
      """
    let unrelatedHTML = """
      <meta property="og:url" content="https://www.facebook.com/reel/999999999999999/">
      <meta property="og:video" content="https://video.xx.fbcdn.net/video/related.mp4">
      """
    XCTAssertEqual(
      SocialVideoExtractionService.extractFacebookPageVideoURLs(
        fromHTML: matchingHTML,
        pageURL: sourceURL,
        sourceURL: sourceURL
      ).map(\.absoluteString),
      [videoURL]
    )
    XCTAssertEqual(
      SocialVideoExtractionService.extractFacebookPageVideoURLs(
        fromHTML: matchingHTML + #"<meta property="og:video" content="Clip.mp4?Sig=Ab%2FC&amp;k=One">"#,
        pageURL: try XCTUnwrap(URL(string: "https://m.facebook.com/watch/?v=555555555555555")),
        sourceURL: sourceURL
      ).map(\.absoluteString),
      [videoURL, "https://m.facebook.com/watch/Clip.mp4?Sig=Ab%2FC&k=One"]
    )
    XCTAssertEqual(
      SocialVideoExtractionService.extractFacebookPageVideoURLs(
        fromHTML: matchingHTML,
        pageURL: sourceURL,
        sourceURL: try XCTUnwrap(
          URL(string: "https://www.facebook.com/share/v/1EscaUGs3R/")
        )
      ).map(\.absoluteString),
      [videoURL]
    )
    XCTAssertTrue(
      SocialVideoExtractionService.extractFacebookPageVideoURLs(
        fromHTML: unrelatedHTML,
        pageURL: try XCTUnwrap(
          URL(string: "https://www.facebook.com/reel/999999999999999/")
        ),
        sourceURL: sourceURL
      ).isEmpty
    )
  }
}
