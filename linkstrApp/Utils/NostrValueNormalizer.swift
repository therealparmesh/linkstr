import Foundation
import NostrSDK

enum NostrValueNormalizer {
  static func timestamp(_ date: Date) -> Int64? {
    Int64(exactly: date.timeIntervalSince1970.rounded(.towardZero))
  }

  static func normalizedEventID(_ candidate: String?) -> String? {
    guard let candidate else { return nil }
    let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  static func normalizedPubkeyHex(_ candidate: String) -> String? {
    normalizedPublicKey(candidate)?.hex
  }

  private static func normalizedPublicKey(_ candidate: String) -> PublicKey? {
    PublicKey(hex: candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
  }

  static func normalizedPubkeyHex(fromAnyPublicKeyString candidate: String) -> String? {
    let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
    if let publicKey = PublicKey(npub: trimmed) {
      return publicKey.hex
    }
    return normalizedPubkeyHex(trimmed)
  }

  static func dedupedNormalizedPubkeyHexes(_ candidates: [String]) -> [String] {
    var normalized: [String] = []
    var seen = Set<String>()
    var seenCandidates = Set<String>()

    for candidate in candidates where seenCandidates.insert(candidate).inserted {
      guard let normalizedHex = normalizedPubkeyHex(candidate) else { continue }
      guard seen.insert(normalizedHex).inserted else { continue }
      normalized.append(normalizedHex)
    }

    return normalized
  }

  static func validatedNormalizedPubkeyHexes(_ candidates: [String]) -> [String]? {
    validatedPublicKeys(candidates)?.map(\.hex)
  }

  static func validatedPublicKeys(_ candidates: [String]) -> [PublicKey]? {
    var keys: [PublicKey] = []
    var seen = Set<String>()

    for candidate in candidates {
      guard let key = normalizedPublicKey(candidate) else { return nil }
      guard seen.insert(key.hex).inserted else { continue }
      keys.append(key)
    }

    return keys
  }

  static func dedupedNormalizedEventIDs(_ candidates: [String]) -> [String] {
    var normalized: [String] = []
    var seen = Set<String>()

    for candidate in candidates {
      guard let normalizedEventID = normalizedEventID(candidate) else { continue }
      guard seen.insert(normalizedEventID).inserted else { continue }
      normalized.append(normalizedEventID)
    }

    return normalized
  }

  // NIP-01 resolves equal timestamps by the lowest event ID.
  static func shouldApplyReplaceableEvent(
    currentUpdatedAt: Date?, currentEventID: String?, incomingUpdatedAt: Date, incomingEventID: String?
  ) -> Bool {
    guard let currentUpdatedAt else { return true }
    if incomingUpdatedAt != currentUpdatedAt { return incomingUpdatedAt > currentUpdatedAt }
    guard let incomingToken = normalizedEventID(incomingEventID) else { return false }
    guard let currentToken = normalizedEventID(currentEventID) else { return true }
    return incomingToken < currentToken
  }

  static func shouldApplyStateUpdate(
    currentUpdatedAt: Date?,
    currentEventID: String?,
    incomingUpdatedAt: Date,
    incomingEventID: String?
  ) -> Bool {
    guard let currentUpdatedAt else { return true }
    if incomingUpdatedAt > currentUpdatedAt { return true }
    if incomingUpdatedAt < currentUpdatedAt { return false }

    guard let incomingToken = normalizedEventID(incomingEventID) else {
      return false
    }

    guard let currentToken = normalizedEventID(currentEventID) else {
      return true
    }
    return incomingToken > currentToken
  }
}

extension Tag {
  // The SDK exposes Codable but keeps its initializer for arbitrary tag names internal.
  static func custom(name: String, value: String) throws -> Tag {
    try JSONDecoder().decode(Tag.self, from: JSONEncoder().encode([name, value]))
  }
}
