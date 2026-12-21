import SwiftUI
import UIKit

enum LinkstrPostPreview {
  static let maximumArtworkHeight: CGFloat = 220

  static func webURL(for rawURL: String?) -> URL? {
    rawURL.flatMap { LinkstrURLValidator.validatedWebURL(from: $0) }
  }

  static func text(_ value: String?) -> String? {
    guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
    return value
  }

  static func title(for post: SessionMessageEntity) -> String? {
    displayTitle(post.metadataTitle, for: post.url)
  }

  static func displayTitle(_ value: String?, for urlString: String?) -> String? {
    guard var title = text(value) else { return nil }
    let url = webURL(for: urlString)
    let provider = url.map(URLClassifier.classify)
    if provider == .tiktok, let prefix = title.range(of: "TikTok · ", options: [.anchored, .caseInsensitive]) {
      guard let remainingTitle = text(String(title[prefix.upperBound...])) else { return nil }
      title = remainingTitle
    }

    guard title != urlString,
      URL(string: title)?.scheme?.lowercased() != "https",
      URL(string: title)?.scheme?.lowercased() != "http"
    else { return nil }

    let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—|·"))
    let comparableTitle = title.trimmingCharacters(in: separators).lowercased()
    guard !comparableTitle.isEmpty, comparableTitle != url.flatMap(source(for:))?.lowercased() else { return nil }
    if let provider {
      if provider != .generic, comparableTitle == provider.rawValue.lowercased() { return nil }
      if provider == .twitter, comparableTitle == "x" { return nil }
    }
    return title
  }

  static func source(for urlString: String?) -> String? {
    webURL(for: urlString).flatMap(source(for:))
  }

  private static func source(for url: URL) -> String? {
    guard let host = url.host else { return nil }
    let provider = URLClassifier.classify(url)
    let name =
      provider == .generic
      ? (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
      : (provider == .twitter ? "x" : provider.rawValue)
    return kind(for: url, provider: provider).map { "\(name) \($0.rawValue)" } ?? name
  }

  enum Kind: String {
    case video, playlist, reel, post
    case photoPost = "photo post"

    var thumbnailIcon: String? {
      switch self {
      case .video, .playlist, .reel: "play.fill"
      case .photoPost: "photo"
      case .post: nil
      }
    }
  }

  static func showsThumbnail(for post: SessionMessageEntity) -> Bool {
    post.thumbnailURL != nil || expectsThumbnail(for: post.url)
  }

  static func expectsThumbnail(for urlString: String?) -> Bool {
    guard let url = webURL(for: urlString) else { return false }
    let provider = URLClassifier.classify(url)
    guard let kind = kind(for: url, provider: provider) else { return false }
    return kind.thumbnailIcon != nil || provider == .tiktok || provider == .instagram
  }

  static func kind(for urlString: String?) -> Kind? {
    guard let url = webURL(for: urlString) else { return nil }
    return kind(for: url, provider: URLClassifier.classify(url))
  }

  private static func kind(for url: URL, provider: LinkType) -> Kind? {
    switch provider {
    case .tiktok: return tikTokKind(for: url)
    case .instagram: return instagramKind(for: url)
    case .facebook:
      if SocialURLHeuristics.isFacebookReelURL(url) { return .reel }
      return SocialURLHeuristics.isFacebookVideoURL(url) ? .video : nil
    case .youtube: return youtubeKind(for: url)
    case .rumble: return SocialURLHeuristics.isRumbleVideoURL(url) ? .video : nil
    case .twitter: return SocialURLHeuristics.isTwitterStatusURL(url) ? .post : nil
    case .telegram: return .post
    case .generic: return URLClassifier.isDirectVideoURL(url) ? .video : nil
    }
  }

  private static func youtubeKind(for url: URL) -> Kind? {
    switch SocialURLHeuristics.youtubeTarget(from: url) {
    case .video: .video
    case .playlist: .playlist
    case nil: nil
    }
  }

  private static func instagramKind(for url: URL) -> Kind? {
    switch SocialURLHeuristics.instagramPostPath(for: url)?.marker {
    case "reel": .reel
    case "tv": .video
    case "p": .post
    default: nil
    }
  }

  private static func tikTokKind(for url: URL) -> Kind? {
    if SocialURLHeuristics.isTikTokPhotoURL(url) { return .photoPost }
    if SocialURLHeuristics.isTikTokShortURL(url) { return .post }
    return SocialURLHeuristics.isTikTokVideoURL(url) ? .video : nil
  }
}

struct LinkstrPostThumbnail: View {
  let post: SessionMessageEntity
  let width: CGFloat
  let height: CGFloat
  var size: ThumbnailImageCache.Size = .preview
  var cornerRadius = LinkstrTheme.thumbnailCornerRadius
  @State private var image: UIImage?

  var body: some View {
    let kind = LinkstrPostPreview.kind(for: post.url)
    Rectangle()
      .fill(LinkstrTheme.panelElevated)
      .overlay {
        if let image {
          Image(uiImage: image).resizable().scaledToFill()
        } else {
          Image(systemName: kind?.thumbnailIcon ?? "link")
            .font(LinkstrTheme.font(.footnote, weight: .medium))
            .foregroundStyle(LinkstrTheme.textSecondary)
        }
      }
      .frame(width: width, height: height)
      .clipShape(.rect(cornerRadius: cornerRadius))
      .overlay(alignment: .bottomTrailing) {
        if image != nil, size == .listRow, kind == .video || kind == .playlist || kind == .reel {
          Image(systemName: "play.fill")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(LinkstrTheme.textPrimary)
            .frame(width: 19, height: 19)
            .background(LinkstrTheme.background, in: Circle())
            .padding(4)
        }
      }
      .accessibilityHidden(true)
      .task(id: post.encryptedThumbnailURL) {
        image = nil
        guard let path = ManagedLocalFileScope.shared.managedFileURL(fromPath: post.thumbnailURL)?.path else { return }
        let loaded = await ThumbnailImageCache.shared.loadImageAsync(at: path, size: size)
        guard !Task.isCancelled else { return }
        image = loaded
      }
  }
}
