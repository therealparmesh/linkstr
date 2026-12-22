import Darwin
import Foundation

enum LinkstrURLValidator {
  static func normalizedWebURL(from rawValue: String) -> String? {
    validatedWebURL(from: rawValue)?.absoluteString
  }

  static func validatedWebURL(from rawValue: String, allowLegacyCredentials: Bool = false) -> URL? {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let candidate = candidateWebURLString(from: trimmed)

    guard let components = URLComponents(string: candidate),
      let scheme = components.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      allowLegacyCredentials || (components.user == nil && components.password == nil),
      components.rangeOfPort == nil || (1...65535).contains(components.port ?? 0),
      let canonicalURL = components.url,
      let canonicalHost = canonicalURL.host?.lowercased(),
      isCredibleWebHost(canonicalHost)
    else {
      return nil
    }

    return canonicalURL
  }

  private static func candidateWebURLString(from value: String) -> String {
    let lowercased = value.lowercased()
    if lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://") {
      return value
    }

    if value.hasPrefix("//") {
      return "https:\(value)"
    }

    if value.hasPrefix("[") {
      return "https://\(value)"
    }

    let authorityLikeSegment = value.prefix { character in
      character != "/" && character != "?" && character != "#"
    }

    if let colonIndex = authorityLikeSegment.firstIndex(of: ":") {
      let prefix = String(authorityLikeSegment[..<colonIndex]).lowercased()
      if prefix == "localhost" || prefix.contains(".") {
        return "https://\(value)"
      }
      return value
    }

    return "https://\(value)"
  }

  private static func isCredibleWebHost(_ host: String) -> Bool {
    let normalizedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    guard !normalizedHost.isEmpty else { return false }

    if normalizedHost == "localhost" {
      return true
    }

    if isIPv4Literal(normalizedHost) || isIPv6Literal(normalizedHost) {
      return true
    }

    return hasValidDomainLabels(normalizedHost)
  }

  static func hasValidDomainLabels(_ host: String) -> Bool {
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count >= 2 else { return false }

    return labels.allSatisfy { label in
      guard let first = label.first, let last = label.last else { return false }
      guard first != "-", last != "-" else { return false }
      return label.allSatisfy { character in
        character.isLetter || character.isNumber || character == "-"
      }
    }
  }

  private static func isIPv4Literal(_ value: String) -> Bool {
    var address = in_addr()
    return value.withCString { inet_pton(AF_INET, $0, &address) == 1 }
  }

  private static func isIPv6Literal(_ value: String) -> Bool {
    var address = in6_addr()
    return value.withCString { inet_pton(AF_INET6, $0, &address) == 1 }
  }
}
