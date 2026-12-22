import XCTest

@testable import linkstr

final class URLClassifierTests: XCTestCase {
  func testRepresentativeURLClassificationAndMediaStrategies() {
    for expectation in MediaURLFixtures.representativeStrategyExpectations {
      assertURLClassificationAndStrategy(expectation)
    }
  }

  func testAliasAndShareURLMediaStrategies() {
    for expectation in MediaURLFixtures.aliasAndShareStrategyExpectations {
      assertURLClassificationAndStrategy(expectation)
    }
  }

  func testYouTubeStartTimeOutsideTheIntegerRangeIsIgnored() {
    let strategy = URLClassifier.mediaStrategy(for: "https://youtu.be/aqz-KE-bpKQ?t=9223372036854775808s")
    XCTAssertEqual(strategy, URLClassifier.mediaStrategy(for: "https://youtu.be/aqz-KE-bpKQ"))
  }

  func testClassifyRejectsLookalikeDomains() {
    XCTAssertEqual(URLClassifier.classify("https://notfacebook.com/reel/123456"), .generic)
    XCTAssertEqual(
      URLClassifier.classify("https://instagram.com.evil.com/reel/C7x5mYfP0R1/"), .generic)
    XCTAssertNil(
      SocialURLHeuristics.instagramCanonicalURL(
        for: URL(string: "https://instagram.com.evil.com/reel/C7x5mYfP0R1/")!
      )
    )
    XCTAssertEqual(
      URLClassifier.classify("https://reallytiktok.com/video/7596114833477537054"), .generic)
    XCTAssertEqual(URLClassifier.classify("https://twitter.com.evil.org/jack/status/20"), .generic)
    XCTAssertFalse(SocialURLHeuristics.isTwitterStatusURL(URL(string: "https://example.org/status/20")!))
  }

  func testFacebookVideoUsesLocalPlaybackWithMobileWebFallback() {
    let sourceURL = URL(
      string: "https://www.facebook.com/some.page/videos/123456789012345/"
    )!
    let strategy = URLClassifier.mediaStrategy(for: sourceURL)
    guard case .extractionPreferred(let embedURL) = strategy else {
      return XCTFail("Expected local playback for a Facebook video post")
    }

    XCTAssertEqual(
      embedURL.absoluteString,
      "https://m.facebook.com/watch/?v=123456789012345"
    )
    XCTAssertTrue(strategy.allowsLocalPlaybackToggle)
    XCTAssertFalse(URLClassifier.isDedicatedEmbedURL(embedURL))
    XCTAssertEqual(
      URLClassifier.preferredMediaAspectRatio(for: sourceURL, strategy: strategy),
      16.0 / 9.0,
      accuracy: 0.0001
    )
  }

  func testTwitterCanonicalStatusURLNormalizesStatusVariants() {
    XCTAssertEqual(
      SocialURLHeuristics.twitterCanonicalStatusURL(
        from: URL(string: "https://fixupx.com/nyjets/status/924685391524798464/video/1")!
      )?.absoluteString,
      "https://x.com/i/status/924685391524798464"
    )
    XCTAssertEqual(
      SocialURLHeuristics.twitterCanonicalStatusURL(
        from: URL(string: "https://twitter.com/FloodSocial/status/861627479294746624/photo/1")!
      )?.absoluteString,
      "https://x.com/i/status/861627479294746624"
    )
  }

  func testOfficialEmbedAspectRatios() throws {
    let cases: [(String, CGFloat)] = [
      ("https://x.com/jack/status/20", 4.0 / 5.0),
      ("https://www.youtube.com/shorts/aqz-KE-bpKQ", 9.0 / 16.0),
      ("https://www.youtube.com/watch?v=aqz-KE-bpKQ", 16.0 / 9.0)
    ]
    for (address, expected) in cases {
      let sourceURL = try XCTUnwrap(URL(string: address))
      let strategy = URLClassifier.MediaStrategy.embedOnly(embedURL: sourceURL)
      XCTAssertEqual(
        URLClassifier.preferredMediaAspectRatio(for: sourceURL, strategy: strategy),
        expected, accuracy: 0.0001, address
      )
    }
  }

  func testTikTokRedirectKeepsTheOnlyPostIDWithoutTrackingParameters() throws {
    let id = "7596114833477537054"
    let player = try XCTUnwrap(URL(string: "https://www.tiktok.com/player/v1/\(id)"))
    for key in ["aweme_id", "item_id", "group_id", "video_id"] {
      let redirect = try XCTUnwrap(URL(string: "https://m.tiktok.com/?utm_source=copy&\(key)=\(id)#video"))
      let canonical = try XCTUnwrap(URLCanonicalizationService.canonicalTikTokPostURL(from: redirect))
      XCTAssertEqual(canonical.absoluteString, "https://www.tiktok.com/?\(key)=\(id)")
      XCTAssertEqual(SocialURLHeuristics.tikTokPostID(from: canonical), id)
      XCTAssertEqual(URLClassifier.mediaStrategy(for: canonical), .extractionPreferred(embedURL: player))
      XCTAssertEqual(URLCanonicalizationService.canonicalTikTokPostURL(from: canonical), canonical)
    }
  }

