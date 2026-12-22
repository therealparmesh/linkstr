import Foundation

enum URLClassifier {
  enum MediaStrategy: Equatable {
    case extractionPreferred(embedURL: URL)
    case embedOnly(embedURL: URL)
    case directVideo
    case link

    var allowsLocalPlaybackToggle: Bool {
      if case .extractionPreferred = self {
        return true
      }
      return false
    }
  }

  static func classify(_ urlString: String) -> LinkType {
    guard let parsedURL = URL(string: urlString) else {
      return .generic
    }
    return classify(parsedURL)
  }

  static func classify(_ url: URL) -> LinkType {
    if SocialURLHeuristics.isTikTokHost(url) { return .tiktok }
    if SocialURLHeuristics.isInstagramHost(url) { return .instagram }
    if SocialURLHeuristics.isFacebookHost(url) { return .facebook }
    if SocialURLHeuristics.isYouTubeHost(url) { return .youtube }
    if SocialURLHeuristics.isRumbleHost(url) { return .rumble }
    if SocialURLHeuristics.isTwitterHost(url) { return .twitter }
    if TelegramPost.id(for: url) != nil { return .telegram }
    return .generic
  }

  static func mediaStrategy(for urlString: String?) -> MediaStrategy {
    guard let urlString, let url = URL(string: urlString) else {
      return .link
    }
    return mediaStrategy(for: url)
  }

  static func mediaStrategy(for url: URL) -> MediaStrategy {
    switch classify(url) {
    case .tiktok:
      guard SocialURLHeuristics.isTikTokPostURL(url) else { return .link }
      let embed = tikTokEmbedURL(for: url) ?? url
      return SocialURLHeuristics.isTikTokPhotoURL(url)
        ? .embedOnly(embedURL: embed) : .extractionPreferred(embedURL: embed)
    case .facebook:
      return facebookMediaStrategy(for: url)
    case .instagram:
      return instagramEmbedURL(for: url).map(MediaStrategy.extractionPreferred) ?? .link
    case .telegram:
      return .extractionPreferred(embedURL: url)
    case .twitter:
      return SocialURLHeuristics.twitterCanonicalStatusURL(from: url).map(MediaStrategy.extractionPreferred) ?? .link
    case .youtube:
      return youtubeEmbedURL(for: url).map(MediaStrategy.embedOnly) ?? .link
    case .rumble:
      // Rumble slug IDs differ from embed IDs. Keep the source until oEmbed resolves.
      return SocialURLHeuristics.isRumbleVideoURL(url) ? .embedOnly(embedURL: url) : .link
    case .generic:
      return isDirectVideoURL(url) ? .directVideo : .link
    }
  }

