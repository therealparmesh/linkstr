import Foundation

enum LinkstrDeepLinkCodec {
  struct ShareDraft: Identifiable, Equatable {
    let id: UUID
    let url: String

    init(url: String, id: UUID = UUID()) {
      self.id = id
      self.url = url
    }
  }

  struct MediaSaveDraft: Identifiable, Equatable {
    let id: UUID
    let url: String

    init(url: String, id: UUID = UUID()) {
      self.id = id
      self.url = url
    }
  }

  enum Route: Equatable {
    case openURL(URL)
    case share(URL)
    case mediaSave(URL)
  }

  private static let urlQueryKey = "url"
  private static let appDeepLinkScheme = "linkstr"
  private static let appDeepLinkHost = "open"
  private static let shareDeepLinkHost = "share"
  private static let mediaSaveDeepLinkHost = "save"

  static func makeAppDeepLink(url: String?) -> URL? {
    makeDeepLink(host: appDeepLinkHost, url: url)
  }

  static func makeShareAppDeepLink(url: String?) -> URL? {
    makeDeepLink(host: shareDeepLinkHost, url: url)
  }

  static func makeMediaSaveAppDeepLink(url: String?) -> URL? {
    makeDeepLink(host: mediaSaveDeepLinkHost, url: url)
  }

  static func webURL(fromInput input: String) -> String? {
    if let webURL = LinkstrURLValidator.normalizedWebURL(from: input) {
      return webURL
    }
    guard
      let deepLink = URL(
        string: input.trimmingCharacters(in: .whitespacesAndNewlines), encodingInvalidCharacters: false
      ), case .openURL(let webURL) = parseRoute(fromAppDeepLink: deepLink)
    else {
      return nil
    }
    return webURL.absoluteString
  }

  static func parseRoute(fromAppDeepLink url: URL) -> Route? {
    guard url.scheme?.lowercased() == appDeepLinkScheme else {
      return nil
    }

    guard url.path.isEmpty || url.path == "/" else {
      return nil
    }

    guard
      let host = url.host?.lowercased(),
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let encodedURL = components.queryItems?.first(where: { $0.name == urlQueryKey })?.value,
      let webURL = LinkstrURLValidator.validatedWebURL(from: encodedURL)
    else {
      return nil
    }

    switch host {
    case appDeepLinkHost:
      return .openURL(webURL)
    case shareDeepLinkHost:
      return .share(webURL)
    case mediaSaveDeepLinkHost:
      return .mediaSave(webURL)
    default:
      return nil
    }
  }

  private static func makeDeepLink(host: String, url: String?) -> URL? {
    guard let url, let normalizedURL = LinkstrURLValidator.normalizedWebURL(from: url) else {
      return nil
    }

    var components = URLComponents()
    components.scheme = appDeepLinkScheme
    components.host = host
    components.queryItems = [
      URLQueryItem(name: urlQueryKey, value: normalizedURL)
    ]
    return components.url
  }
}
