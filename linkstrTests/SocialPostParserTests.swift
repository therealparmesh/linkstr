import XCTest

@testable import linkstr

final class SocialPostParserTests: XCTestCase {

  func testOpenGraphPreviewsIgnorePagesWithOnlySiteMetadata() {
    for html in [
      "",
      #"<meta property="og:type" content="website"><meta property="og:site_name" content="Facebook">"#,
      #"<meta property="og:type" content="article"><meta property="og:site_name" content="Instagram">"#
    ] {
      XCTAssertNil(SocialPostHTMLParser.facebookPreview(from: html), html)
      XCTAssertNil(SocialPostHTMLParser.instagramPreview(from: html), html)
    }
  }

  // MARK: - Instagram preview from HTML

  func testInstagramPreviewExtractsBodyTextFromOGDescription() {
    let html = """
      <html><head>
      <meta property="og:description" content="120K likes, 528 comments - pg_agi_ on March 9, 2026: \
      &quot;Claude&#039;s recent advancements are giving GPT a run for its money \
      in the quest to develop the most advanced AI model.&quot;. " />
      <meta name="twitter:title" content="Playing God with AGI (&#064;pg_agi_) &#x2022; Instagram reel" />
      </head></html>
      """

    let preview = SocialPostHTMLParser.instagramPreview(from: html)

    XCTAssertEqual(
      preview?.bodyText,
      "Claude's recent advancements are giving GPT a run for its money "
        + "in the quest to develop the most advanced AI model."
    )
    XCTAssertEqual(preview?.authorName, "Playing God with AGI (@pg_agi_)")
  }

  func testInstagramPreviewSplitsAuthorLanguageAgnosticallyAndIgnoresOGTitle() {
    let cases: [(title: String, expectedAuthor: String)] = [
      ("Creator • Vídeo de Instagram", "Creator"),
      ("Creator • Foto de Instagram", "Creator"),
      ("Creator • Publication Instagram", "Creator"),
      ("NASA Artemis (&#064;nasaartemis) &#x2022; Instagram reel", "NASA Artemis (@nasaartemis)"),
      ("SoloCreator", "SoloCreator")
    ]

    for (title, expectedAuthor) in cases {
      let html = #"<meta name="twitter:title" content="\#(title)" />"#
      let preview = SocialPostHTMLParser.instagramPreview(from: html)
      XCTAssertEqual(preview?.authorName, expectedAuthor, title)
      XCTAssertNil(preview?.bodyText, title)
    }

    let localizedHTML = """
      <html><head>
      <meta property="og:description" content="12 mil curtidas, 40 comentários - criador em 9 de março: \
      &quot;Olá mundo&quot;. " />
      <meta name="twitter:title" content="Criador • Vídeo de Instagram" />
      </head></html>
      """
    let localized = SocialPostHTMLParser.instagramPreview(from: localizedHTML)
    XCTAssertEqual(localized?.authorName, "Criador")
    XCTAssertEqual(localized?.bodyText, "Olá mundo")

    let ogTitleOnlyHTML = """
      <html><head>
      <meta property="og:title" content="SomeCreator on Instagram: &quot;Ignored English prefix&quot;" />
      </head></html>
      """
    XCTAssertNil(SocialPostHTMLParser.instagramPreview(from: ogTitleOnlyHTML))
  }

  func testInstagramMediaKindDetectsOpenGraphVideo() {
    let html = """
      <html><head>
      <meta property="og:type" content="video" />
      <meta name="medium" content="video" />
      <meta property="og:video:secure_url" content="https://cdn.example.com/video.mp4?token=one&amp;expires=soon" />
      <meta name="twitter:title" content="Creator &#x2022; Instagram video" />
      </head></html>
      """

    XCTAssertEqual(SocialPostHTMLParser.instagramMediaKind(from: html), .video)
    XCTAssertEqual(
      SocialVideoExtractionService.extractOGVideoURLs(fromHTML: html).first?.absoluteString,
      "https://cdn.example.com/video.mp4?token=one&expires=soon"
    )
  }

  func testOpenGraphVideoExtractionHandlesSingleQuotedAttributes() {
    let html = """
      <html><head>
      <meta content='https://cdn.example.com/video.mp4?token=one&amp;expires=soon' \
      property='og:video:secure_url' />
      </head></html>
      """

    XCTAssertEqual(
      SocialVideoExtractionService.extractOGVideoURLs(fromHTML: html).first?.absoluteString,
      "https://cdn.example.com/video.mp4?token=one&expires=soon"
    )
  }

