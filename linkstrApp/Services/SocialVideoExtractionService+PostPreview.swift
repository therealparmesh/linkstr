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
  private var resolvedCacheKeys: [URL: PostID] = [:]

  func preview(for sourceURL: URL) async -> SocialPostPreview? {
    let linkType = URLClassifier.classify(sourceURL)
    if linkType == .telegram { return await TelegramPost.load(sourceURL)?.preview }
    let resolvedURL: URL
    if linkType == .tiktok, SocialURLHeuristics.isTikTokShortURL(sourceURL) {
      resolvedURL = await URLCanonicalizationService.shared.canonicalPlaybackURL(for: sourceURL)
    } else {
      resolvedURL = sourceURL
    }
    guard let cacheKey = cacheKey(for: resolvedURL, linkType: linkType) else { return nil }
    if resolvedURL != sourceURL {
      if resolvedCacheKeys.count >= CacheLimits.maximumEntryCount {
        resolvedCacheKeys.removeAll(keepingCapacity: true)
      }
      resolvedCacheKeys[sourceURL] = cacheKey
    }

    return await requests.value(for: cacheKey) {
      switch cacheKey {
      case .instagram:
        return await self.fetchInstagramPreview(for: resolvedURL)
      case .tiktok(let postID):
        return await self.fetchTikTokPreview(for: resolvedURL, postID: postID)
      case .facebook:
        return await self.fetchFacebookPreview(for: resolvedURL)
      }
    }
  }

  func invalidate(for sourceURL: URL) async {
    let linkType = URLClassifier.classify(sourceURL)
    let resolvedKey = resolvedCacheKeys.removeValue(forKey: sourceURL)
    guard let cacheKey = cacheKey(for: sourceURL, linkType: linkType) ?? resolvedKey else { return }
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

  nonisolated static func tikTokPreviewPageURL(for sourceURL: URL, postID: String) -> URL {
    let parts = SocialURLHeuristics.normalizedPathComponents(for: sourceURL)
    if parts.contains("video") || parts.contains("photo"),
      let canonical = URLCanonicalizationService.canonicalTikTokPostURL(from: sourceURL)
    {
      return canonical
    }
    let route = SocialURLHeuristics.isTikTokPhotoURL(sourceURL) ? "photo" : "video"
    return URL(string: "https://www.tiktok.com/@_/\(route)/\(postID)") ?? sourceURL
  }

  private func fetchTikTokPreview(for sourceURL: URL, postID: String) async -> SocialPostPreview? {
    let pageURL = Self.tikTokPreviewPageURL(for: sourceURL, postID: postID)
    guard
      let page = await SocialMediaPageLoader.load(
        pageURL,
        userAgent: SocialVideoExtractionService.mobileUserAgent
      ),
      let html = page.html
    else { return nil }
    return SocialVideoExtractionService.extractTikTokPostPreview(
      fromHTML: html,
      expectedPostID: postID
    )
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
