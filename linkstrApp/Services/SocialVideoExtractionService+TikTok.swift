import Foundation

extension SocialVideoExtractionService {
  func extractFromTikTok(
    sourceURL: URL,
    budget: MediaDiscoveryBudget
  ) async -> ExtractionState? {
    guard let page = Self.tikTokExtractionPage(for: sourceURL) else { return nil }

    if budget.permitsAttempt {
      let pageSummary = await loadTikTokPageMediaSummary(
        from: page.url,
        expectedVideoID: page.id
      )
      if let resolved = resolvePlayableMedia(
        from: pageSummary.videoURLs,
        sourceURL: sourceURL,
        userAgent: Self.mobileUserAgent,
        cookies: []
      ) {
        return resolved
      }
      if pageSummary.confirmsNoVideo {
        return .noVideo
      }
    }

    let directTikTokCandidates = await loadTikTokAPIPlayURLs(
      awemeID: page.id,
      budget: budget
    )
    if let resolved = resolvePlayableMedia(
      from: directTikTokCandidates,
      sourceURL: sourceURL,
      userAgent: Self.tikTokAPIUserAgent,
      cookies: []
    ) {
      return resolved
    }

    if budget.permitsAttempt,
      let embedURL = URL(string: "https://www.tiktok.com/player/v1/\(page.id)")
    {
      let embedResult = await extractViaGenericSniff(
        sourceURL: embedURL,
        budget: budget
      )
      if case .ready = embedResult {
        return embedResult
      }
    }
    return .cannotExtract("could not find a usable video stream for this post.")
  }

  static func tikTokExtractionPage(for sourceURL: URL) -> (url: URL, id: String)? {
    guard SocialURLHeuristics.isTikTokHost(sourceURL),
      !SocialURLHeuristics.isTikTokPhotoURL(sourceURL)
    else { return nil }

    if let id = SocialURLHeuristics.tikTokPostIDFromPath(sourceURL) {
      return (sourceURL, id)
    }
    guard let id = SocialURLHeuristics.tikTokPostIDQueryItem(in: sourceURL)?.value else { return nil }
    // Short links still need their redirect. A query alone can otherwise load the home page.
    if SocialURLHeuristics.isTikTokShortURL(sourceURL) { return (sourceURL, id) }
    return (URL(string: "https://www.tiktok.com/@_/video/\(id)") ?? sourceURL, id)
  }

  func tiktokIDScore(
    url: URL, value: String, host: String, sourceURL: URL
  ) -> Int {
    mediaIdentityScore(
      expectedID: SocialURLHeuristics.tikTokPostID(from: sourceURL),
      candidateID: SocialURLHeuristics.tikTokPostID(fromCandidateURL: url),
      value: value,
      host: host,
      allowedHostTokens: ["tiktok", "byte", "akamaized"]
    )
  }

  private func loadTikTokPageMediaSummary(
    from sourceURL: URL,
    expectedVideoID: String
  ) async -> (videoURLs: [URL], confirmsNoVideo: Bool) {
    guard let page = await SocialMediaPageLoader.load(sourceURL, userAgent: Self.mobileUserAgent),
      let html = page.html
    else {
      return ([], false)
    }
    return Self.extractTikTokPageMediaSummary(
      fromHTML: html,
      expectedVideoID: expectedVideoID
    )
  }

  static func extractTikTokPageMediaSummary(
    fromHTML html: String,
    expectedVideoID: String
  ) -> (videoURLs: [URL], confirmsNoVideo: Bool) {
    var seen = Set<URL>()
    var urls: [URL] = []
    var foundImagePost = false

    for script in HTMLScriptContentScanner.contents(in: html) {
      guard let data = script.data(using: .utf8),
        let payload = try? JSONDecoder().decode(TikTokPagePayload.self, from: data)
      else {
        continue
      }
      let items = [
        payload.defaultScope.reflowVideoDetail,
        payload.defaultScope.legacyVideoDetail
      ].compactMap { $0?.itemInfo.itemStruct }
      guard let item = items.first(where: { $0.id == expectedVideoID }) else {
        continue
      }

      foundImagePost = foundImagePost || item.imagePost?.images.isEmpty == false
      for rawURL in [item.video?.playAddr, item.video?.downloadAddr].compactMap({ $0 }) {
        let normalized = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = normalized.lowercased()
        guard lower.hasPrefix("https://"), isLikelyMediaURLString(lower),
          let url = URL(string: normalized), seen.insert(url).inserted
        else {
          continue
        }
        urls.append(url)
      }
    }
    return (urls, foundImagePost && urls.isEmpty)
  }