  static func isDirectVideoURL(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https", url.host != nil else { return false }
    return ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased())
  }

  static func preferredMediaAspectRatio(for sourceURL: URL, strategy: MediaStrategy) -> CGFloat {
    let portrait: CGFloat = 9.0 / 16.0
    let landscape: CGFloat = 16.0 / 9.0
    switch strategy {
    case .directVideo, .link:
      return landscape
    case .extractionPreferred, .embedOnly:
      break
    }

    let prefersExtraction = strategy.allowsLocalPlaybackToggle
    switch classify(sourceURL) {
    case .facebook:
      return SocialURLHeuristics.isFacebookReelURL(sourceURL) ? portrait : landscape
    case .tiktok:
      return prefersExtraction || SocialURLHeuristics.isTikTokPostURL(sourceURL) ? portrait : landscape
    case .instagram:
      return prefersExtraction || SocialURLHeuristics.instagramPostPath(for: sourceURL)?.marker == "reel"
        ? portrait : landscape
    case .youtube:
      let isShort = SocialURLHeuristics.normalizedPathComponents(for: sourceURL).first == "shorts"
      return !prefersExtraction && isShort ? portrait : landscape
    case .telegram:
      return portrait
    case .twitter:
      return prefersExtraction ? landscape : 4.0 / 5.0
    case .rumble, .generic:
      return landscape
    }
  }

  private static func tikTokEmbedURL(for sourceURL: URL) -> URL? {
    if let id = SocialURLHeuristics.tikTokPostID(from: sourceURL) {
      return URL(string: "https://www.tiktok.com/player/v1/\(id)")
    }
    return sourceURL
  }

  private static func instagramEmbedURL(for sourceURL: URL) -> URL? {
    guard let canonicalURL = SocialURLHeuristics.instagramCanonicalURL(for: sourceURL) else { return nil }
    var components = URLComponents(url: canonicalURL, resolvingAgainstBaseURL: false)
    components?.queryItems = [URLQueryItem(name: "l", value: "1")]
    return components?.url ?? canonicalURL
  }

  private static func facebookMediaStrategy(for url: URL) -> MediaStrategy {
    if isDedicatedEmbedURL(url) { return .embedOnly(embedURL: url) }
    guard SocialURLHeuristics.isFacebookReelURL(url) || SocialURLHeuristics.isFacebookVideoURL(url)
    else { return .link }
    return .extractionPreferred(embedURL: facebookEmbedURL(for: url))
  }

  private static func facebookEmbedURL(for sourceURL: URL) -> URL {
    let canonicalURL = canonicalFacebookWebURL(sourceURL)

    let path = canonicalURL.path.lowercased()
    if path.hasPrefix("/plugins/video.php") || path.hasPrefix("/plugins/post.php") {
      return canonicalURL
    }

    if !SocialURLHeuristics.isFacebookReelURL(canonicalURL),
      let videoID = SocialURLHeuristics.facebookVideoID(from: canonicalURL)
    {
      var components = URLComponents(string: "https://m.facebook.com/watch/")
      components?.queryItems = [URLQueryItem(name: "v", value: videoID)]
      return components?.url ?? canonicalURL
    }

    var components = URLComponents()
    components.scheme = "https"
    components.host = "www.facebook.com"
    components.path = "/plugins/post.php"
    components.queryItems = [
      URLQueryItem(name: "href", value: canonicalURL.absoluteString),
      URLQueryItem(name: "show_text", value: "false"),
      URLQueryItem(name: "width", value: "540")
    ]
    return components.url ?? canonicalURL
  }

  private static func youtubeEmbedURL(for sourceURL: URL) -> URL? {
    guard let target = SocialURLHeuristics.youtubeTarget(from: sourceURL) else { return nil }
    let source = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false)
    let queryItems = source?.queryItems

    var embedQueryItems = [
      URLQueryItem(name: "playsinline", value: "1"),
      URLQueryItem(name: "rel", value: "0")
    ]
    let id: String
    switch target {
    case .video(let videoID):
      id = videoID
      if let queue = queryItems?.first(where: { $0.name == "playlist" })?.value,
        queue.wholeMatch(of: /[A-Za-z0-9_-]+(?:,[A-Za-z0-9_-]+)*/) != nil
      {
        // YouTube's embedded player starts at the first queue entry, even with a video ID in the path.
        let startsWithVideo = queue == videoID || queue.hasPrefix("\(videoID),")
        let ordered = startsWithVideo ? queue : "\(videoID),\(queue)"
        embedQueryItems.append(URLQueryItem(name: "playlist", value: ordered))
      }
    case .playlist(let listID):
      id = "videoseries"
      embedQueryItems.append(URLQueryItem(name: "list", value: listID))
    }
    let queryStart = queryItems?.first(where: {
      let name = $0.name.lowercased()
      return name == "start" || name == "t"
    })?.value
    let fragmentStart = source?.fragment?.split(separator: "&").first { $0.hasPrefix("t=") }
    let start = youtubeStartSeconds(from: queryStart ?? fragmentStart.map { String($0.dropFirst(2)) })
    if let start {
      embedQueryItems.append(URLQueryItem(name: "start", value: String(start)))
    }
    if let value = queryItems?.first(where: { $0.name == "end" })?.value,
      let end = Int(value), end > (start ?? 0)
    {
      embedQueryItems.append(URLQueryItem(name: "end", value: String(end)))
    }

    let embedHost =
      SocialURLHeuristics.hostMatches(sourceURL, domain: "youtube-nocookie.com")
      ? "www.youtube-nocookie.com"
      : "www.youtube.com"
    var components = URLComponents()
    components.scheme = "https"
    components.host = embedHost
    components.path = "/embed/\(id)"
    components.queryItems = embedQueryItems
    return components.url
  }

  private static func canonicalFacebookWebURL(_ sourceURL: URL) -> URL {
    guard var components = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false),
      let host = components.host?.lowercased()
    else {
      return sourceURL
    }

    if host == "fb.watch" || host.hasSuffix(".fb.watch") {
      return sourceURL
    }

    guard SocialURLHeuristics.isFacebookHost(sourceURL) else {
      return sourceURL
    }

    components.scheme = "https"
    components.host = "www.facebook.com"
    components.port = nil
    components.user = nil
    components.password = nil
    return components.url ?? sourceURL
  }
}

extension URLClassifier {
  private static func youtubeStartSeconds(from rawValue: String?) -> Int? {
    guard let value = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
      !value.isEmpty
    else { return nil }
    if let seconds = Int(value) {
      return seconds > 0 ? seconds : nil
    }

    guard let match = value.wholeMatch(of: /(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?/)
    else { return nil }
    let hours = Double(match.1.map(String.init) ?? "") ?? 0
    let minutes = Double(match.2.map(String.init) ?? "") ?? 0
    let trailingSeconds = Double(match.3.map(String.init) ?? "") ?? 0
    let seconds = hours * 3_600 + minutes * 60 + trailingSeconds
    return seconds > 0 ? Int(exactly: seconds) : nil
  }

  static func isTikTokPlayerURL(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "https" && url.host?.lowercased() == "www.tiktok.com"
      && isDedicatedEmbedURL(url)
  }

  static func isDedicatedEmbedURL(_ url: URL) -> Bool {
    let parts = SocialURLHeuristics.normalizedPathComponents(for: url)
    switch classify(url) {
    case .tiktok:
      return parts.starts(with: ["player", "v1"]) && parts.count >= 3
    case .instagram:
      return parts.last == "embed"
    case .facebook:
      return parts.starts(with: ["plugins", "video.php"])
        || parts.starts(with: ["plugins", "post.php"])
    case .youtube, .rumble:
      return parts.first == "embed" && parts.count >= 2
    case .telegram, .twitter, .generic:
      return false
    }
  }
}
