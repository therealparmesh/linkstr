import XCTest

@testable import linkstr

final class SessionMembershipTimelineBuilderTests: XCTestCase {
  func testChangesHideBaselineSnapshotAndKeepLaterTransitions() {
    let baseline = Date(timeIntervalSince1970: 100)
    let removedAt = Date(timeIntervalSince1970: 130)
    let addedAt = Date(timeIntervalSince1970: 140)

    let changes = SessionMembershipTimelineBuilder.changes(
      from: [
        .init(memberPubkey: "alice", startAt: baseline, endAt: removedAt),
        // The winning update kept Alice in the session at the same instant.
        .init(memberPubkey: "alice", startAt: removedAt, endAt: nil),
        .init(memberPubkey: "bob", startAt: baseline, endAt: removedAt),
        .init(memberPubkey: "bob", startAt: Date(timeIntervalSince1970: 105), endAt: nil),
        // Two devices observed the same membership at different times.
        .init(memberPubkey: "bob", startAt: Date(timeIntervalSince1970: 110), endAt: removedAt),
        .init(memberPubkey: "carol", startAt: addedAt, endAt: nil)
      ]
    )

    XCTAssertEqual(
      changes,
      [
        .init(memberPubkey: "bob", timestamp: removedAt, kind: .left),
        .init(memberPubkey: "carol", timestamp: addedAt, kind: .joined)
      ]
    )
  }

  func testChangesEmitLeaveAndRejoinForSameMemberAfterBaseline() {
    let baseline = Date(timeIntervalSince1970: 100)
    let removedAt = Date(timeIntervalSince1970: 120)
    let readdedAt = Date(timeIntervalSince1970: 150)

    let changes = SessionMembershipTimelineBuilder.changes(
      from: [
        .init(memberPubkey: "alice", startAt: baseline, endAt: nil),
        .init(memberPubkey: "bob", startAt: baseline, endAt: removedAt),
        .init(memberPubkey: "bob", startAt: readdedAt, endAt: nil)
      ]
    )

    XCTAssertEqual(
      changes,
      [
        .init(memberPubkey: "bob", timestamp: removedAt, kind: .left),
        .init(memberPubkey: "bob", timestamp: readdedAt, kind: .joined)
      ]
    )
  }
}