  private func loadTikTokAPIPlayURLs(
    awemeID: String,
    budget: MediaDiscoveryBudget
  ) async -> [URL] {
    // Try endpoints sequentially — concurrent requests to TikTok's API
    // servers get rate-limited or blocked.
    for feedEndpoint in Self.tikTokFeedEndpoints {
      guard budget.permitsAttempt else { return [] }
      let urls = await loadTikTokFeedURLs(endpoint: feedEndpoint, awemeID: awemeID)
      if !urls.isEmpty {
        return urls
      }
    }
    return []
  }

  private func loadTikTokFeedURLs(endpoint feedEndpoint: String, awemeID: String) async -> [URL] {
    guard var components = URLComponents(string: feedEndpoint) else { return [] }
    components.queryItems = [URLQueryItem(name: "aweme_id", value: awemeID)]
    guard let endpoint = components.url else { return [] }

    var request = URLRequest(url: endpoint)
    request.httpMethod = "GET"
    request.setValue(Self.tikTokAPIUserAgent, forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.timeoutInterval = SocialVideoTimingDefaults.requestTimeout

    do {
      let (data, response) = try await URLSession.shared.data(for: request)
      guard let httpResponse = response as? HTTPURLResponse,
        (200..<300).contains(httpResponse.statusCode),
        !data.isEmpty
      else { return [] }

      let payload = try JSONDecoder().decode(TikTokFeedPayload.self, from: data)
      guard let item = payload.awemeList.first(where: { $0.awemeID == awemeID }) else {
        return []
      }

      var rawURLs: [String] = []
      rawURLs.append(contentsOf: item.video.playAddr.urlList)
      rawURLs.append(contentsOf: item.video.downloadAddr?.urlList ?? [])
      for bitRate in item.video.bitRates ?? [] {
        rawURLs.append(contentsOf: bitRate.playAddr.urlList)
      }

      var seen = Set<URL>()
      return rawURLs.compactMap { raw in
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, let url = URL(string: normalized), seen.insert(url).inserted else { return nil }
        return url
      }
    } catch {
      return []
    }
  }
}

private struct TikTokPagePayload: Decodable {
  let defaultScope: TikTokPageScope

  enum CodingKeys: String, CodingKey {
    case defaultScope = "__DEFAULT_SCOPE__"
  }
}

private struct TikTokPageScope: Decodable {
  let reflowVideoDetail: TikTokPageVideoDetail?
  let legacyVideoDetail: TikTokPageVideoDetail?

  enum CodingKeys: String, CodingKey {
    case reflowVideoDetail = "webapp.reflow.video.detail"
    case legacyVideoDetail = "webapp.video-detail"
  }
}

private struct TikTokPageVideoDetail: Decodable {
  let itemInfo: TikTokPageItemInfo
}

private struct TikTokPageItemInfo: Decodable {
  let itemStruct: TikTokPageItem
}

private struct TikTokPageItem: Decodable {
  let id: String
  let video: TikTokPageVideo?
  let imagePost: TikTokPageImagePost?
}

private struct TikTokPageVideo: Decodable {
  let playAddr: String?
  let downloadAddr: String?
}

private struct TikTokPageImagePost: Decodable {
  let images: [TikTokPageImage]
}

private struct TikTokPageImage: Decodable {}

private struct TikTokFeedPayload: Decodable {
  let awemeList: [TikTokFeedItem]

  enum CodingKeys: String, CodingKey {
    case awemeList = "aweme_list"
  }
}

private struct TikTokFeedItem: Decodable {
  let awemeID: String
  let video: TikTokFeedVideo

  enum CodingKeys: String, CodingKey {
    case awemeID = "aweme_id"
    case video
  }
}

private struct TikTokFeedVideo: Decodable {
  let playAddr: TikTokFeedAddress
  let downloadAddr: TikTokFeedAddress?
  let bitRates: [TikTokFeedBitRate]?

  enum CodingKeys: String, CodingKey {
    case playAddr = "play_addr"
    case downloadAddr = "download_addr"
    case bitRates = "bit_rate"
  }
}

private struct TikTokFeedBitRate: Decodable {
  let playAddr: TikTokFeedAddress

  enum CodingKeys: String, CodingKey {
    case playAddr = "play_addr"
  }
}

private struct TikTokFeedAddress: Decodable {
  let urlList: [String]

  enum CodingKeys: String, CodingKey {
    case urlList = "url_list"
  }
}
