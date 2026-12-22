import Foundation

enum WebNavigationGuard {
  static func webViewRequest(for url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    if URLClassifier.isTikTokPlayerURL(url) {
      request.setValue("https://github.com/therealparmesh/linkstr", forHTTPHeaderField: "Referer")
    }
    return request
  }

  // Older shared links may still use HTTP. Upgrade the initial request, never a redirect.
  static func securePageURL(_ url: URL) -> URL? {
    if isHTTPS(url) { return hasAllowedPort(url, defaultPort: 443) ? url : nil }
    guard url.scheme?.lowercased() == "http", hasAllowedPort(url, defaultPort: 80),
      var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return nil }
    components.scheme = "https"
    components.port = nil
    return components.url.flatMap { isHTTPS($0) ? $0 : nil }
  }

  private static func isHTTPS(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
      && url.user == nil && url.password == nil
  }

  private static func hasAllowedPort(_ url: URL, defaultPort: Int) -> Bool {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
    return components.rangeOfPort == nil || components.port == defaultPort
  }

  static func allowsSubframe(_ url: URL) -> Bool {
    // Official widgets create cross-origin frames and local media documents.
    isHTTPS(url) || url.absoluteString == "about:blank" || url.absoluteString == "about:srcdoc"
      || url.scheme == "blob" || url.scheme == "data"
  }

  static func allowsPage(_ url: URL, from source: URL) -> Bool {
    guard isHTTPS(url), hasAllowedPort(url, defaultPort: 443) else { return false }
    if url.host?.lowercased() == source.host?.lowercased() { return true }
    switch URLClassifier.classify(source) {
    case .generic, .telegram: return false
    case .twitter:
      // Mirrors can redirect to X, but an X page must not trust a mirror.
      return SocialURLHeuristics.isOfficialTwitterHost(url)
    case let provider: return URLClassifier.classify(url) == provider
    }
  }

  // The visible player can show login pages. Instagram discovery must stay on the requested post.
  static func allowsDiscoveryPage(_ url: URL, from source: URL) -> Bool {
    guard allowsPage(url, from: source) else { return false }
    guard SocialURLHeuristics.isInstagramHost(source),
      let post = SocialURLHeuristics.instagramPostPath(for: source)
    else { return true }
    return SocialURLHeuristics.instagramPostID(from: url) == post.shortcode
  }

  // Media may use a new CDN. Reject IP literals and local names in discovered URLs.
  static func allowsMedia(_ url: URL) -> Bool {
    guard isHTTPS(url), let host = SocialURLHeuristics.normalizedHost(for: url),
      LinkstrURLValidator.hasValidDomainLabels(host),
      let suffix = host.split(separator: ".").last, suffix.first?.isLetter == true
    else { return false }
    return suffix != "local" && suffix != "localhost" && !SocialURLHeuristics.hostMatches(host, domain: "home.arpa")
  }
}
