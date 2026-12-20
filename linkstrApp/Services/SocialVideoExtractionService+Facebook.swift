import Foundation

extension SocialVideoExtractionService {
  func extractFromFacebook(
    sourceURL: URL,
    budget: MediaDiscoveryBudget
  ) async -> ExtractionState? {
    guard SocialURLHeuristics.isFacebookHost(sourceURL),
      SocialURLHeuristics.isFacebookReelURL(sourceURL)
        || SocialURLHeuristics.isFacebookVideoURL(sourceURL)
    else {
      return nil
    }
    let ogVideoCandidates = await facebookPageVideoURLs(from: sourceURL, budget: budget)
    let ranked = rankCandidates(ogVideoCandidates, sourceURL: sourceURL)
    if let resolved = resolvePlayableMedia(
      from: ranked,
      sourceURL: sourceURL,
      userAgent: Self.mobileUserAgent,
      cookies: []
    ) {
      return resolved
    }

    if budget.permitsAttempt,
      SocialURLHeuristics.facebookVideoID(from: sourceURL) != nil
    {
      let fallbackResult = await extractViaGenericSniff(
        sourceURL: sourceURL,
        budget: budget
      )
      if case .ready = fallbackResult {
        return fallbackResult
      }
    }
    return .cannotExtract("could not find a usable video stream for this post.")
  }

  func facebookIDScore(
    url: URL, value: String, host: String, sourceURL: URL
  ) -> Int {
    mediaIdentityScore(
      expectedID: SocialURLHeuristics.facebookVideoID(from: sourceURL),
      candidateID: SocialURLHeuristics.facebookVideoID(fromCandidateURL: url),
      value: value,
      host: host,
      allowedHostTokens: ["facebook", "fbcdn", "fbsbx"]
    )
  }

  /// Extracts direct CDN video URLs from post-scoped Open Graph metadata.
  private func facebookPageVideoURLs(from sourceURL: URL, budget: MediaDiscoveryBudget) async -> [URL] {
    var pageURLs = [sourceURL]
    if let videoID = SocialURLHeuristics.facebookVideoID(from: sourceURL),
      let mobileReelURL = URL(string: "https://m.facebook.com/reel/\(videoID)/"),
      mobileReelURL != sourceURL
    {
      pageURLs.append(mobileReelURL)
    }

    for pageURL in pageURLs {
      guard budget.permitsAttempt else { break }
      guard
        let page = await SocialMediaPageLoader.load(
          pageURL, userAgent: Self.mobileUserAgent),
        let html = page.html
      else {
        continue
      }
      let videoURLs = Self.extractFacebookPageVideoURLs(
        fromHTML: html,
        pageURL: page.finalURL,
        sourceURL: sourceURL
      )
      if !videoURLs.isEmpty {
        return videoURLs
      }
    }
    return []
  }

  static func extractFacebookPageVideoURLs(
    fromHTML html: String,
    pageURL: URL,
    sourceURL: URL
  ) -> [URL] {
    let expectedID = SocialURLHeuristics.facebookVideoID(from: sourceURL)
    let canonicalPageID = URLCanonicalizationService.facebookCanonicalCandidateURL(fromHTML: html)
      .flatMap { SocialURLHeuristics.facebookVideoID(from: $0) }
    let pageID = canonicalPageID ?? SocialURLHeuristics.facebookVideoID(from: pageURL)
    guard let pageID, expectedID == nil || pageID == expectedID else {
      return []
    }
    let baseURL = WebNavigationGuard.allowsPage(pageURL, from: sourceURL) ? pageURL : nil
    return Self.extractOGVideoURLs(fromHTML: html, relativeTo: baseURL)
  }
}

private struct RumbleOEmbedPayload: Decodable {
  let html: String
}