  func testTikTokRedirectPrefersVideoAndPhotoPathsOverQueryIDs() throws {
    for path in ["@acct/video/7596114833477537054", "@acct/photo/7651971146413329671"] {
      let redirect = try XCTUnwrap(URL(string: "https://m.tiktok.com/\(path)?item_id=123456789&utm_source=copy#post"))
      let canonical = URLCanonicalizationService.canonicalTikTokPostURL(from: redirect)
      XCTAssertEqual(canonical?.absoluteString, "https://www.tiktok.com/\(path)")
    }
    let lookalike = try XCTUnwrap(URL(string: "https://tiktok.com.example.com/@acct/video/7596114833477537054"))
    XCTAssertNil(URLCanonicalizationService.canonicalTikTokPostURL(from: lookalike))
    let profile = try XCTUnwrap(URL(string: "https://www.tiktok.com/@acct?utm_source=copy"))
    XCTAssertNil(URLCanonicalizationService.canonicalTikTokPostURL(from: profile))
  }

  func testFacebookShareURLHeuristic() {
    XCTAssertTrue(
      SocialURLHeuristics.isFacebookShareURL(
        URL(
          string:
            "https://m.facebook.com/share/v/1AnBCzUqak/?mibextid=wwXIfr&from_xma_click=xma_e2ee"
        )!
      )
    )
    XCTAssertTrue(
      SocialURLHeuristics.isFacebookShareURL(
        URL(string: "https://www.facebook.com/share/r/213286701716863/")!
      )
    )
    XCTAssertFalse(
      SocialURLHeuristics.isFacebookShareURL(
        URL(string: "https://www.facebook.com/reel/213286701716863/")!
      )
    )
  }

  func testMediaStrategyTreatsFacebookMobileShareLikeDesktopShare() {
    let desktop = URLClassifier.mediaStrategy(for: "https://www.facebook.com/share/v/1AnBCzUqak/")
    let mobile = URLClassifier.mediaStrategy(for: "https://m.facebook.com/share/v/1AnBCzUqak/")
    XCTAssertEqual(desktop, mobile)
    guard case .extractionPreferred = mobile else {
      return XCTFail("Expected local playback for Facebook share/v links")
    }
  }

  func testFacebookPageCanonicalURLPrefersReelMetadataOverVideoAlias() {
    let html = """
      <html><head>
      <meta property="og:url" content="https://www.facebook.com/reel/1088981923474158/" />
      </head></html>
      """

    let canonicalURL = URLCanonicalizationService.canonicalFacebookURL(
      pageFinalURL: URL(
        string: "https://www.facebook.com/ABC13Houston/videos/1088981923474158/"
      )!,
      html: html
    )
    XCTAssertEqual(
      canonicalURL?.absoluteString,
      "https://www.facebook.com/reel/1088981923474158/"
    )
  }

  func testFacebookPageCanonicalURLRejectsNonNumericWatchMetadata() {
    let html = """
      <meta property="og:url" content="https://www.facebook.com/watch/?v=related-video-slug">
      """

    let canonicalURL = URLCanonicalizationService.canonicalFacebookURL(
      pageFinalURL: URL(string: "https://www.facebook.com/watch/?v=1088981923474158")!,
      html: html
    )

    XCTAssertEqual(
      canonicalURL?.absoluteString,
      "https://www.facebook.com/watch/?v=1088981923474158"
    )
  }

  func testFacebookCanonicalizesSupportedNumericVideoFormats() {
    let expectedWatchURL = "https://www.facebook.com/watch/?v=1088981923474158"
    for source in [
      "https://www.facebook.com/video.php?v=1088981923474158",
      "https://www.facebook.com/ABC13Houston/videos/news-title/1088981923474158/"
    ] {
      let sourceURL = URL(string: source)!
      XCTAssertEqual(
        URLCanonicalizationService.canonicalFacebookURL(pageFinalURL: sourceURL, html: nil)?
          .absoluteString,
        expectedWatchURL
      )
    }

    let reelURL = URL(string: "https://www.facebook.com/reels/1088981923474158/")!
    XCTAssertEqual(
      URLCanonicalizationService.canonicalFacebookURL(pageFinalURL: reelURL, html: nil)?
        .absoluteString,
      "https://www.facebook.com/reel/1088981923474158/"
    )
  }

