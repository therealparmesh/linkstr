import XCTest

@testable import linkstr

final class ContactKeyParserTests: XCTestCase {
  func testExtractNPubFromSupportedInputShapes() throws {
    let npub = try TestKeyMaterialFactory.makeNPub()
    let uppercase = npub.uppercased()
    let invalidChecksum = String(npub.dropLast()) + (npub.last == "q" ? "p" : "q")
    XCTAssertNil(ContactKeyParser.extractNPub(from: invalidChecksum))

    let cases = [
      ("raw value", npub),
      ("uppercase raw value", uppercase),
      ("nostr prefix", "nostr:\(npub)"),
      ("uppercase nostr prefix", "NOSTR:\(uppercase)"),
      ("query item", "https://example.com/add?npub=\(npub)"),
      ("uppercase query item", "https://example.com/add?npub=\(uppercase)"),
      ("freeform text", "Add this contact: \(npub) thanks"),
      ("uppercase freeform text", "Add this contact: \(uppercase) thanks"),
      ("valid token after invalid checksum token", "bad \(invalidChecksum) good \(npub)")
    ]

    for (label, input) in cases {
      XCTAssertEqual(ContactKeyParser.extractNPub(from: input), npub, label)
    }
  }

  func testExtractNPubRejectsInvalidInput() throws {
    let npub = try TestKeyMaterialFactory.makeNPub()
    let mixedCase = "N" + String(npub.dropFirst())
    XCTAssertNil(ContactKeyParser.extractNPub(from: ""))
    XCTAssertNil(ContactKeyParser.extractNPub(from: "not-an-npub"))
    XCTAssertNil(ContactKeyParser.extractNPub(from: "nostr:npub1invalid"))
    XCTAssertNil(ContactKeyParser.extractNPub(from: mixedCase))
  }
}
