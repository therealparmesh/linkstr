import Foundation
import NostrSDK

enum ContactKeyParser {
  private static let npubRegex: NSRegularExpression = {
    do {
      return try NSRegularExpression(
        pattern: #"npub1[023456789acdefghjklmnpqrstuvwxyz]{20,}"#,
        options: .caseInsensitive
      )
    } catch {
      fatalError("Invalid regex: \(error)")
    }
  }()

  static func publicKeyHex(from input: String) -> String? {
    NostrValueNormalizer.normalizedPubkeyHex(fromAnyPublicKeyString: extractNPub(from: input) ?? input)
  }

  static func extractNPub(from raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    if let valid = validatedNPub(trimmed) {
      return valid
    }

    let withoutPrefix = trimmed.replacingOccurrences(
      of: "nostr:",
      with: "",
      options: [.caseInsensitive, .anchored]
    )
    if let valid = validatedNPub(withoutPrefix) {
      return valid
    }

    let nsRange = NSRange(withoutPrefix.startIndex..<withoutPrefix.endIndex, in: withoutPrefix)
    for match in npubRegex.matches(in: withoutPrefix, range: nsRange) {
      guard let range = Range(match.range, in: withoutPrefix) else { continue }
      if let valid = validatedNPub(String(withoutPrefix[range])) {
        return valid
      }
    }

    if let components = URLComponents(string: trimmed) {
      for item in components.queryItems ?? [] where item.name.lowercased() == "npub" {
        if let value = item.value, let valid = validatedNPub(value) {
          return valid
        }
      }
    }

    return nil
  }

  private static func validatedNPub(_ candidate: String) -> String? {
    guard candidate == candidate.lowercased() || candidate == candidate.uppercased() else {
      return nil
    }
    let normalized = candidate.lowercased()
    return PublicKey(npub: normalized) != nil ? normalized : nil
  }
}
