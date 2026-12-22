import Foundation

extension SocialURLHeuristics {
  enum YouTubeTarget {
    case video(String)
    case playlist(String)
  }

  static func youtubeTarget(from sourceURL: URL) -> YouTubeTarget? {
    guard isYouTubeHost(sourceURL) else { return nil }

    let parts = sourceURL.pathComponents
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
      .filter { !$0.isEmpty }
    let host = normalizedHost(for: sourceURL) ?? ""

    let rawID: String?
    if hostMatches(host, domain: "youtu.be") {
      rawID = parts.first
    } else if parts.first?.lowercased() == "embed",
      parts.count == 1 || parts[1].lowercased() == "videoseries"
    {
      let items = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false)?.queryItems
      let type = items?.first(where: { $0.name == "listType" })?.value
      guard parts.count > 1 || type == nil || type == "playlist",
        let list = items?.first(where: { $0.name == "list" })?.value,
        !list.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { return nil }
      return .playlist(list)
    } else if let first = parts.first?.lowercased(),
      ["shorts", "embed", "live", "v"].contains(first), parts.count >= 2
    {
      rawID = parts[1]
    } else if parts.first?.lowercased() == "watch" {
      rawID =
        URLComponents(url: sourceURL, resolvingAgainstBaseURL: false)?.queryItems?
        .first(where: { $0.name.caseInsensitiveCompare("v") == .orderedSame })?.value
    } else {
      rawID = nil
    }

    guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines),
      id.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil
    else {
      return nil
    }
    return .video(id)
  }

  static func tikTokPostID(from sourceURL: URL) -> String? {
    tikTokPostIDFromPath(sourceURL) ?? tikTokPostIDQueryItem(in: sourceURL)?.value
  }

  static func tikTokPostIDFromPath(_ sourceURL: URL) -> String? {
    let parts = sourceURL.pathComponents
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
      .filter { !$0.isEmpty }

    if parts.count >= 3,
      parts[0].caseInsensitiveCompare("player") == .orderedSame,
      parts[1].caseInsensitiveCompare("v1") == .orderedSame,
      let id = normalizedTikTokPostID(parts[2])
    {
      return id
    }

    if let postIndex = parts.firstIndex(where: {
      $0.caseInsensitiveCompare("video") == .orderedSame
        || $0.caseInsensitiveCompare("photo") == .orderedSame
    }), postIndex + 1 < parts.count,
      let id = normalizedTikTokPostID(parts[postIndex + 1])
    {
      return id
    }
    return nil
  }

  private static func normalizedTikTokPostID(_ rawValue: String) -> String? {
    let digits = rawValue.filter(\.isNumber)
    return digits.count >= 8 ? digits : nil
  }

  static func tikTokPostIDQueryItem(in url: URL) -> URLQueryItem? {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let queryItems = components.queryItems
    else { return nil }

    for item in queryItems where tikTokPostIDQueryKeys.contains(item.name.lowercased()) {
      if let id = normalizedTikTokPostID(item.value ?? "") {
        return URLQueryItem(name: item.name.lowercased(), value: id)
      }
    }
    return nil
  }

  static func tikTokPostID(fromCandidateURL url: URL) -> String? {
    if let id = tikTokPostID(from: url) { return id }

    let raw = url.absoluteString

    for regex in tikTokPostPatterns {
      let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
      guard let match = regex.firstMatch(in: raw, range: nsRange), match.numberOfRanges > 1,
        let range = Range(match.range(at: 1), in: raw)
      else { continue }
      return String(raw[range])
    }

    return nil
  }

  static func instagramPostID(from sourceURL: URL) -> String? {
    if let post = instagramPostPath(for: sourceURL) { return post.shortcode }

    guard let components = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false),
      let queryItems = components.queryItems
    else { return nil }

    for key in ["shortcode", "media_id"] {
      if let value = queryItems.first(where: { $0.name.lowercased() == key })?.value,
        let token = normalizedToken(value, minLength: 5, allowDigitsOnly: false)
      {
        return token
      }
    }

    return nil
  }

  static func instagramPostID(fromCandidateURL url: URL) -> String? {
    if let postID = instagramPostID(from: url) { return postID }

    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    if let key = items?.first(where: { $0.name.lowercased() == "ig_cache_key" })?.value,
      let token = tokenFromRegex(igCacheKeyPattern, in: key)
    {
      return token
    }
    if let value = items?.first(where: { $0.name.lowercased() == "item_id" })?.value,
      let token = normalizedToken(value, minLength: 5, allowDigitsOnly: false)
    {
      return token
    }

    // A nested permalink can identify a candidate, but /reels/audio/ is a collection.
    guard let token = tokenFromRegex(instagramPostPattern, in: url.absoluteString),
      token.lowercased() != "audio"
    else { return nil }
    return token
  }

  static func instagramCanonicalURL(for sourceURL: URL) -> URL? {
    guard isInstagramHost(sourceURL), let post = instagramPostPath(for: sourceURL) else { return nil }
    return URL(string: "https://www.instagram.com/\(post.marker)/\(post.shortcode)/")
  }

  static func instagramPostPath(for sourceURL: URL) -> (marker: String, shortcode: String)? {
    let rawParts = sourceURL.pathComponents
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
      .filter { !$0.isEmpty }

    for (index, part) in rawParts.enumerated() {
      let lower = part.lowercased()
      guard ["reel", "reels", "p", "tv"].contains(lower), index + 1 < rawParts.count else {
        continue
      }
      guard let shortcode = normalizedToken(rawParts[index + 1], minLength: 5, allowDigitsOnly: false) else {
        continue
      }
      let marker = (lower == "reels") ? "reel" : lower
      if marker == "reel", shortcode.lowercased() == "audio" { return nil }
      return (marker, shortcode)
    }

    return nil
  }

  static func facebookVideoID(from sourceURL: URL) -> String? {
    if let id = pathToken(
      in: sourceURL,
      markers: ["reel", "reels", "videos", "v", "r"],
      minLength: 6,
      allowDigitsOnly: true
    ) {
      return id
    }

    let parts = sourceURL.pathComponents
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
      .filter { !$0.isEmpty }
    if let videosIndex = parts.firstIndex(where: {
      $0.caseInsensitiveCompare("videos") == .orderedSame
    }) {
      for part in parts.dropFirst(videosIndex + 1).reversed() {
        if let id = normalizedToken(part, minLength: 6, allowDigitsOnly: true) {
          return id
        }
      }
    }

    guard let components = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false),
      let queryItems = components.queryItems
    else { return nil }

    for key in ["v", "video_id", "story_fbid"] {
      if let value = queryItems.first(where: { $0.name.lowercased() == key })?.value,
        let id = normalizedToken(value, minLength: 6, allowDigitsOnly: true)
      {
        return id
      }
    }

    return nil
  }

  static func facebookVideoID(fromCandidateURL url: URL) -> String? {
    if let id = facebookVideoID(from: url) { return id }

    if let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
      for key in ["item_id", "group_id"] {
        if let value = queryItems.first(where: { $0.name.lowercased() == key })?.value,
          let id = normalizedToken(value, minLength: 6, allowDigitsOnly: true)
        {
          return id
        }
      }
    }

    if let id = tokenFromRegex(facebookVideoPattern, in: url.absoluteString) {
      return id
    }

    return nil
  }
}
