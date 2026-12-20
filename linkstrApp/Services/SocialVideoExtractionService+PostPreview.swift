import Foundation

struct SocialPostPreview: Equatable, Sendable {
  let bodyText: String?
  let authorName: String?
  let imageURL: URL?
}

actor SocialPostResolutionService {
  static let shared = SocialPostResolutionService()

  private enum PostID: Hashable {
    case instagram(String)
    case tiktok(String)
    case facebook(String)
  }

  private let requests = AsyncRequestCache<PostID, SocialPostPreview>(
    maximumCachedValueCount: CacheLimits.maximumEntryCount,
    shouldCache: { $0.bodyText != nil || $0.authorName != nil }
  )

  func preview(for sourceURL: URL) async -> SocialPostPreview? {
    let linkType = URLClassifier.classify(sourceURL)
    if linkType == .telegram { return await TelegramPost.load(sourceURL)?.preview }
    guard let cacheKey = cacheKey(for: sourceURL, linkType: linkType) else { return nil }

    return await requests.value(for: cacheKey) {
      switch cacheKey {
      case .instagram:
        return await self.fetchInstagramPreview(for: sourceURL)
      case .tiktok:
        return await self.fetchTikTokPreview(for: sourceURL)
      case .facebook:
        return await self.fetchFacebookPreview(for: sourceURL)
      }
    }
  }

  func invalidate(for sourceURL: URL) async {
    let linkType = URLClassifier.classify(sourceURL)
    guard let cacheKey = cacheKey(for: sourceURL, linkType: linkType) else { return }
    await requests.invalidate(cacheKey)
  }

  private func cacheKey(for sourceURL: URL, linkType: LinkType) -> PostID? {
    switch linkType {
    case .instagram:
      return SocialURLHeuristics.instagramPostID(from: sourceURL).map(PostID.instagram)
    case .tiktok:
      return SocialURLHeuristics.tikTokPostID(from: sourceURL).map(PostID.tiktok)
    case .facebook:
      return SocialURLHeuristics.facebookVideoID(from: sourceURL).map(PostID.facebook)
    default:
      return nil
    }
  }

  // MARK: - Instagram

  private func fetchInstagramPreview(for sourceURL: URL) async -> SocialPostPreview? {
    guard let canonicalURL = SocialURLHeuristics.instagramCanonicalURL(for: sourceURL),
      let page = await SocialMediaPageLoader.loadForDiscovery(
        canonicalURL, userAgent: SocialVideoExtractionService.desktopUserAgent),
      let html = page.html
    else { return nil }
    return SocialPostHTMLParser.instagramPreview(from: html)
  }

  // MARK: - Facebook

  private func fetchFacebookPreview(for sourceURL: URL) async -> SocialPostPreview? {
    guard
      let page = await SocialMediaPageLoader.load(sourceURL, userAgent: SocialVideoExtractionService.mobileUserAgent),
      let html = page.html
    else { return nil }
    return SocialPostHTMLParser.facebookPreview(from: html)
  }

  // MARK: - TikTok

  private func fetchTikTokPreview(for sourceURL: URL) async -> SocialPostPreview? {
    guard let postID = SocialURLHeuristics.tikTokPostID(from: sourceURL) else { return nil }

    let route = SocialURLHeuristics.isTikTokPhotoURL(sourceURL) ? "photo" : "video"
    let canonicalURLString = "https://www.tiktok.com/@_/\(route)/\(postID)"
    guard var components = URLComponents(string: "https://www.tiktok.com/oembed") else {
      return nil
    }
    components.queryItems = [URLQueryItem(name: "url", value: canonicalURLString)]
    guard let endpoint = components.url else { return nil }

    var request = URLRequest(url: endpoint)
    request.httpMethod = "GET"
    request.timeoutInterval = SocialVideoTimingDefaults.requestTimeout
    request.setValue(SocialVideoExtractionService.desktopUserAgent, forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    do {
      let (data, response) = try await URLSession.shared.data(for: request)
      guard let httpResponse = response as? HTTPURLResponse,
        (200..<300).contains(httpResponse.statusCode),
        !data.isEmpty,
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return nil }

      return SocialPostHTMLParser.tikTokPreview(from: json)
    } catch {
      return nil
    }
  }

  /// Whether the given URL's link type supports loading remote post text.
  nonisolated static func supportsRemotePostText(for url: URL) -> Bool {
    let linkType = URLClassifier.classify(url)
    switch linkType {
    case .twitter:
      return URLClassifier.mediaStrategy(for: url).allowsLocalPlaybackToggle
    case .telegram, .instagram, .tiktok, .facebook:
      return true
    case .youtube, .rumble, .generic:
      return false
    }
  }

  /// Resolves the remote post body text for the given URL, if supported.
  static func resolveRemotePostText(for url: URL) async -> String? {
    let linkType = URLClassifier.classify(url)
    switch linkType {
    case .twitter:
      return await TwitterStatusResolutionService.shared.preview(for: url)?.bodyText
    case .telegram, .instagram, .tiktok, .facebook:
      return await shared.preview(for: url)?.bodyText
    default:
      return nil
    }
  }
}
