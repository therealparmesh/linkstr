import XCTest

@testable import linkstr

extension SocialPostParserTests {
  func testTikTokPreviewTrimsTitleAndAuthor() {
    let preview = SocialPostHTMLParser.tikTokPreview(from: [
      "type": "video", "title": "  a clip #comedy #fyp  \n", "author_name": "  Author  "
    ])
    XCTAssertEqual(preview, SocialPostPreview(bodyText: "a clip #comedy #fyp", authorName: "Author", imageURL: nil))
  }

  func testTikTokPreviewKeepsEachAvailableFieldIndependently() throws {
    let image = try XCTUnwrap(URL(string: "https://cdn.example.org/poster.jpg"))
    XCTAssertEqual(
      SocialPostHTMLParser.tikTokPreview(from: ["title": "a clip"]),
      SocialPostPreview(bodyText: "a clip", authorName: nil, imageURL: nil))
    XCTAssertEqual(
      SocialPostHTMLParser.tikTokPreview(from: ["author_name": "Author"]),
      SocialPostPreview(bodyText: nil, authorName: "Author", imageURL: nil))
    XCTAssertEqual(
      SocialPostHTMLParser.tikTokPreview(from: ["thumbnail_url": image.absoluteString]),
      SocialPostPreview(bodyText: nil, authorName: nil, imageURL: image))
  }

  func testTikTokPreviewRejectsMissingOrUnusableMetadata() {
    for json: [String: Any] in [
      [:], ["title": "", "author_name": "   "], ["title": 12345, "author_name": true],
      ["thumbnail_url": "http://example.org/poster.jpg"]
    ] {
      XCTAssertNil(SocialPostHTMLParser.tikTokPreview(from: json), "\(json)")
    }
  }
}
