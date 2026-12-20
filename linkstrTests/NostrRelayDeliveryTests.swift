import NostrSDK
import XCTest

@testable import linkstr

@MainActor
final class NostrRelayDeliveryTests: XCTestCase {
  func testInvalidRelayDoesNotBlockOtherConnectionsOrInitialHistory() throws {
    let service = NostrDMService()
    defer { service.stop() }
    let saved = "WS://127.0.0.1:1/Case?token=Ab%2FZ"
    let normalized = "ws://127.0.0.1:1/Case?token=Ab%2FZ"
    let other = "ws://127.0.0.1:1/other"
    let invalid = ["ws://[broken", "http://127.0.0.1:1"]
    var statuses: [String: RelayHealthStatus] = [:]
    var completed = 0
    service.start(
      keypair: try XCTUnwrap(Keypair()), relayURLs: invalid + [saved, other],
      onIncoming: { _ in }, onRelayStatus: { url, status, _ in statuses[url] = status },
      onInitialBackfillComplete: { completed += 1 })

    let pool = try XCTUnwrap(service.relayPool)
    XCTAssertEqual(Set(pool.relays.map { $0.url.absoluteString }), [normalized, other])
    for address in invalid { XCTAssertEqual(statuses[address], .failed) }
    service.onRelayStatus?(normalized, .connected, nil)
    XCTAssertEqual(statuses[saved], .connected)

    // Relays that drop before finishing history don't end the initial restore.
    service.cancelHistory(relayURL: normalized)
    service.cancelHistory(relayURL: other)
    service.notifyInitialBackfillCompletionIfNeeded()
    XCTAssertEqual(completed, 0)
    service.activeBackfillStates["history"] = .init(kind: .recipient, relayURL: other, page: RelayHistoryPage())
    service.handleBackfillEOSE(relayURL: other, subscriptionID: "history")
    XCTAssertEqual(completed, 1)
  }

  func testHistoryClosedForAuthenticationWaitsForAuthentication() async throws {
    let service = NostrDMService()
    service.keypair = try XCTUnwrap(Keypair())
    let relay = try Relay(url: XCTUnwrap(URL(string: "ws://127.0.0.1:1")))
    service.relayPool = RelayPool(relays: [relay])
    defer { service.stop() }
    let receiver = service.makeRelayReceiver()
    for (id, reason) in [("auth", "auth-required: sign in"), ("other", "error: shutting down")] {
      service.activeBackfillStates[id] = .init(
        kind: .recipient, relayURL: relay.url.absoluteString, page: RelayHistoryPage())
      let closed = try JSONDecoder().decode(RelayResponse.self, from: Data(#"["CLOSED","\#(id)","\#(reason)"]"#.utf8))
      receiver.relay(relay, didReceive: closed)
    }
    receiver.finish()
    service.startReceiving(from: receiver)
    await service.receiveTask?.value
    XCTAssertEqual(Array(service.activeBackfillStates.keys), ["auth"])
  }

  func testHistoryStaysOrderedWithoutDelayingSendAcknowledgments() async throws {
    let service = NostrDMService()
    let owner = try XCTUnwrap(Keypair())
    service.keypair = owner
    let relay = try Relay(url: XCTUnwrap(URL(string: "ws://127.0.0.1:1")))
    service.relayPool = RelayPool(relays: [relay])
    defer { service.stop() }
    let subscriptionID = "linkstr-backfill-order"
    service.activeBackfillStates[subscriptionID] = NostrDMService.BackfillState(
      kind: .recipient, relayURL: relay.url.absoluteString, page: RelayHistoryPage())
    let receiver = service.makeRelayReceiver()
    var delivered: [Int64] = []
    var finished: [[Int64]] = []
    var acknowledgedAt: Int?
    let acknowledgment = try JSONDecoder().decode(
      RelayResponse.self, from: Data(#"["OK","send",false,"restricted: read only"]"#.utf8))
    service.onRelayStatus = { _, status, _ in
      switch status {
      case .readOnly:
        acknowledgedAt = delivered.count
      case .connected:
        // The next page can't start on a disconnected relay, so history ends incomplete.
        finished.append(delivered)
        receiver.finish()
      default:
        break
      }
    }
    service.onIncoming = {
      delivered.append($0.payload.timestamp)
      if delivered.count == 1 { receiver.relay(relay, didReceive: acknowledgment) }
    }
    for timestamp in 1...64 {
      let wrap = try wrappedPost(timestamp: Int64(timestamp), owner: owner, service: service)
      receiver.relay(relay, didReceive: RelayResponse.event(subscriptionId: subscriptionID, event: wrap))
    }
    receiver.relay(relay, didReceive: RelayResponse.eose(subscriptionId: subscriptionID))
    service.startReceiving(from: receiver)
    await service.receiveTask?.value
    XCTAssertEqual(delivered, Array(1...64).map(Int64.init))
    XCTAssertEqual(finished, [delivered])
    XCTAssertLessThan(try XCTUnwrap(acknowledgedAt), delivered.count)
  }

  func testStoppingDiscardsQueuedEventsAndResumeRetainsOnlySameAccountHistory() async throws {
    let service = NostrDMService()
    let owner = try XCTUnwrap(Keypair())
    let other = try XCTUnwrap(Keypair())
    service.keypair = owner
    let relay = try Relay(url: XCTUnwrap(URL(string: "ws://127.0.0.1:1")))
    service.relayPool = RelayPool(relays: [relay])
    defer { service.stop() }
    service.liveSubscriptions["live"] = .init(relayURL: relay.url.absoluteString, isReplaying: false)
    let first = try wrappedPost(timestamp: 1, owner: owner, service: service)
    let second = try wrappedPost(timestamp: 2, owner: owner, service: service)
    let receiver = service.makeRelayReceiver()
    var delivered: [Int64] = []
    service.onIncoming = { message in
      delivered.append(message.payload.timestamp)
      service.stop(clearHistory: false)
    }
    for wrap in [first, second] {
      receiver.relay(relay, didReceive: RelayResponse.event(subscriptionId: "live", event: wrap))
    }
    service.startReceiving(from: receiver)
    let task = service.receiveTask
    await task?.value
    XCTAssertEqual(delivered, [1])

    service.start(
      keypair: owner, relayURLs: [], onIncoming: { delivered.append($0.payload.timestamp) },
      onRelayStatus: { _, _, _ in })
    try await NostrEventTestSupport.deliver(first, to: service)
    try await NostrEventTestSupport.deliver(second, to: service)
    XCTAssertEqual(delivered, [1, 2])

    service.start(
      keypair: other, relayURLs: [], onIncoming: { _ in XCTFail("wrong account") },
      onRelayStatus: { _, _, _ in })
    try await NostrEventTestSupport.deliver(first, to: service)
    service.start(
      keypair: owner, relayURLs: [], onIncoming: { delivered.append($0.payload.timestamp) },
      onRelayStatus: { _, _, _ in })
    try await NostrEventTestSupport.deliver(first, to: service)
    XCTAssertEqual(delivered, [1, 2, 1])
  }

  private func wrappedPost(timestamp: Int64, owner: Keypair, service: NostrDMService) throws -> GiftWrapEvent {
    let payload = NostrEventTestSupport.payload(.root, members: [], timestamp: timestamp)
    let rumor = try NostrEventTestSupport.rumor(payload, author: owner.publicKey)
    return try service.giftWrap(withRumor: rumor, toRecipient: owner.publicKey, signedBy: owner)
  }
}