actor URLCanonicalizationService {
  static let shared = URLCanonicalizationService()

  private let canonicalURLs = AsyncRequestCache<URL, URL>(maximumCachedValueCount: CacheLimits.maximumEntryCount)
  private let rumbleEmbeds = AsyncRequestCache<URL, URL>(maximumCachedValueCount: CacheLimits.maximumEntryCount)

  func canonicalPlaybackURL(for sourceURL: URL) async -> URL {
    if let canonical = SocialURLHeuristics.instagramCanonicalURL(for: sourceURL) { return canonical }
    if SocialURLHeuristics.isTikTokShortURL(sourceURL) {
      return await canonicalURLs.valueForCurrentTask(for: sourceURL) {
        await self.resolvedTikTokPostURL(from: sourceURL)
      } ?? sourceURL
    }
    guard SocialURLHeuristics.isFacebookHost(sourceURL), !URLClassifier.isDedicatedEmbedURL(sourceURL) else {
      return sourceURL
    }
    guard Self.requiresFacebookPageResolution(sourceURL) else {
      return Self.canonicalFacebookURL(from: sourceURL) ?? sourceURL
    }
    return await canonicalURLs.valueForCurrentTask(for: sourceURL) {
      let resolved = await self.resolvedFacebookURL(from: sourceURL)
      return resolved == sourceURL ? nil : resolved
    } ?? sourceURL
  }

  func preferredRumbleEmbedURL(for sourceURL: URL) async -> URL? {
    await rumbleEmbeds.valueForCurrentTask(for: sourceURL) {
      await self.rumbleEmbedURL(from: sourceURL)
    }
  }

  func invalidate(for sourceURL: URL) async {
    await canonicalURLs.invalidate(sourceURL)
    await rumbleEmbeds.invalidate(sourceURL)
  }

  private static func requiresFacebookPageResolution(_ sourceURL: URL) -> Bool {
    let parts = SocialURLHeuristics.normalizedPathComponents(for: sourceURL)
    if parts.first == "reel" || parts.first == "reels" {
      return false
    }

    return SocialURLHeuristics.isFacebookShareURL(sourceURL)
      || SocialURLHeuristics.hostMatches(sourceURL, domain: "fb.watch")
      || SocialURLHeuristics.isFacebookVideoURL(sourceURL)
  }

  private func resolvedTikTokPostURL(from sourceURL: URL) async -> URL? {
    guard
      let page = await SocialMediaPageLoader.load(
        sourceURL,
        userAgent: SocialVideoExtractionService.mobileUserAgent,
        stoppingAtRedirectThat: { Self.canonicalTikTokPostURL(from: $0) != nil }
      )
    else { return nil }
    return Self.canonicalTikTokPostURL(from: page.finalURL)
  }

  static func canonicalTikTokPostURL(from resolvedURL: URL) -> URL? {
    guard SocialURLHeuristics.isTikTokHost(resolvedURL),
      var components = URLComponents(url: resolvedURL, resolvingAgainstBaseURL: false)
    else {
      return nil
    }

    components.scheme = "https"
    components.host = "www.tiktok.com"
    components.port = nil
    components.user = nil
    components.password = nil
    if SocialURLHeuristics.tikTokPostIDFromPath(resolvedURL) != nil {
      components.query = nil
    } else if let item = SocialURLHeuristics.tikTokPostIDQueryItem(in: resolvedURL) {
      components.queryItems = [item]
    } else {
      return nil
    }
    components.fragment = nil
    return components.url
  }

  private func resolvedFacebookURL(from sourceURL: URL) async -> URL? {
    if let page = await SocialMediaPageLoader.load(
      sourceURL, userAgent: SocialVideoExtractionService.mobileUserAgent
    ), let canonical = Self.canonicalFacebookURL(pageFinalURL: page.finalURL, html: page.html) {
      return canonical
    }
    if let fallback = fallbackCanonicalFacebookURL(from: sourceURL) { return fallback }
    guard SocialURLHeuristics.normalizedPathComponents(for: sourceURL).first == "watch" else { return nil }
    return Self.canonicalFacebookURL(from: sourceURL)
  }

  static func canonicalFacebookURL(pageFinalURL: URL, html: String?) -> URL? {
    if let html,
      let candidateURL = facebookCanonicalCandidateURL(fromHTML: html),
      let canonicalURL = canonicalFacebookURL(from: candidateURL)
    {
      return canonicalURL
    }
    return canonicalFacebookURL(from: pageFinalURL)
  }

  private static func canonicalFacebookURL(from candidateURL: URL, depth: Int = 3) -> URL? {
    guard SocialURLHeuristics.isFacebookHost(candidateURL) else { return nil }

    if depth > 0, let loginNextURL = facebookLoginNextURL(from: candidateURL) {
      return canonicalFacebookURL(from: loginNextURL, depth: depth - 1)
    }

    guard let videoID = SocialURLHeuristics.facebookVideoID(from: candidateURL) else {
      return nil
    }
    if SocialURLHeuristics.isFacebookReelURL(candidateURL) {
      return URL(string: "https://www.facebook.com/reel/\(videoID)/")
    }

    var components = URLComponents(string: "https://www.facebook.com/watch/")
    components?.queryItems = [URLQueryItem(name: "v", value: videoID)]
    return components?.url
  }

  static func facebookCanonicalCandidateURL(fromHTML html: String) -> URL? {
    let metaCandidates = HTMLTagAttributeScanner.attributes(inTagsNamed: "meta", html: html)
      .compactMap { attributes -> String? in
        guard
          let property = attributes["property"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
          property.caseInsensitiveCompare("og:url") == .orderedSame
        else {
          return nil
        }
        return attributes["content"]
      }

    let linkCandidates = HTMLTagAttributeScanner.attributes(inTagsNamed: "link", html: html)
      .compactMap { attributes -> String? in
        guard let rel = attributes["rel"] else { return nil }
        let relTokens = rel.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard relTokens.contains("canonical") else { return nil }
        return attributes["href"]
      }

    for raw in metaCandidates + linkCandidates {
      let normalized = normalizedEmbeddedURL(raw)
      if let url = URL(string: normalized) {
        return url
      }
    }

    return nil
  }

  private func rumbleEmbedURL(from sourceURL: URL) async -> URL? {
    if SocialURLHeuristics.normalizedPathComponents(for: sourceURL).first == "embed" {
      return sourceURL
    }

    var components = URLComponents(string: "https://rumble.com/api/Media/oembed.json")
    components?.queryItems = [URLQueryItem(name: "url", value: sourceURL.absoluteString)]
    guard let requestURL = components?.url else {
      return nil
    }

    var request = URLRequest(url: requestURL)
    request.httpMethod = "GET"
    request.setValue(
      "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15"
        + " (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
      forHTTPHeaderField: "User-Agent"
    )
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.timeoutInterval = SocialVideoTimingDefaults.requestTimeout

    do {
      let (data, response) = try await URLSession.shared.data(for: request)
      guard let httpResponse = response as? HTTPURLResponse,
        (200..<300).contains(httpResponse.statusCode)
      else {
        return nil
      }

      let payload = try JSONDecoder().decode(RumbleOEmbedPayload.self, from: data)
      guard
        let rawEmbedURL = HTMLTagAttributeScanner.attributes(
          inTagsNamed: "iframe",
          html: payload.html
        ).compactMap({ $0["src"] }).first
      else {
        return nil
      }

      let normalized = Self.normalizedEmbeddedURL(rawEmbedURL)
      guard let embedURL = URL(string: normalized), SocialURLHeuristics.isRumbleHost(embedURL)
      else {
        return nil
      }

      return embedURL
    } catch {
      return nil
    }
  }
}