  func testInstagramMediaKindDetectsPhotoPost() {
    let html = """
      <html><head>
      <meta property="og:type" content="instapp:photo" />
      <meta name="medium" content="image" />
      <meta name="twitter:title" content="Creator &#x2022; Instagram photo" />
      <meta property="og:image" content="https://cdn.example.com/photo.jpg" />
      </head></html>
      """

    XCTAssertEqual(SocialPostHTMLParser.instagramMediaKind(from: html), .nonVideo)
    XCTAssertTrue(SocialVideoExtractionService.extractOGVideoURLs(fromHTML: html).isEmpty)
  }

  func testInstagramMediaKindDoesNotTreatImageMediumAsDefinitive() {
    let html = """
      <html><head>
      <meta property="og:type" content="article" />
      <meta name="medium" content="image" />
      <meta property="og:image" content="https://cdn.example.com/poster.jpg" />
      </head></html>
      """

    XCTAssertEqual(SocialPostHTMLParser.instagramMediaKind(from: html), .unknown)
  }

  func testInstagramMediaKindIsUnknownWithoutMediaSignals() {
    let html = """
      <html><head>
      <meta property="og:site_name" content="Instagram" />
      </head></html>
      """

    XCTAssertEqual(SocialPostHTMLParser.instagramMediaKind(from: html), .unknown)
  }

  func testInstagramPreviewDecodesHTMLEntities() {
    let html = """
      <html><head>
      <meta property="og:description" content="5K likes, 10 comments - user on Jan 1, 2026: \
      &quot;Tom &amp; Jerry &lt;3 it&#039;s great&quot;. " />
      <meta name="twitter:title" content="Tom &amp; Jerry &#x2022; Instagram reel" />
      </head></html>
      """

    let preview = SocialPostHTMLParser.instagramPreview(from: html)

    XCTAssertEqual(preview?.bodyText, "Tom & Jerry <3 it's great")
    XCTAssertEqual(preview?.authorName, "Tom & Jerry")
  }

  func testInstagramPreviewHandlesDescriptionWithNoCaption() {
    // Some posts have no caption — the og:description is just stats
    let html = """
      <html><head>
      <meta property="og:description" content="50 likes, 2 comments - someuser on April 5, 2026" />
      <meta name="twitter:title" content="someuser &#x2022; Instagram reel" />
      </head></html>
      """

    let preview = SocialPostHTMLParser.instagramPreview(from: html)

    // Body text falls back to the raw description since there's no quote-colon pattern
    XCTAssertEqual(preview?.bodyText, "50 likes, 2 comments - someuser on April 5, 2026")
    XCTAssertEqual(preview?.authorName, "someuser")
  }

  func testInstagramPreviewHandlesMultilineCaption() {
    let html = """
      <html><head>
      <meta property="og:description" content="1K likes, 5 comments - creator on Feb 14, 2026: \
      &quot;Line one.
      Line two.
      Line three.&quot;. " />
      </head></html>
      """

    let preview = SocialPostHTMLParser.instagramPreview(from: html)

    XCTAssertEqual(preview?.bodyText, "Line one.\nLine two.\nLine three.")
  }

  func testInstagramPreviewExtractsBodyWithSmartQuotes() {
    let html = """
      <html><head>
      <meta property="og:description" content="1K likes, 3 comments - \
      user on Jan 1, 2026:\u{00a0}\u{201c}Hello world\u{201d}. " />
      </head></html>
      """

    let preview = SocialPostHTMLParser.instagramPreview(from: html)
    XCTAssertEqual(preview?.bodyText, "Hello world")
  }
}

extension SocialPostParserTests {
  func testInstagramEmbedSummaryRecognizesPhotoOnlyCarousel() throws {
    let media: [String: Any] = [
      "__typename": "GraphSidecar",
      "shortcode": "Db_as8rCJ_W",
      "is_video": false,
      "edge_sidecar_to_children": [
        "edges": [
          ["node": ["is_video": false]],
          ["node": ["is_video": false]]
        ]
      ]
    ]
    let html = try instagramEmbedHTML(media: media)

    let summary = try XCTUnwrap(
      SocialVideoExtractionService.extractInstagramEmbedMediaSummary(
        fromHTML: html,
        expectedPostID: "Db_as8rCJ_W"
      )
    )

    XCTAssertEqual(summary.mediaKind, .nonVideo)
    XCTAssertTrue(summary.videoURLs.isEmpty)
  }

