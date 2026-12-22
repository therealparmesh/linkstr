import XCTest

@testable import linkstr

extension SocialPostParserTests {

  // MARK: - TikTok __DEFAULT_SCOPE__ preview

  func testTikTokPreviewExtractsVideoPostFromDefaultScope() throws {
    let coverURL = "https://p16.tiktokcdn.com/obj/video-cover.jpeg"
    let html = tikTokDefaultScopeHTML(
      itemJSON: """
        {
          "id": "7596114833477537054",
          "desc": "  a clip #comedy  \\n",
          "author": { "nickname": "  Scout  ", "uniqueId": "scout2015" },
          "video": { "cover": "\(coverURL)" }
        }
        """,
      extraRoot: #","related":{"id":"999999","desc":"unrelated","author":{"nickname":"Other"}}"#
    )
    XCTAssertEqual(
      SocialVideoExtractionService.extractTikTokPostPreview(
        fromHTML: html,
        expectedPostID: "7596114833477537054"
      ),
      SocialPostPreview(
        bodyText: "a clip #comedy",
        authorName: "Scout",
        imageURL: try XCTUnwrap(URL(string: coverURL))
      )
    )

    let legacyHTML = tikTokDefaultScopeHTML(
      scopeKey: "webapp.video-detail",
      itemJSON: """
        {
          "id": "123",
          "desc": "legacy scope",
          "video": {
            "cover": "http://insecure.example.org/cover.jpg",
            "originCover": "https://p16.tiktokcdn.com/obj/origin-cover.jpeg"
          }
        }
        """
    )
    let legacyPreview = SocialVideoExtractionService.extractTikTokPostPreview(
      fromHTML: legacyHTML,
      expectedPostID: "123"
    )
    XCTAssertEqual(legacyPreview?.bodyText, "legacy scope")
    XCTAssertNil(legacyPreview?.authorName)
    XCTAssertEqual(
      legacyPreview?.imageURL?.absoluteString,
      "https://p16.tiktokcdn.com/obj/origin-cover.jpeg"
    )
  }

  func testTikTokPreviewExtractsPhotoPostAndHandleFallback() throws {
    let coverURL = "https://p16.tiktokcdn.com/obj/photo-cover.jpeg"
    let photoHTML = tikTokDefaultScopeHTML(
      itemJSON: """
        {
          "id": "7651971146413329671",
          "desc": "weekend photos",
          "author": { "nickname": "   ", "uniqueId": "photocreator" },
          "imagePost": {
            "cover": { "imageURL": { "urlList": ["http://bad.example/cover.jpg", "\(coverURL)"] } },
            "images": [{ "imageURL": { "urlList": ["https://p16.tiktokcdn.com/obj/slide-1.jpeg"] } }]
          }
        }
        """
    )
    XCTAssertEqual(
      SocialVideoExtractionService.extractTikTokPostPreview(
        fromHTML: photoHTML,
        expectedPostID: "7651971146413329671"
      ),
      SocialPostPreview(
        bodyText: "weekend photos",
        authorName: "@photocreator",
        imageURL: try XCTUnwrap(URL(string: coverURL))
      )
    )

    let slideHTML = tikTokDefaultScopeHTML(
      itemJSON: """
        {
          "id": "456",
          "author": { "uniqueId": "@already_prefixed" },
          "imagePost": {
            "images": [{ "imageURL": { "urlList": ["https://p16.tiktokcdn.com/obj/slide-1.jpeg"] } }]
          }
        }
        """
    )
    let slidePreview = SocialVideoExtractionService.extractTikTokPostPreview(
      fromHTML: slideHTML,
      expectedPostID: "456"
    )
    XCTAssertEqual(slidePreview?.authorName, "@already_prefixed")
    XCTAssertNil(slidePreview?.bodyText)
    XCTAssertEqual(
      slidePreview?.imageURL?.absoluteString,
      "https://p16.tiktokcdn.com/obj/slide-1.jpeg"
    )
  }

  func testTikTokMalformedPreviewFieldsDoNotBreakVideoExtractionOrStringAuthor() {
    let html = tikTokDefaultScopeHTML(
      itemJSON: """
        {
          "id": "7596114833477537054",
          "desc": 12345,
          "author": "handle_only",
          "video": {
            "playAddr": "https://v16.tiktok.com/video/tos/ok.mp4",
            "cover": ["unexpected"]
          },
          "imagePost": {
            "cover": 42,
            "images": [{ "imageURL": "https://p16.tiktokcdn.com/obj/direct.jpeg" }]
          }
        }
        """
    )

    let media = SocialVideoExtractionService.extractTikTokPageMediaSummary(
      fromHTML: html,
      expectedVideoID: "7596114833477537054"
    )
    XCTAssertEqual(media.videoURLs.map(\.absoluteString), ["https://v16.tiktok.com/video/tos/ok.mp4"])
    XCTAssertFalse(media.confirmsNoVideo)

    let preview = SocialVideoExtractionService.extractTikTokPostPreview(
      fromHTML: html,
      expectedPostID: "7596114833477537054"
    )
    XCTAssertEqual(preview?.authorName, "@handle_only")
    XCTAssertNil(preview?.bodyText)
    XCTAssertEqual(preview?.imageURL?.absoluteString, "https://p16.tiktokcdn.com/obj/direct.jpeg")
  }

