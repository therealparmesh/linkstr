import Foundation

extension SocialVideoExtractionService {
  func extractFromInstagram(
    sourceURL: URL,
    budget: MediaDiscoveryBudget
  ) async -> ExtractionState? {
    guard SocialURLHeuristics.isInstagramHost(sourceURL),
      let postID = SocialURLHeuristics.instagramPostPath(for: sourceURL)?.shortcode
    else {
      return nil
    }

    func resolve(_ urls: [URL]) -> ExtractionState? {
      resolvePlayableMedia(
        from: rankCandidates(urls, sourceURL: sourceURL),
        sourceURL: sourceURL,
        userAgent: Self.mobileUserAgent,
        cookies: []
      )
    }

    var mediaKind = SocialPostHTMLParser.InstagramMediaKind.unknown
    for userAgent in [Self.mobileUserAgent, Self.desktopUserAgent] where budget.permitsAttempt {
      guard let page = await SocialMediaPageLoader.loadForDiscovery(sourceURL, userAgent: userAgent),
        let html = page.html
      else { continue }

      let urls = Self.extractInstagramPageVideoURLs(
        fromHTML: html, expectedPostID: postID, relativeTo: page.finalURL)
      if let result = resolve(urls) { return result }
      let kind = SocialPostHTMLParser.instagramMediaKind(from: html)
      if kind != .unknown { mediaKind = kind }
    }

    if budget.permitsAttempt,
      let embedURL = SocialURLHeuristics.instagramCanonicalURL(for: sourceURL)?.appendingPathComponent("embed"),
      let page = await SocialMediaPageLoader.loadForDiscovery(embedURL, userAgent: Self.mobileUserAgent),
      let html = page.html,
      let summary = Self.extractInstagramEmbedMediaSummary(
        fromHTML: html, expectedPostID: postID, relativeTo: page.finalURL)
    {
      if let result = resolve(summary.videoURLs) { return result }
      if summary.mediaKind == .nonVideo { return .noVideo }
      if summary.mediaKind == .video { mediaKind = .video }
    }

    let fallback = await extractViaGenericSniff(sourceURL: sourceURL, budget: budget)
    if case .cannotExtract = fallback, mediaKind == .nonVideo { return .noVideo }
    return fallback
  }

  func instagramIDScore(
    url: URL, value: String, host: String, sourceURL: URL
  ) -> Int {
    mediaIdentityScore(
      expectedID: SocialURLHeuristics.instagramPostID(from: sourceURL),
      candidateID: SocialURLHeuristics.instagramPostID(fromCandidateURL: url),
      value: value,
      host: host,
      allowedHostTokens: ["instagram", "cdninstagram", "fbcdn"]
    )
  }

  // MARK: - Instagram page

  static func extractInstagramPageVideoURLs(
    fromHTML html: String, expectedPostID: String, relativeTo pageURL: URL? = nil
  ) -> [URL] {
    let videos = instagramVideoStrings(in: html, matching: { $0 == expectedPostID })
    return pageVideoURLs(videos + ogVideoStrings(in: html), relativeTo: pageURL)
  }

  // Generic scanning loses the post enclosing each URL. Exclude known recommendations
  // while keeping opaque CDN URLs and children of the requested carousel.
  static func relatedInstagramVideos(in html: String, pageURL: URL) -> Set<URL> {
    guard let postID = SocialURLHeuristics.instagramPostID(from: pageURL) else { return [] }
    let related = instagramVideoStrings(in: html, matching: { $0 != postID })
    guard !related.isEmpty else { return [] }
    let requested = extractInstagramPageVideoURLs(fromHTML: html, expectedPostID: postID, relativeTo: pageURL)
    return Set(pageVideoURLs(related, relativeTo: pageURL)).subtracting(requested)
  }

