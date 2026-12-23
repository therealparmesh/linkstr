import Foundation
import LinkPresentation
import UIKit

struct LinkPreviewData: Sendable {
  let title: String?
  let thumbnailPath: String?
}

private enum URLMetadataTimingDefaults {
  static let providerTimeout: TimeInterval = 6
}

enum LinkMetadataRefreshPolicy {
  static let baselinePreviewVersion = 1

  static func currentPreviewVersion(for linkType: LinkType) -> Int {
    switch linkType {
    case .tiktok, .youtube, .instagram:
      return 2
    case .twitter, .rumble, .telegram, .facebook, .generic:
      return baselinePreviewVersion
    }
  }

  static func isOutdatedPreviewVersion(_ previewVersion: Int?, for linkType: LinkType) -> Bool {
    (previewVersion ?? baselinePreviewVersion) < currentPreviewVersion(for: linkType)
  }

  static func needsRefresh(
    linkType: LinkType,
    title: String?,
    thumbnailPath: String?,
    previewVersion: Int? = nil,
    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
  ) -> Bool {
    if isOutdatedPreviewVersion(previewVersion, for: linkType) {
      return true
    }
    guard normalizedTitle(title) != nil else { return true }
    guard let thumbnailPath else {
      return expectsThumbnail(linkType)
    }
    return !fileExists(thumbnailPath)
  }

  static func normalizedTitle(_ title: String?) -> String? {
    guard let title else { return nil }
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func expectsThumbnail(_ linkType: LinkType) -> Bool {
    switch linkType {
    case .tiktok, .instagram, .facebook, .youtube, .rumble, .twitter:
      return true
    case .telegram, .generic:
      return false
    }
  }
}

struct YouTubeOEmbedMetadata: Equatable, Sendable {
  let title: String?
  let thumbnailURL: URL?
}

actor URLMetadataService {
  static let shared = URLMetadataService()
  private let requests = AsyncRequestCache<String, LinkPreviewData>()

  private init() {}

  func fetchPreview(for urlString: String) async -> LinkPreviewData? {
    guard let url = URL(string: urlString) else { return nil }

    return await requests.value(for: urlString) {
      await self.fetchUncachedPreview(for: url)
    }
  }

  func invalidate(for url: URL) async {
    await requests.invalidate(url.absoluteString)
  }

  func fetchPageDescription(for url: URL) async -> String? {
    var request = URLRequest(url: url)
    request.timeoutInterval = URLMetadataTimingDefaults.providerTimeout
    do {
      let (bytes, response) = try await URLSession.shared.bytes(for: request)
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
        response.mimeType == "text/html" || response.mimeType == "application/xhtml+xml"
      else { return nil }

      // Description tags live in the head. Limit the read for pages with large responses.
      var prefix = Data()
      for try await byte in bytes.prefix(96 * 1024) { prefix.append(byte) }
      // Stop at the last complete tag. The byte limit can split a UTF-8 character.
      guard let end = prefix.lastIndex(of: UInt8(ascii: ">")),
        let html = String(bytes: prefix[...end], encoding: .utf8)
      else { return nil }
      return Self.extractPageDescription(from: html, for: url)
    } catch {
      return nil
    }
  }

  nonisolated static func extractPageDescription(from html: String, for url: URL) -> String? {
    let ogDescription = SocialPostHTMLParser.normalizedText(
      SocialPostHTMLParser.extractMetaContent(from: html, property: "og:description")
    )
    if SocialURLHeuristics.isYouTubeHost(url) {
      return ogDescription
    }
    return ogDescription
      ?? SocialPostHTMLParser.normalizedText(
        SocialPostHTMLParser.extractMetaContent(from: html, name: "description")
      )
  }

  nonisolated static func youTubeOEmbedEndpoint(for url: URL) -> URL? {
    guard case .video(let id) = SocialURLHeuristics.youtubeTarget(from: url) else {
      return nil
    }
    var endpoint = URLComponents(string: "https://www.youtube.com/oembed")
    endpoint?.queryItems = [
      URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=\(id)"),
      URLQueryItem(name: "format", value: "json")
    ]
    return endpoint?.url
  }

  nonisolated static func parseYouTubeOEmbed(from data: Data) -> YouTubeOEmbedMetadata? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    let title = LinkMetadataRefreshPolicy.normalizedTitle(json["title"] as? String)
    let thumbnailURL: URL?
    if let raw = LinkMetadataRefreshPolicy.normalizedTitle(json["thumbnail_url"] as? String),
      raw.lowercased().hasPrefix("https://")
    {
      thumbnailURL = URL(string: raw)
    } else {
      thumbnailURL = nil
    }
    guard title != nil || thumbnailURL != nil else { return nil }
    return YouTubeOEmbedMetadata(title: title, thumbnailURL: thumbnailURL)
  }

  func fetchYouTubeVideoTitle(for url: URL) async -> String? {
    await fetchYouTubeOEmbed(for: url)?.title
  }

  private func fetchYouTubeOEmbed(for url: URL) async -> YouTubeOEmbedMetadata? {
    guard let endpointURL = Self.youTubeOEmbedEndpoint(for: url) else { return nil }
    var request = URLRequest(url: endpointURL)
    request.timeoutInterval = URLMetadataTimingDefaults.providerTimeout
    guard let (data, response) = try? await URLSession.shared.data(for: request),
      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
    else { return nil }
    return Self.parseYouTubeOEmbed(from: data)
  }

