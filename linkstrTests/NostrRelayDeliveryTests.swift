import Network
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

    // Relays that drop before finishing DM history don't end the initial restore, even if preferences finish.
    service.activeBackfillStates["preferences"] = .init(
      kind: .preferences, relayURL: normalized, page: RelayHistoryPage()
    )
    service.handleBackfillEOSE(relayURL: normalized, subscriptionID: "preferences")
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
    let relayURL = relay.url.absoluteString
    let secondRelayURL = "ws://127.0.0.1:2"
    service.beginFollowListQuery(relayURLs: [relayURL, secondRelayURL])
    let followSubID = service.followListSubscriptionID
    let receiver = service.makeRelayReceiver()
    for (id, reason) in [
      ("auth", "auth-required: sign in"), ("other", "error: shutting down"),
      (followSubID, "auth-required: sign in")
    ] {
      if id != followSubID {
        service.activeBackfillStates[id] = .init(
          kind: .recipient, relayURL: relayURL, page: RelayHistoryPage())
      }
      let closed = try JSONDecoder().decode(RelayResponse.self, from: Data(#"["CLOSED","\#(id)","\#(reason)"]"#.utf8))
      receiver.relay(relay, didReceive: closed)
    }
    receiver.finish()
    service.startReceiving(from: receiver)
    await service.receiveTask?.value
    XCTAssertEqual(Array(service.activeBackfillStates.keys), ["auth"])
    XCTAssertEqual(service.contactListLoadState, .loading)
    service.completeFollowListQuery(relayURL: relayURL, subscriptionID: followSubID)
    service.completeFollowListQuery(relayURL: secondRelayURL, subscriptionID: followSubID)
    XCTAssertEqual(service.contactListLoadState, .ready)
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
    service.onRelayStatus = { _, status, message in
      switch status {
      case .readOnly:
        if message?.contains("history") == true {
          // The next page can't start on a disconnected relay, so history ends incomplete while staying read-only.
          finished.append(delivered)
          receiver.finish()
        } else {
          acknowledgedAt = delivered.count
        }
      case .connected:
        XCTFail("incomplete history must not overwrite read-only relay status")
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

  func testCancelledPublishFailsImmediatelyWithoutLeavingPendingState() async throws {
    let relayServer = try await SilentWebSocketRelay.start()
    defer { relayServer.stop() }
    let service = NostrDMService()
    defer { service.stop() }
    let owner = try XCTUnwrap(Keypair())
    let connected = expectation(description: "loopback relay connected")
    connected.assertForOverFulfill = false
    service.start(
      keypair: owner,
      relayURLs: [relayServer.urlString],
      onIncoming: { _ in },
      onRelayStatus: { _, status, _ in
        if status == .connected { connected.fulfill() }
      }
    )
    await fulfillment(of: [connected], timeout: 5)

    let event = try wrappedPost(timestamp: 1, owner: owner, service: service)

    // Pre-cancelled task fails immediately without registering a batch.
    let preCancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await service.publishEventsAwaitingRelayAcceptance([event], timeoutSeconds: 30)
    }
    do {
      _ = try await preCancelled.value
      XCTFail("pre-cancelled publish must throw CancellationError")
    } catch is CancellationError {}
    XCTAssertTrue(service.pendingPublishContinuations.isEmpty)
    XCTAssertTrue(service.pendingPublishBatchTimeoutTasks.isEmpty)

    // In-flight task registers a batch and cleans up promptly via onCancel.
    let startedAt = Date.now
    let inFlight = Task {
      try await service.publishEventsAwaitingRelayAcceptance([event], timeoutSeconds: 30)
    }
    let registerDeadline = Date(timeIntervalSinceNow: 2)
    while service.pendingPublishContinuations.isEmpty, Date.now < registerDeadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(service.pendingPublishContinuations.count, 1)
    XCTAssertEqual(service.pendingPublishBatchTimeoutTasks.count, 1)

    inFlight.cancel()
    do {
      _ = try await inFlight.value
      XCTFail("cancelled in-flight publish must throw CancellationError")
    } catch is CancellationError {}

    XCTAssertLessThan(Date.now.timeIntervalSince(startedAt), 5)
    XCTAssertTrue(service.pendingPublishContinuations.isEmpty)
    XCTAssertTrue(service.pendingPublishBatchTimeoutTasks.isEmpty)
    XCTAssertTrue(service.publishAckTracker.cancelAll().isEmpty)
  }

  private func wrappedPost(timestamp: Int64, owner: Keypair, service: NostrDMService) throws -> GiftWrapEvent {
    let payload = NostrEventTestSupport.payload(.root, members: [], timestamp: timestamp)
    let rumor = try NostrEventTestSupport.rumor(payload, author: owner.publicKey)
    return try service.giftWrap(withRumor: rumor, toRecipient: owner.publicKey, signedBy: owner)
  }
}

private final class SilentWebSocketRelay: @unchecked Sendable {
  private(set) var urlString = ""
  private let listener: NWListener
  private let queue = DispatchQueue(label: "linkstrTests.SilentWebSocketRelay")
  private let lock = NSLock()
  private var connections: [NWConnection] = []

  private init(listener: NWListener) {
    self.listener = listener
  }

  static func start() async throws -> SilentWebSocketRelay {
    let parameters = NWParameters.tcp
    parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener = try NWListener(using: parameters)
    let relay = SilentWebSocketRelay(listener: listener)
    listener.newConnectionHandler = { [weak relay] connection in
      relay?.accept(connection)
    }
    let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          if let rawPort = listener.port?.rawValue {
            listener.stateUpdateHandler = nil
            continuation.resume(returning: rawPort)
          }
        case .failed(let error):
          listener.stateUpdateHandler = nil
          continuation.resume(throwing: error)
        case .cancelled:
          listener.stateUpdateHandler = nil
          continuation.resume(throwing: CancellationError())
        default:
          break
        }
      }
      listener.start(queue: relay.queue)
    }

    relay.urlString = "ws://127.0.0.1:\(port)"
    return relay
  }

  private func accept(_ connection: NWConnection) {
    lock.withLock { connections.append(connection) }
    connection.start(queue: queue)
    drainMessages(on: connection)
  }

  private func drainMessages(on connection: NWConnection) {
    connection.receiveMessage { [weak self] _, _, _, error in
      guard error == nil else { return }
      self?.drainMessages(on: connection)
    }
  }

  func stop() {
    listener.cancel()
    let active = lock.withLock {
      let current = connections
      connections.removeAll()
      return current
    }
    active.forEach { $0.cancel() }
  }
}