  private static func instagramVideoStrings(in html: String, matching matches: (String) -> Bool) -> [String] {
    var rawURLs: [String] = []
    for script in HTMLScriptContentScanner.contents(in: html) {
      guard let data = script.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data)
      else { continue }
      rawURLs.append(contentsOf: instagramVideoURLStrings(in: json, matching: matches))
    }
    return rawURLs
  }

  static func extractInstagramEmbedMediaSummary(
    fromHTML html: String,
    expectedPostID: String,
    relativeTo pageURL: URL? = nil
  ) -> (
    videoURLs: [URL], mediaKind: SocialPostHTMLParser.InstagramMediaKind
  )? {
    if let regex = try? NSRegularExpression(
      pattern: #""contextJSON"\s*:\s*("(?:\\.|[^"\\])*")"#
    ) {
      let range = NSRange(html.startIndex..<html.endIndex, in: html)
      for match in regex.matches(in: html, range: range) {
        guard match.numberOfRanges > 1,
          let jsonStringRange = Range(match.range(at: 1), in: html),
          let jsonStringData = String(html[jsonStringRange]).data(using: .utf8),
          let context = try? JSONSerialization.jsonObject(
            with: jsonStringData,
            options: .fragmentsAllowed
          ) as? String,
          let contextData = context.data(using: .utf8),
          let payload = try? JSONSerialization.jsonObject(with: contextData) as? [String: Any]
        else {
          continue
        }

        if let graphData = payload["gql_data"] as? [String: Any],
          let media = graphData["shortcode_media"] as? [String: Any],
          let postID = (media["code"] as? String) ?? (media["shortcode"] as? String),
          postID == expectedPostID
        {
          return (
            pageVideoURLs(instagramVideoURLStrings(inVerifiedMedia: media), relativeTo: pageURL),
            instagramMediaKind(inVerifiedMedia: media)
          )
        }

        if let embedContext = payload["context"] as? [String: Any],
          let postID = (embedContext["code"] as? String)
            ?? (embedContext["shortcode"] as? String),
          postID == expectedPostID,
          embedContext["type"] as? String == "GraphImage"
        {
          return ([], .nonVideo)
        }
      }
    }

    for attributes in HTMLTagAttributeScanner.attributes(inTagsNamed: "div", html: html)
    where attributes["data-media-type"] == "GraphImage" {
      guard let rawPermalink = attributes["data-permalink"],
        let permalink = URL(string: HTMLTextDecoder.decodeHTMLEntities(rawPermalink)),
        SocialURLHeuristics.instagramPostID(from: permalink) == expectedPostID
      else {
        continue
      }
      return ([], .nonVideo)
    }

    return nil
  }

  private static func instagramMediaKind(
    inVerifiedMedia media: [String: Any]
  ) -> SocialPostHTMLParser.InstagramMediaKind {
    let type = media["__typename"] as? String
    let childVideoFlags = instagramSidecarVideoFlags(in: media)
    if type == "GraphVideo" || media["is_video"] as? Bool == true
      || childVideoFlags.contains(true)
    {
      return .video
    }
    if type == "GraphImage" || (type == "GraphSidecar" && !childVideoFlags.isEmpty) {
      return .nonVideo
    }
    return .unknown
  }

  private static func instagramSidecarVideoFlags(in media: [String: Any]) -> [Bool] {
    guard let sidecar = media["edge_sidecar_to_children"] as? [String: Any],
      let edges = sidecar["edges"] as? [[String: Any]],
      !edges.isEmpty
    else { return [] }
    let flags = edges.compactMap { edge in
      (edge["node"] as? [String: Any])?["is_video"] as? Bool
    }
    return flags.count == edges.count ? flags : []
  }

  private static func instagramVideoURLStrings(
    in value: Any,
    matching matches: (String) -> Bool
  ) -> [String] {
    if let dictionary = value as? [String: Any] {
      let postID = (dictionary["code"] as? String) ?? (dictionary["shortcode"] as? String)
      if let postID, matches(postID) {
        let urls = instagramVideoURLStrings(inVerifiedMedia: dictionary)
        if !urls.isEmpty {
          return urls
        }
      }
      return dictionary.values.flatMap {
        instagramVideoURLStrings(in: $0, matching: matches)
      }
    }

    if let array = value as? [Any] {
      return array.flatMap {
        instagramVideoURLStrings(in: $0, matching: matches)
      }
    }
    return []
  }

  private static func instagramVideoURLStrings(
    inVerifiedMedia media: [String: Any]
  ) -> [String] {
    var urls =
      (media["video_versions"] as? [[String: Any]])?
      .compactMap { $0["url"] as? String } ?? []
    if let videoURL = media["video_url"] as? String {
      urls.append(videoURL)
    }

    if let carousel = media["carousel_media"] as? [[String: Any]] {
      urls.append(contentsOf: carousel.flatMap { instagramVideoURLStrings(inVerifiedMedia: $0) })
    }

    if let sidecar = media["edge_sidecar_to_children"] as? [String: Any],
      let edges = sidecar["edges"] as? [[String: Any]]
    {
      urls.append(
        contentsOf: edges.compactMap { $0["node"] as? [String: Any] }
          .flatMap { instagramVideoURLStrings(inVerifiedMedia: $0) })
    }

    return urls
  }

  // MARK: - Open Graph video extraction

  static func extractOGVideoURLs(fromHTML html: String, relativeTo pageURL: URL? = nil) -> [URL] {
    pageVideoURLs(ogVideoStrings(in: html), relativeTo: pageURL)
  }

  private static func ogVideoStrings(in html: String) -> [String] {
    let videoProperties = Set(["og:video", "og:video:url", "og:video:secure_url"])
    return HTMLTagAttributeScanner.attributes(inTagsNamed: "meta", html: html).compactMap { attributes in
      guard let property = attributes["property"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        videoProperties.contains(property)
      else { return nil }
      return attributes["content"]
    }
  }
}
