import XCTest

@testable import linkstr

final class AsyncRequestCacheTests: XCTestCase {
  func testConcurrentRequestsShareWorkAndCancelledCallerDoesNotCancelResult() async {
    let cache = AsyncRequestCache<String, Int>(maximumCachedValueCount: 2)
    let loader = ControlledAsyncLoader(value: 42)

    let cancelledRequest = Task {
      await cache.value(for: "same") { await loader.load() }
    }
    await fulfillment(of: [loader.started], timeout: 2)

    let survivingStarted = expectation(description: "surviving request entered")
    let survivingRequest = Task {
      survivingStarted.fulfill()
      return await cache.value(for: "same") { await loader.load() }
    }
    await fulfillment(of: [survivingStarted], timeout: 2)
    await cache.invalidate("unrelated")
    cancelledRequest.cancel()
    await loader.finish()

    let cancelledValue = await cancelledRequest.value
    let survivingValue = await survivingRequest.value
    let cachedValue = await cache.value(for: "same") { await loader.load() }
    let callCount = await loader.currentCallCount()

    XCTAssertNil(cancelledValue)
    XCTAssertEqual(survivingValue, 42)
    XCTAssertEqual(cachedValue, 42)
    XCTAssertEqual(callCount, 1)
  }

  func testCancelledPlaybackAndInvalidatedRequestsCannotOverwriteFreshResults() async {
    enum Scenario: CaseIterable { case cancelPlayback, invalidatePlayback, invalidateShared }
    for scenario in Scenario.allCases {
      let cache = AsyncRequestCache<String, Int>(maximumCachedValueCount: 2)
      let loader = ControlledAsyncLoader(value: 1)
      @Sendable func request(_ load: @escaping @Sendable () async -> Int?) async -> Int? {
        if scenario == .invalidateShared { return await cache.value(for: "post", load: load) }
        return await cache.valueForCurrentTask(for: "post", load: load)
      }

      let first = Task { await request { await loader.load() } }
      await fulfillment(of: [loader.started], timeout: 2)
      if scenario == .cancelPlayback {
        first.cancel()
      } else {
        await cache.invalidate("post")
      }

      let refreshed = expectation(description: "fresh request completes independently")
      let second = Task {
        let value = await request { 2 }
        refreshed.fulfill()
        return value
      }
      await fulfillment(of: [refreshed], timeout: 2)
      await loader.finish()

      let stale = await first.value
      let fresh = await second.value
      let cached = await request { 3 }
      XCTAssertNil(stale, "\(scenario)")
      XCTAssertEqual(fresh, 2, "\(scenario)")
      XCTAssertEqual(cached, 2, "\(scenario)")
    }
  }

  func testConcurrentTwitterPreviewAndPlaybackKeepTheVideoAndCaptionInEitherOrder() async {
    let url = "https://video.twimg.com/clip.mp4"
    let poster = "https://pbs.twimg.com/thumbnail.jpg"
    let video = TwitterStatusResponseParser.mediaSummary(from: [
      "media_extended": [["type": "video", "url": url, "thumbnail_url": poster]]
    ])
    let caption = TwitterStatusResponseParser.mediaSummary(from: ["text": "finish", "user_name": "Jo"])
    for (slow, fast) in [(video, caption), (caption, video)] {
      let cache = AsyncRequestCache<String, TwitterStatusMediaSummary>(maximumCachedValueCount: 1)
      let loader = ControlledAsyncLoader(value: slow)
      let pending = Task {
        await cache.valueForCurrentTask(for: "status", merging: TwitterStatusMediaSummary.combining) {
          await loader.load()
        }
      }
      await fulfillment(of: [loader.started], timeout: 2)
      _ = await cache.valueForCurrentTask(for: "status") { fast }
      await loader.finish()

      let result = await pending.value
      let cached = await cache.valueForCurrentTask(for: "status") { nil }
      XCTAssertEqual(result?.hasVideo, true)
      XCTAssertEqual(result?.candidateURLs.map(\.absoluteString), [url])
      XCTAssertEqual(result?.preview?.title, "Jo")
      XCTAssertEqual(result?.preview?.bodyText, "finish")
      XCTAssertEqual(result?.preview?.imageURL?.absoluteString, poster)
      XCTAssertEqual(cached, result)
    }
  }

  func testCachedValuesStayWithinConfiguredLimit() async {
    let cache = AsyncRequestCache<String, Int>(maximumCachedValueCount: 2)

    _ = await cache.value(for: "first") { 1 }
    _ = await cache.value(for: "second") { 2 }
    _ = await cache.value(for: "third") { 3 }
    let retainedValue = await cache.value(for: "second") { 20 }
    let reloadedValue = await cache.value(for: "first") { 4 }

    XCTAssertEqual(retainedValue, 2)
    XCTAssertEqual(reloadedValue, 4)
  }
}

private actor ControlledAsyncLoader<Value: Sendable> {
  let started = XCTestExpectation(description: "load started")
  let value: Value
  private var callCount = 0
  private var isFinished = false
  private var finishWaiters: [CheckedContinuation<Void, Never>] = []

  init(value: Value) {
    self.value = value
  }

  func load() async -> Value {
    callCount += 1
    started.fulfill()
    if !isFinished {
      await withCheckedContinuation { finishWaiters.append($0) }
    }
    return value
  }

  func finish() {
    isFinished = true
    finishWaiters.forEach { $0.resume() }
    finishWaiters.removeAll()
  }

  func currentCallCount() -> Int {
    callCount
  }
}