  func testFacebookCanonicalCandidateURLParsesCanonicalLinkAndDecodesEntities() {
    let html = """
      <html><head>
      <link rel="canonical" href="https://m.facebook.com/watch/?v=10153231379946729&amp;foo=bar" />
      </head></html>
      """

    let candidate = URLCanonicalizationService.facebookCanonicalCandidateURL(fromHTML: html)
    XCTAssertEqual(
      candidate?.absoluteString,
      "https://m.facebook.com/watch/?v=10153231379946729&foo=bar"
    )
  }

  func testFacebookCanonicalCandidateURLParsesSingleQuotedCanonicalLink() {
    let html = """
      <html><head>
      <link href='https://m.facebook.com/watch/?v=10153231379946729&amp;foo=bar' \
      rel='canonical alternate' />
      </head></html>
      """

    let candidate = URLCanonicalizationService.facebookCanonicalCandidateURL(fromHTML: html)
    XCTAssertEqual(
      candidate?.absoluteString,
      "https://m.facebook.com/watch/?v=10153231379946729&foo=bar"
    )
  }

  func testCanonicalPlaybackURLIgnoresInstagramQueriesForPostIdentity() async throws {
    let shareTokenURL = try XCTUnwrap(URL(string: MediaURLFixtures.instagramShareTokenReelURL))
    let languageURL = try XCTUnwrap(URL(string: MediaURLFixtures.instagramLanguageReelURL))
    let arbitraryQueryURL = try XCTUnwrap(
      URL(string: MediaURLFixtures.instagramArbitraryQueryReelURL)
    )

    let canonicalShareTokenURL =
      await URLCanonicalizationService.shared.canonicalPlaybackURL(for: shareTokenURL)
    let canonicalLanguageURL =
      await URLCanonicalizationService.shared.canonicalPlaybackURL(for: languageURL)
    let canonicalArbitraryQueryURL =
      await URLCanonicalizationService.shared.canonicalPlaybackURL(for: arbitraryQueryURL)

    XCTAssertEqual(
      SocialURLHeuristics.instagramPostID(from: shareTokenURL),
      "DaBh1TUP5sC"
    )
    XCTAssertEqual(
      canonicalShareTokenURL.absoluteString,
      MediaURLFixtures.instagramCanonicalReelURL
    )
    XCTAssertEqual(canonicalShareTokenURL, canonicalLanguageURL)
    XCTAssertEqual(canonicalShareTokenURL, canonicalArbitraryQueryURL)
  }
}

extension URLClassifierTests {
  func assertURLClassificationAndStrategy(
    _ expectation: MediaURLFixtures.StrategyExpectation
  ) {
    XCTAssertEqual(
      URLClassifier.classify(expectation.url),
      expectation.linkType,
      "Unexpected link type for \(expectation.name)"
    )

    let strategy = URLClassifier.mediaStrategy(for: expectation.url)
    switch (expectation.strategyKind, strategy) {
    case (.extractionPreferred, .extractionPreferred(let embedURL)),
      (.embedOnly, .embedOnly(let embedURL)):
      assertEmbedExpectation(
        expectation.embedExpectation, actualURL: embedURL, name: expectation.name)
    case (.link, .link):
      break
    default:
      XCTFail("Unexpected media strategy for \(expectation.name): \(strategy)")
    }

    XCTAssertEqual(
      strategy.allowsLocalPlaybackToggle,
      expectation.allowsLocalPlayback,
      "Unexpected playback toggle support for \(expectation.name)"
    )
  }

  func assertEmbedExpectation(
    _ expectation: MediaURLFixtures.EmbedExpectation?,
    actualURL: URL,
    name: String
  ) {
    guard let expectation else {
      return XCTFail("Missing embed expectation for \(name)")
    }

    switch expectation {
    case .exact(let expectedURL):
      XCTAssertEqual(actualURL.absoluteString, expectedURL, "Unexpected embed URL for \(name)")
    case .prefix(let expectedPrefix):
      XCTAssertTrue(
        actualURL.absoluteString.hasPrefix(expectedPrefix),
        "Unexpected embed URL prefix for \(name): \(actualURL.absoluteString)"
      )
    }
  }
}

extension URLClassifierTests {
  func testCollectionPagesStayLinksWithoutIndividualPostIDs() throws {
    let audio = try XCTUnwrap(URL(string: "https://www.instagram.com/reels/audio/123456789/"))
    XCTAssertNil(SocialURLHeuristics.instagramPostID(from: audio))
    XCTAssertNil(SocialURLHeuristics.instagramPostID(fromCandidateURL: audio))
    XCTAssertNil(SocialURLHeuristics.instagramCanonicalURL(for: audio))
    for link in [
      audio.absoluteString, "https://www.facebook.com/some.page/videos/?ref=page",
      "https://www.youtube.com/embed/videoseries?list=",
      "https://www.youtube.com/embed?listType=playlist&list=",
      "https://www.youtube.com/embed?listType=user_uploads&list=channel",
      "https://www.youtube.com/watch?v=abc%3Ffoo%3Dbar",
      "https://www.youtube.com/watch?v=../other",
      "https://www.youtube.com/watch?v=abc%20def"
    ] {
      XCTAssertEqual(URLClassifier.mediaStrategy(for: link), .link, link)
      XCTAssertNil(LinkstrPostPreview.kind(for: link), link)
    }
  }