  private func fetchUncachedPreview(for url: URL) async -> LinkPreviewData? {
    if let twitterPreview = await twitterPreview(for: url) {
      return twitterPreview
    }

    if let socialPreview = await socialPostPreview(for: url) {
      return socialPreview
    }

    if let youtubePreview = await youtubePreview(for: url) {
      return youtubePreview
    }

    if let rumblePreview = await rumblePreview(for: url) {
      return rumblePreview
    }

    return await genericPreview(for: url)
  }

  private func twitterPreview(for url: URL) async -> LinkPreviewData? {
    guard SocialURLHeuristics.isTwitterStatusURL(url),
      let preview = await TwitterStatusResolutionService.shared.preview(for: url)
    else {
      return nil
    }

    let thumbnailPath = try? await thumbnailPath(for: url, remoteImageURL: preview.imageURL)
    guard preview.title != nil || thumbnailPath != nil else { return nil }
    return LinkPreviewData(title: preview.title, thumbnailPath: thumbnailPath)
  }

  private func socialPostPreview(for url: URL) async -> LinkPreviewData? {
    guard let social = await SocialPostResolutionService.shared.preview(for: url) else {
      return nil
    }

    let thumbnailPath = try? await thumbnailPath(for: url, remoteImageURL: social.imageURL)
    let title = social.authorName ?? social.bodyText

    guard title != nil || thumbnailPath != nil else { return nil }
    return LinkPreviewData(title: title, thumbnailPath: thumbnailPath)
  }

  private func youtubePreview(for url: URL) async -> LinkPreviewData? {
    guard let oembed = await fetchYouTubeOEmbed(for: url) else { return nil }
    let thumbnailPath = try? await thumbnailPath(for: url, remoteImageURL: oembed.thumbnailURL)
    guard oembed.title != nil || thumbnailPath != nil else { return nil }
    return LinkPreviewData(title: oembed.title, thumbnailPath: thumbnailPath)
  }

  private func rumblePreview(for url: URL) async -> LinkPreviewData? {
    guard SocialURLHeuristics.isRumbleHost(url),
      SocialURLHeuristics.isRumbleVideoURL(url)
    else { return nil }

    var components = URLComponents(string: "https://rumble.com/api/Media/oembed.json")
    components?.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
    guard let requestURL = components?.url else { return nil }

    do {
      var request = URLRequest(url: requestURL)
      request.timeoutInterval = URLMetadataTimingDefaults.providerTimeout
      let (data, response) = try await URLSession.shared.data(for: request)
      guard let httpResponse = response as? HTTPURLResponse,
        (200..<300).contains(httpResponse.statusCode),
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return nil }

      let title = json["title"] as? String
      let authorName = json["author_name"] as? String
      let displayTitle = title ?? authorName

      var thumbnailPath: String?
      if let raw = json["thumbnail_url"] as? String, let imageURL = URL(string: raw) {
        thumbnailPath = try? await self.thumbnailPath(for: url, remoteImageURL: imageURL)
      }

      guard displayTitle != nil || thumbnailPath != nil else { return nil }
      return LinkPreviewData(title: displayTitle, thumbnailPath: thumbnailPath)
    } catch {
      return nil
    }
  }

  private func genericPreview(for url: URL) async -> LinkPreviewData? {
    let provider = LPMetadataProvider()
    provider.timeout = URLMetadataTimingDefaults.providerTimeout
    do {
      let metadata = try await provider.startFetchingMetadata(for: url)
      let title = LinkstrPostPreview.displayTitle(metadata.title, for: url.absoluteString)
      let thumbnailPath = try? await thumbnailPath(for: url, provider: metadata.imageProvider)
      guard title != nil || thumbnailPath != nil else { return nil }
      return LinkPreviewData(title: title, thumbnailPath: thumbnailPath)
    } catch {
      return nil
    }
  }

  private func thumbnailPath(for url: URL, provider: NSItemProvider?) async throws
    -> String?
  {
    guard let provider else { return nil }
    guard provider.canLoadObject(ofClass: UIImage.self) else { return nil }

    let image: UIImage = try await withCheckedThrowingContinuation { continuation in
      provider.loadObject(ofClass: UIImage.self) { object, error in
        if let error {
          continuation.resume(throwing: error)
          return
        }
        guard let image = object as? UIImage else {
          continuation.resume(throwing: URLError(.cannotDecodeContentData))
          return
        }
        continuation.resume(returning: image)
      }
    }

    return try writeThumbnailImage(image, sourceURL: url)
  }

  private func thumbnailPath(for url: URL, remoteImageURL: URL?) async throws -> String? {
    guard let remoteImageURL else { return nil }

    var request = URLRequest(url: remoteImageURL)
    request.timeoutInterval = URLMetadataTimingDefaults.providerTimeout
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse,
      (200..<300).contains(httpResponse.statusCode)
    else {
      return nil
    }

    guard let image = UIImage(data: data) else { return nil }
    return try writeThumbnailImage(image, sourceURL: url)
  }

  private func writeThumbnailImage(_ image: UIImage, sourceURL: URL) throws -> String? {
    try Task.checkCancellation()
    guard image.size != .zero else { return nil }
    guard let normalizedPNGData = image.pngData() else { return nil }
    let fileURL = ManagedLocalFileScope.shared.thumbnailFileURL(
      for: sourceURL.absoluteString.sha256Hex,
      fileExtension: "png"
    )
    try normalizedPNGData.write(to: fileURL, options: .atomic)
    ThumbnailImageCache.shared.removeImage(at: fileURL.path)
    return fileURL.path
  }
}