  func testTikTokPreviewReturnsNilWhenDefaultScopeMissingOrUnusable() {
    let mismatched = tikTokDefaultScopeHTML(itemJSON: #"{"id":"other","desc":"hi"}"#)
    let emptyFields = tikTokDefaultScopeHTML(
      itemJSON: """
        {
          "id": "123",
          "desc": "   ",
          "author": { "nickname": "", "uniqueId": " " },
          "video": { "cover": "http://insecure.example/cover.jpg" }
        }
        """
    )

    for html in ["", "<html><body>no script</body></html>", "<script>{invalid</script>", mismatched, emptyFields] {
      XCTAssertNil(
        SocialVideoExtractionService.extractTikTokPostPreview(fromHTML: html, expectedPostID: "123"),
        html
      )
    }
  }

  func testTikTokPreviewPageURLPreservesCanonicalPostPaths() throws {
    let video = try XCTUnwrap(URL(string: "https://m.tiktok.com/@acct/video/7596114833477537054?utm_source=copy"))
    XCTAssertEqual(
      SocialPostResolutionService.tikTokPreviewPageURL(for: video, postID: "7596114833477537054").absoluteString,
      "https://www.tiktok.com/@acct/video/7596114833477537054"
    )
    let photo = try XCTUnwrap(URL(string: "https://m.tiktok.com/@acct/photo/7651971146413329671?utm_source=copy"))
    XCTAssertEqual(
      SocialPostResolutionService.tikTokPreviewPageURL(for: photo, postID: "7651971146413329671").absoluteString,
      "https://www.tiktok.com/@acct/photo/7651971146413329671"
    )
    let queryOnly = try XCTUnwrap(URL(string: "https://m.tiktok.com/?aweme_id=7596114833477537054"))
    XCTAssertEqual(
      SocialPostResolutionService.tikTokPreviewPageURL(for: queryOnly, postID: "7596114833477537054").absoluteString,
      "https://www.tiktok.com/@_/video/7596114833477537054"
    )
  }

  private func tikTokDefaultScopeHTML(
    scopeKey: String = "webapp.reflow.video.detail",
    itemJSON: String,
    extraRoot: String = ""
  ) -> String {
    """
    <script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">
    {"__DEFAULT_SCOPE__": {"\(scopeKey)": {"itemInfo": {"itemStruct": \(itemJSON)}}}\(extraRoot)}
    </script>
    """
  }

  // MARK: - YouTube oEmbed & page description

  func testYouTubeOEmbedEndpointMatchesVideosAndSkipsPlaylistsOrChannels() throws {
    let expected = "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v%3Daqz-KE-bpKQ&format=json"
    for address in [
      "https://www.youtube.com/watch?v=aqz-KE-bpKQ&t=30",
      "https://youtu.be/aqz-KE-bpKQ",
      "https://www.youtube.com/shorts/aqz-KE-bpKQ",
      "https://www.youtube.com/live/aqz-KE-bpKQ"
    ] {
      let url = try XCTUnwrap(URL(string: address))
      XCTAssertEqual(URLMetadataService.youTubeOEmbedEndpoint(for: url)?.absoluteString, expected, address)
    }

    for nonVideo in [
      "https://www.youtube.com/playlist?list=PLabc_X-2",
      "https://www.youtube.com/@creator"
    ] {
      let url = try XCTUnwrap(URL(string: nonVideo))
      XCTAssertNil(URLMetadataService.youTubeOEmbedEndpoint(for: url), nonVideo)
    }
  }

  func testYouTubeOEmbedParserExtractsTitleAndHTTPSThumbnail() throws {
    let thumb = "https://i.ytimg.com/vi/aqz-KE-bpKQ/hqdefault.jpg"
    let fullData = Data(#"{"title":"  Big Buck Bunny  ","thumbnail_url":"\#(thumb)"}"#.utf8)
    XCTAssertEqual(
      URLMetadataService.parseYouTubeOEmbed(from: fullData),
      YouTubeOEmbedMetadata(title: "Big Buck Bunny", thumbnailURL: try XCTUnwrap(URL(string: thumb)))
    )

    let httpThumbData = Data(#"{"title":"Only Title","thumbnail_url":"http://i.ytimg.com/vi/x/hq.jpg"}"#.utf8)
    XCTAssertEqual(
      URLMetadataService.parseYouTubeOEmbed(from: httpThumbData),
      YouTubeOEmbedMetadata(title: "Only Title", thumbnailURL: nil)
    )

    for invalid in [
      Data("{}".utf8),
      Data(#"{"title":"   ","thumbnail_url":"http://example.org/a.jpg"}"#.utf8),
      Data("not-json".utf8)
    ] {
      XCTAssertNil(URLMetadataService.parseYouTubeOEmbed(from: invalid))
    }
  }

  func testPageDescriptionUsesOnlyOGDescriptionForYouTubeHosts() throws {
    let youtubeURL = try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=aqz-KE-bpKQ"))
    let genericURL = try XCTUnwrap(URL(string: "https://example.org/article"))

    let metaDescriptionOnlyHTML = """
      <html><head>
      <meta name="description" content="Comparte tus videos con amigos, familiares y el mundo." />
      </head></html>
      """
    XCTAssertNil(URLMetadataService.extractPageDescription(from: metaDescriptionOnlyHTML, for: youtubeURL))
    XCTAssertEqual(
      URLMetadataService.extractPageDescription(from: metaDescriptionOnlyHTML, for: genericURL),
      "Comparte tus videos con amigos, familiares y el mundo."
    )

    let ogDescriptionHTML = """
      <html><head>
      <meta property="og:description" content="Actual video summary" />
      <meta name="description" content="Fallback description" />
      </head></html>
      """
    XCTAssertEqual(
      URLMetadataService.extractPageDescription(from: ogDescriptionHTML, for: youtubeURL),
      "Actual video summary"
    )
    XCTAssertEqual(
      URLMetadataService.extractPageDescription(from: ogDescriptionHTML, for: genericURL),
      "Actual video summary"
    )
  }
}