  func testYouTubePlaylistEmbedPreservesListAndPrivacyHost() throws {
    let base = "https://www.youtube-nocookie.com/embed"
    let expected = try XCTUnwrap(URL(string: "\(base)/videoseries?playsinline=1&rel=0&list=PLabc_X-2&start=79"))
    for path in [
      "/videoseries?list=PLabc_X-2&start=79",
      "/VideoSeries?list=PLabc_X-2&start=79",
      "?listType=playlist&list=PLabc_X-2#t=1m19s"
    ] {
      XCTAssertEqual(URLClassifier.mediaStrategy(for: base + path), .embedOnly(embedURL: expected))
      XCTAssertEqual(LinkstrPostPreview.source(for: base + path), "youtube playlist")
    }
  }

  func testYouTubeEmbedKeepsQueueAndClipBounds() throws {
    let base = "https://www.youtube.com/embed/aqz-KE-bpKQ"
    let queue = "dQw4w9WgXcQ,M7lc1UVf-VE"
    let ordered = "aqz-KE-bpKQ,\(queue)"
    let expected = try XCTUnwrap(URL(string: "\(base)?playsinline=1&rel=0&playlist=\(ordered)&start=30&end=60"))
    for playlist in [queue, ordered] {
      let source = "\(base)?start=30&end=60&playlist=\(playlist)&autoplay=1#t=50"
      XCTAssertEqual(URLClassifier.mediaStrategy(for: source), .embedOnly(embedURL: expected))
    }
  }

  func testYouTubeFragmentStartIgnoresInvalidEndTimes() throws {
    let base = "https://youtu.be/aqz-KE-bpKQ"
    let expected = try XCTUnwrap(URL(string: "https://www.youtube.com/embed/aqz-KE-bpKQ?playsinline=1&rel=0&start=90"))
    for suffix in ["#t=90s", "?end=89#t=1m30s", "?end=invalid#t=90"] {
      XCTAssertEqual(URLClassifier.mediaStrategy(for: base + suffix), .embedOnly(embedURL: expected))
    }
  }

  func testDirectVideoPathsUseNativePlayback() {
    for path in ["clip.mp4?token=example", "clip.MOV", "clip.m4v"] {
      XCTAssertEqual(URLClassifier.mediaStrategy(for: "https://example.com/\(path)"), .directVideo)
    }
    XCTAssertEqual(URLClassifier.mediaStrategy(for: "https://example.com/post?file=clip.mp4"), .link)
    XCTAssertEqual(URLClassifier.mediaStrategy(for: "http://example.com/clip.mp4"), .link)
  }
}

final class PreviewSourceTests: XCTestCase {
  func testPreviewSourceOnlyLabelsSupportedWebLinks() {
    XCTAssertNil(LinkstrPostPreview.source(for: "ftp://example.org/legacy"))
    XCTAssertNil(LinkstrPostPreview.kind(for: "ftp://x.com/jack/status/20"))
    XCTAssertEqual(LinkstrPostPreview.source(for: "example.org/article"), "example.org")
    XCTAssertEqual(LinkstrPostPreview.source(for: "https://x.com/jack/status/20"), "x post")
  }

  func testPreviewLabelsUseTheProviderAndKnownMediaType() {
    let cases = [
      ("example.org/r/recipes", "example.org"),
      ("example.org/article?v=3", "example.org"),
      ("example.org/photo/123456789", "example.org"),
      ("example.org/movie.mp4", "example.org video"),
      ("vm.tiktok.com/ZMfooBar/", "tiktok post"),
      ("www.tiktok.com/t/ZTk1EeG6M/", "tiktok post"),
      ("www.tiktok.com/@acct/video/7596114833477537054", "tiktok video"),
      ("www.tiktok.com/@acct/photo/7651971146413329671", "tiktok photo post"),
      ("www.tiktok.com/@acct", "tiktok"),
      ("www.instagram.com/p/C7x5mYfP0R1/", "instagram post"),
      ("www.instagram.com/tv/C7x5mYfP0R1/", "instagram video"),
      ("www.instagram.com/reel/C7x5mYfP0R1/", "instagram reel"),
      ("www.facebook.com/share/r/213286701716863/", "facebook reel"),
      ("www.facebook.com/watch/?v=10153231379946729", "facebook video")
    ]
    for (address, label) in cases {
      XCTAssertEqual(LinkstrPostPreview.source(for: "https://" + address), label, address)
    }
  }
}