  func testInstagramEmbedSummaryFindsVideoInMixedCarousel() throws {
    let media: [String: Any] = [
      "__typename": "GraphSidecar",
      "shortcode": "Mixed123",
      "is_video": false,
      "edge_sidecar_to_children": [
        "edges": [
          ["node": ["is_video": false]],
          [
            "node": [
              "is_video": true,
              "video_url": "https://scontent.cdninstagram.com/media/clip.mp4"
            ]
          ]
        ]
      ]
    ]
    let html = try instagramEmbedHTML(media: media)

    let summary = try XCTUnwrap(
      SocialVideoExtractionService.extractInstagramEmbedMediaSummary(
        fromHTML: html,
        expectedPostID: "Mixed123"
      )
    )

    XCTAssertEqual(summary.mediaKind, .video)
    XCTAssertEqual(
      summary.videoURLs.map(\.absoluteString),
      ["https://scontent.cdninstagram.com/media/clip.mp4"]
    )
    XCTAssertNil(
      SocialVideoExtractionService.extractInstagramEmbedMediaSummary(
        fromHTML: html,
        expectedPostID: "Related123"
      )
    )
  }

  func testInstagramEmbedSummaryDoesNotAssumePartiallyDescribedCarouselIsPhotoOnly() throws {
    let media: [String: Any] = [
      "__typename": "GraphSidecar",
      "shortcode": "Unknown123",
      "edge_sidecar_to_children": [
        "edges": [
          ["node": ["is_video": false]],
          ["node": [:]]
        ]
      ]
    ]
    let html = try instagramEmbedHTML(media: media)

    let summary = try XCTUnwrap(
      SocialVideoExtractionService.extractInstagramEmbedMediaSummary(
        fromHTML: html,
        expectedPostID: "Unknown123"
      )
    )

    XCTAssertEqual(summary.mediaKind, .unknown)
    XCTAssertTrue(summary.videoURLs.isEmpty)
  }

  func testInstagramEmbedSummaryRecognizesVerifiedPhotoContext() throws {
    let contextData = try JSONSerialization.data(
      withJSONObject: [
        "context": [
          "type": "GraphImage",
          "shortcode": "Photo123"
        ]
      ]
    )
    let context = try XCTUnwrap(String(data: contextData, encoding: .utf8))
    let wrapperData = try JSONSerialization.data(withJSONObject: ["contextJSON": context])
    let wrapper = try XCTUnwrap(String(data: wrapperData, encoding: .utf8))
    let html = "<script>bootstrap(\(wrapper))</script>"

    let summary = try XCTUnwrap(
      SocialVideoExtractionService.extractInstagramEmbedMediaSummary(
        fromHTML: html,
        expectedPostID: "Photo123"
      )
    )

    XCTAssertEqual(summary.mediaKind, .nonVideo)
    XCTAssertTrue(summary.videoURLs.isEmpty)
  }

  func testInstagramEmbedSummaryRecognizesVerifiedPhotoContainer() throws {
    let html = """
      <div
        data-permalink="https://www.instagram.com/p/Photo123/?utm_source=ig_embed&amp;ig_rid=abc"
        data-media-type="GraphImage">
      </div>
      """

    let summary = try XCTUnwrap(
      SocialVideoExtractionService.extractInstagramEmbedMediaSummary(
        fromHTML: html,
        expectedPostID: "Photo123"
      )
    )

    XCTAssertEqual(summary.mediaKind, .nonVideo)
    XCTAssertTrue(summary.videoURLs.isEmpty)
    XCTAssertNil(
      SocialVideoExtractionService.extractInstagramEmbedMediaSummary(
        fromHTML: html,
        expectedPostID: "Related123"
      )
    )
  }

  private func instagramEmbedHTML(media: [String: Any]) throws -> String {
    let contextData = try JSONSerialization.data(
      withJSONObject: ["gql_data": ["shortcode_media": media]]
    )
    let context = try XCTUnwrap(String(data: contextData, encoding: .utf8))
    let wrapperData = try JSONSerialization.data(withJSONObject: ["contextJSON": context])
    let wrapper = try XCTUnwrap(String(data: wrapperData, encoding: .utf8))
    return "<script>bootstrap(\(wrapper))</script>"
  }
}
