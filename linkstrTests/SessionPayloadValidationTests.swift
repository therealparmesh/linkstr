import XCTest

@testable import linkstr

final class SessionPayloadValidationTests: XCTestCase {
  func testSessionCreateValidationRequiresNameAndMembers() throws {
    let member = try TestKeyMaterialFactory.makePubkeyHex()
    func create(name: String, members: [String]) -> LinkstrPayload {
      LinkstrPayload(
        conversationID: "session", rootID: "op", kind: .sessionCreate, url: nil, note: nil,
        timestamp: 123, sessionName: name, memberPubkeys: members)
    }
    XCTAssertNoThrow(try create(name: "Friends", members: [member]).validated())
    XCTAssertThrowsError(try create(name: "  ", members: [member]).validated())
    XCTAssertThrowsError(try create(name: "Friends", members: []).validated())
  }

  func testReactionValidationRequiresPostEmojiAndState() {
    func reaction(post: String = "root", emoji: String?, active: Bool?) -> LinkstrPayload {
      LinkstrPayload(
        conversationID: "session", rootID: post, kind: .reaction, url: nil, note: nil,
        timestamp: 123, emoji: emoji, reactionActive: active)
    }
    XCTAssertNoThrow(try reaction(emoji: "👍", active: true).validated())
    XCTAssertNoThrow(try reaction(emoji: "👍", active: false).validated())
    XCTAssertThrowsError(try reaction(post: " ", emoji: "👍", active: true).validated())
    XCTAssertThrowsError(try reaction(emoji: nil, active: true).validated())
    XCTAssertThrowsError(try reaction(emoji: "👍", active: nil).validated())
  }

  func testDeletionRequiresANonblankIdentifier() {
    for kind in [LinkstrPayloadKind.rootDelete, .sessionDelete] {
      func deletion(id: String) -> LinkstrPayload {
        LinkstrPayload(conversationID: "session", rootID: id, kind: kind, url: nil, note: nil, timestamp: 123)
      }
      XCTAssertNoThrow(try deletion(id: "id").validated(), kind.rawValue)
      XCTAssertThrowsError(try deletion(id: "   ").validated(), kind.rawValue)
    }
  }

  func testMemberUpdatesDeduplicateKeysAndRejectInvalidLists() throws {
    let member = try TestKeyMaterialFactory.makePubkeyHex()
    func update(_ keys: [String]) -> LinkstrPayload {
      LinkstrPayload(
        conversationID: "session", rootID: "op", kind: .sessionMembers, url: nil, note: nil,
        timestamp: 123, memberPubkeys: keys)
    }
    let duplicate = update([member, member])
    XCTAssertNoThrow(try duplicate.validated())
    XCTAssertEqual(duplicate.normalizedMemberPubkeys(), [member])
    XCTAssertThrowsError(try update([]).validated())
    XCTAssertThrowsError(try update([member, "not-a-pubkey"]).validated())
  }
}
