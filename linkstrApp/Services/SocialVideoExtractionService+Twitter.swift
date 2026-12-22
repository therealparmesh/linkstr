import Foundation

extension SocialVideoExtractionService {
  func extractFromTwitter(
    sourceURL: URL,
    budget: MediaDiscoveryBudget
  ) async -> ExtractionState? {
    guard SocialURLHeuristics.isTwitterStatusURL(sourceURL) else {
      return nil
    }
    let summary = await TwitterStatusResolutionService.shared.mediaSummary(
      for: sourceURL,
      budget: budget
    )
    if summary.hasVideo == false {
      return summary.isComplete && summary.hasResolvedStatus ? .noVideo : nil
    }
    return resolvePlayableMedia(
      from: summary.candidateURLs,
      sourceURL: sourceURL,
      userAgent: Self.mobileUserAgent,
      cookies: []
    )
  }
}

struct TwitterStatusMediaSummary: Equatable {
  let candidateURLs: [URL]
  let hasVideo: Bool
  let preview: TwitterStatusPreview?
  var isComplete: Bool = true

  static let empty = TwitterStatusMediaSummary(candidateURLs: [], hasVideo: false, preview: nil)

  var hasResolvedStatus: Bool {
    hasVideo || preview != nil
  }

  var isCacheable: Bool {
    isComplete && hasResolvedStatus
  }

  // Different responses for the same status can supply the video, caption and thumbnail separately.
  @Sendable static func combining(_ first: Self, _ last: Self) -> Self {
    let preview =
      last.preview.map {
        TwitterStatusPreview(
          title: $0.title ?? first.preview?.title,
          bodyText: $0.bodyText ?? first.preview?.bodyText,
          imageURL: $0.imageURL ?? first.preview?.imageURL)
      } ?? first.preview
    return Self(
      candidateURLs: last.candidateURLs.isEmpty ? first.candidateURLs : last.candidateURLs,
      hasVideo: first.hasVideo || last.hasVideo,
      preview: preview,
      isComplete: first.isComplete || last.isComplete)
  }
}

struct TwitterStatusPreview: Equatable {
  let title: String?
  let bodyText: String?
  let imageURL: URL?
}

struct TwitterStatusResolvedPresentation: Equatable {
  let strategy: URLClassifier.MediaStrategy
  let embedHTMLDocument: String?
}

actor TwitterStatusResolutionService {
  static let shared = TwitterStatusResolutionService()

  private let summaries = AsyncRequestCache<String, TwitterStatusMediaSummary>(
    maximumCachedValueCount: CacheLimits.maximumEntryCount, shouldCache: { $0.isCacheable }
  )
  private let embeds = AsyncRequestCache<String, Bool>(
    maximumCachedValueCount: CacheLimits.maximumEntryCount, shouldCache: { $0 }
  )

  func mediaSummary(
    for sourceURL: URL,
    budget: MediaDiscoveryBudget? = nil
  ) async -> TwitterStatusMediaSummary {
    guard let id = SocialURLHeuristics.twitterStatusID(from: sourceURL) else { return .empty }
    return await summaries.valueForCurrentTask(for: id, merging: TwitterStatusMediaSummary.combining) {
      await self.fetchMediaSummary(statusID: id, budget: budget)
    } ?? .empty
  }

  func preview(for sourceURL: URL) async -> TwitterStatusPreview? {
    await mediaSummary(for: sourceURL).preview
  }

  func invalidate(for sourceURL: URL) async {
    guard let id = SocialURLHeuristics.twitterStatusID(from: sourceURL) else { return }
    await embeds.invalidate(id)
    await summaries.invalidate(id)
  }

  func resolvedPresentation(for sourceURL: URL) async -> TwitterStatusResolvedPresentation? {
    guard let id = SocialURLHeuristics.twitterStatusID(from: sourceURL),
      let statusURL = SocialURLHeuristics.twitterCanonicalStatusURL(from: sourceURL)
    else { return nil }
    async let summary = mediaSummary(for: sourceURL)
    let available = await embeds.valueForCurrentTask(
      for: id, merging: { $0 || $1 }, load: { await self.officialEmbedAvailable(for: statusURL) })
    let hasVideo = await summary.hasVideo
    guard let available, !Task.isCancelled else { return nil }
    let document = available ? TwitterEmbedDocumentBuilder.documentHTML(tweetID: id) : nil
    let strategy: URLClassifier.MediaStrategy
    if hasVideo {
      strategy = .extractionPreferred(embedURL: statusURL)
    } else if available {
      strategy = .embedOnly(embedURL: statusURL)
    } else {
      strategy = .link
    }
    return TwitterStatusResolvedPresentation(strategy: strategy, embedHTMLDocument: document)
  }

  private func fetchMediaSummary(statusID: String, budget: MediaDiscoveryBudget?) async -> TwitterStatusMediaSummary {
    let endpoints = [
      "https://api.vxtwitter.com/Twitter/status/\(statusID)",
      "https://api.fxtwitter.com/status/\(statusID)",
      "https://cdn.syndication.twimg.com/tweet-result?id=\(statusID)&token=0"
    ]

    var fallback = TwitterStatusMediaSummary.empty
    for rawEndpoint in endpoints {
      guard !Task.isCancelled else {
        return .empty
      }
      guard budget?.permitsAttempt ?? true else {
        var partial = fallback
        partial.isComplete = false
        return partial
      }
      guard let endpoint = URL(string: rawEndpoint) else { continue }
      if let json = await fetchJSON(from: endpoint) {
        let summary = TwitterStatusResponseParser.mediaSummary(from: json)
        // A video type and thumbnail alone don't supply a stream.
        if !summary.candidateURLs.isEmpty { return .combining(fallback, summary) }
        fallback = .combining(summary, fallback)
      }
    }

    return fallback
  }

  private func fetchJSON(from endpoint: URL) async -> [String: Any]? {
    var request = URLRequest(url: endpoint)
    request.httpMethod = "GET"
    request.timeoutInterval = SocialVideoTimingDefaults.requestTimeout
    request.setValue(SocialVideoExtractionService.mobileUserAgent, forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    do {
      let (data, response) = try await URLSession.shared.data(for: request)
      guard let httpResponse = response as? HTTPURLResponse,
        (200..<300).contains(httpResponse.statusCode),
        !data.isEmpty,
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
      else {
        return nil
      }

      return json
    } catch {
      return nil
    }
  }

  private func officialEmbedAvailable(for statusURL: URL) async -> Bool {
    guard var components = URLComponents(string: "https://publish.twitter.com/oembed") else { return false }

    components.queryItems = [
      URLQueryItem(name: "url", value: statusURL.absoluteString),
      URLQueryItem(name: "omit_script", value: "false"),
      URLQueryItem(name: "dnt", value: "true"),
      URLQueryItem(name: "theme", value: "dark"),
      URLQueryItem(name: "align", value: "center")
    ]
    guard let endpoint = components.url, let html = await fetchJSON(from: endpoint)?["html"] as? String else {
      return false
    }
    return !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
}
