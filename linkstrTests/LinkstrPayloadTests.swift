import XCTest

@testable import linkstr

final class LinkstrPayloadTests: XCTestCase {
  func testRootPayloadValidationRequiresValidURL() {
    let valid = LinkstrPayload(
      conversationID: "c1",
      rootID: "r1",
      kind: .root,
      url: "https://example.com",
      note: "note",
      timestamp: 123
    )
    XCTAssertNoThrow(try valid.validated())

    let invalid = LinkstrPayload(
      conversationID: "c1",
      rootID: "r1",
      kind: .root,
      url: nil,
      note: nil,
      timestamp: 123
    )
    XCTAssertThrowsError(try invalid.validated())

    let invalidScheme = LinkstrPayload(
      conversationID: "c1",
      rootID: "r1",
      kind: .root,
      url: "ftp://example.com/video.mp4",
      note: nil,
      timestamp: 123
    )
    XCTAssertThrowsError(try invalidScheme.validated())
  }

  func testDecodeWithoutTimestampBackfillsNow() throws {
    let json = """
      {
        "conversation_id": "conversation",
        "root_id": "root",
        "kind": "root",
        "url": "https://example.com"
      }
      """
    let before = Int64(Date.now.timeIntervalSince1970) - 1
    let payload = try JSONDecoder().decode(LinkstrPayload.self, from: Data(json.utf8))
    let after = Int64(Date.now.timeIntervalSince1970) + 1

    XCTAssertGreaterThanOrEqual(payload.timestamp, before)
    XCTAssertLessThanOrEqual(payload.timestamp, after)
    XCTAssertEqual(payload.kind, .root)
    XCTAssertEqual(payload.url, "https://example.com")
  }

  func testNormalizedWebURLAcceptsHTTPHTTPSAndMissingScheme() {
    XCTAssertEqual(
      LinkstrURLValidator.normalizedWebURL(from: " https://example.com/path?q=1 "),
      "https://example.com/path?q=1"
    )
    XCTAssertEqual(
      LinkstrURLValidator.normalizedWebURL(from: "http://example.com"),
      "http://example.com"
    )
    XCTAssertEqual(
      LinkstrURLValidator.normalizedWebURL(from: "example.com/path?q=1"),
      "https://example.com/path?q=1"
    )
    XCTAssertEqual(
      LinkstrURLValidator.normalizedWebURL(from: "x.com/i/status/20"),
      "https://x.com/i/status/20"
    )
  }

  func testNormalizedWebURLRejectsUnsupportedOrMalformedValues() {
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "ftp://example.com/file"))
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "mailto:test@example.com"))
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "https://"))
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "https://https://example.com"))
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "https://foo"))
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "not-a-url"))
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "maya@example.org"))
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "https://user:password@example.org"))
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "example.org:99999"))
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: "https://example.org:99999999999999999999"))
    XCTAssertEqual(
      LinkstrURLValidator.normalizedWebURL(from: "example.org:8443/watch?url=https://t.me/channel/1"),
      "https://example.org:8443/watch?url=https://t.me/channel/1"
    )
    XCTAssertNil(LinkstrURLValidator.normalizedWebURL(from: ""))
  }
}
