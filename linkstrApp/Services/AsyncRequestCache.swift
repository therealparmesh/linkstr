import Foundation

enum CacheLimits {
  static let maximumEntryCount = 200
}

actor AsyncRequestCache<Key: Hashable & Sendable, Value: Sendable> {
  private let maximumCachedValueCount: Int
  private let shouldCache: @Sendable (Value) -> Bool
  private var cachedValues: [Key: Value] = [:]
  private var cachedValueOrder: [Key] = []
  private var inFlightRequests: [Key: Task<Value?, Never>] = [:]
  private var activeLoads: [Key: Set<UUID>] = [:]

  init(
    maximumCachedValueCount: Int = 0,
    shouldCache: @escaping @Sendable (Value) -> Bool = { _ in true }
  ) {
    self.maximumCachedValueCount = max(0, maximumCachedValueCount)
    self.shouldCache = shouldCache
  }

  func value(
    for key: Key,
    load: @escaping @Sendable () async -> Value?
  ) async -> Value? {
    guard !Task.isCancelled else { return nil }

    if let cachedValue = cachedValues[key] {
      return cachedValue
    }

    if let request = inFlightRequests[key] {
      let value = await request.value
      return Task.isCancelled || request.isCancelled ? nil : value
    }

    let request = Task { await load() }
    inFlightRequests[key] = request
    let value = await request.value
    guard !request.isCancelled else { return nil }
    inFlightRequests[key] = nil

    cache(value, for: key)
    return Task.isCancelled ? nil : value
  }

  // Playback requests have independent deadlines and must inherit their caller’s cancellation.
  func valueForCurrentTask(
    for key: Key,
    merging: @Sendable (Value, Value) -> Value = { _, latest in latest },
    load: @Sendable () async -> Value?
  ) async -> Value? {
    guard !Task.isCancelled else { return nil }
    if let cached = cachedValues[key] { return cached }

    let id = UUID()
    activeLoads[key, default: []].insert(id)
    let value = await load()
    guard activeLoads[key]?.remove(id) != nil else { return nil }
    if activeLoads[key]?.isEmpty == true { activeLoads[key] = nil }
    guard !Task.isCancelled, let value else { return nil }
    let result = cachedValues[key].map { merging($0, value) } ?? value
    cache(result, for: key)
    return result
  }

  func invalidate(_ key: Key) {
    activeLoads[key] = nil
    inFlightRequests.removeValue(forKey: key)?.cancel()
    if cachedValues.removeValue(forKey: key) != nil {
      cachedValueOrder.removeAll { $0 == key }
    }
  }

  private func cache(_ value: Value?, for key: Key) {
    guard let value, maximumCachedValueCount > 0, shouldCache(value) else { return }
    if cachedValues.updateValue(value, forKey: key) == nil {
      cachedValueOrder.append(key)
    }

    if cachedValues.count > maximumCachedValueCount {
      cachedValues.removeValue(forKey: cachedValueOrder.removeFirst())
    }
  }
}
