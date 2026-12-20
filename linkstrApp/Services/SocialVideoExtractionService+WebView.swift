import Foundation
import WebKit

extension SocialVideoExtractionService {
  func extractViaGenericSniff(
    sourceURL: URL,
    budget: MediaDiscoveryBudget
  ) async -> ExtractionState {
    let unavailable = ExtractionState.cannotExtract("could not find a usable video stream for this post.")
    guard let sourceURL = WebNavigationGuard.securePageURL(sourceURL) else { return unavailable }

    for userAgent in [Self.mobileUserAgent, Self.desktopUserAgent] {
      guard budget.permitsAttempt else { break }

      let page = await scrapeMediaURLsFromPage(
        sourceURL: sourceURL, userAgent: userAgent)

      if !page.candidates.isEmpty {
        let ranked = rankCandidates(page.candidates, sourceURL: sourceURL)
        if let resolved = resolvePlayableMedia(
          from: ranked,
          sourceURL: sourceURL,
          userAgent: userAgent,
          cookies: []
        ) {
          return resolved
        }
      }

      guard budget.permitsAttempt else { break }
      let sniffResult = await MediaCandidateCollector(
        sourceURL: sourceURL, userAgent: userAgent, excluding: page.related
      ).collect()
      let rankedCandidates = rankCandidates(sniffResult.urls, sourceURL: sourceURL)
      if let resolved = resolvePlayableMedia(
        from: rankedCandidates,
        sourceURL: sourceURL,
        userAgent: userAgent,
        cookies: sniffResult.cookies
      ) {
        return resolved
      }
    }

    return unavailable
  }

  private func scrapeMediaURLsFromPage(
    sourceURL: URL, userAgent: String
  ) async -> (candidates: [URL], related: Set<URL>) {
    guard let page = await SocialMediaPageLoader.loadForDiscovery(sourceURL, userAgent: userAgent),
      let html = page.html
    else { return ([], []) }
    let related =
      SocialURLHeuristics.isInstagramHost(sourceURL)
      ? Self.relatedInstagramVideos(in: html, pageURL: page.finalURL) : []
    return (Self.fallbackMediaURLs(in: html, excluding: related), related)
  }

  static func fallbackMediaURLs(in text: String, excluding related: Set<URL> = []) -> [URL] {
    let html = unescapeJSONStringLiterals(text)
    let regex = try? NSRegularExpression(pattern: #"https://[^"'\s<]+"#)
    guard let regex else { return [] }
    let nsRange = NSRange(html.startIndex..., in: html)
    let matches = regex.matches(in: html, range: nsRange)

    let candidates = matches.compactMap { match -> String? in
      guard let range = Range(match.range, in: html) else { return nil }
      let candidate = String(html[range])
      // Keep punctuation inside a quoted attribute or JSON string.
      if range.lowerBound > html.startIndex, range.upperBound < html.endIndex,
        "\"'".contains(html[range.upperBound]), html[html.index(before: range.lowerBound)] == html[range.upperBound]
      {
        return candidate
      }
      return candidate.trimmingCharacters(in: CharacterSet(charactersIn: ")]},"))
    }
    return pageVideoURLs(candidates, excluding: related)
  }

  /// Decode JSON-escaped text so that embedded URLs become plain `https://…`
  /// strings the regex scraper can extract.
  private static func unescapeJSONStringLiterals(_ text: String) -> String {
    guard
      let unicodeEscapePattern = try? NSRegularExpression(
        pattern: #"\\u([0-9A-Fa-f]{4})"#
      )
    else {
      return text
    }
    let nsText = text as NSString
    let fullRange = NSRange(location: 0, length: nsText.length)
    var result = text
    let matches = unicodeEscapePattern.matches(in: text, range: fullRange)
    for match in matches.reversed() {
      guard match.numberOfRanges > 1,
        let hexRange = Range(match.range(at: 1), in: result),
        let matchRange = Range(match.range, in: result),
        let scalar = UInt32(result[hexRange], radix: 16),
        let unicode = Unicode.Scalar(scalar)
      else { continue }
      result.replaceSubrange(matchRange, with: String(unicode))
    }

    result = result.replacingOccurrences(of: "\\/", with: "/")
    result = result.replacingOccurrences(of: "\\", with: "")

    return result
  }

  fileprivate static let injectionScript = """
    (function() {
      const candidatePattern = new RegExp(
        '(\\\\.m3u8|\\\\.mp4|mime_type=video_mp4|/aweme/v1/play/|/video/tos/|' +
        'playaddr|play_addr|video\\\\.xx\\\\.fbcdn\\\\.net|' +
        'cdninstagram\\\\.com.*\\\\.mp4|fbcdn\\\\.net.*/video|' +
        '(?:cdninstagram\\\\.com|fbcdn\\\\.net).*/o1/v/|video\\\\.twimg\\\\.com)', 'i');

      const send = (u) => {
        if (!u || typeof u !== 'string') return;
        if (candidatePattern.test(u)) {
          window.webkit.messageHandlers.linkstrVideo.postMessage(u);
        }
      };

      const scanTextForURLs = (text) => {
        if (!text || typeof text !== 'string') return;
        const matches = text.match(/https:\\/\\/[^\\"'\\s<]+/g);
        if (!matches) return;
        matches.forEach((raw) => {
          const normalized = raw
            .replace(/\\\\u([0-9A-Fa-f]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)))
            .replace(/\\\\\\//g, '/')
            .replace(/\\\\/g, '');
          send(normalized);
        });
      };

      const scanVideoElements = () => {
        document.querySelectorAll('video').forEach((v) => {
          send(v.currentSrc || v.src);
          if (v.srcObject && v.srcObject.url) {
            send(v.srcObject.url);
          }
        });
      };

      const scanResources = () => {
        try {
          performance.getEntriesByType('resource').forEach((entry) => send(entry.name));
        } catch (_) {}
      };

      const origFetch = window.fetch;
      window.fetch = function() {
        const requestLike = arguments[0];
        const url = requestLike && requestLike.url ? requestLike.url : requestLike;
        if (typeof url === 'string') send(url);
        return origFetch.apply(this, arguments).then((response) => {
          try {
            response.clone().text().then(scanTextForURLs).catch(() => {});
          } catch (_) {}
          return response;
        });
      };

      const origOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        if (typeof url === 'string') send(url);
        this.addEventListener('load', () => {
          try {
            if (typeof this.responseText === 'string') {
              scanTextForURLs(this.responseText);
            }
          } catch (_) {}
        });
        return origOpen.apply(this, arguments);
      };

      document.addEventListener('loadedmetadata', scanVideoElements, true);

      const observer = new MutationObserver(() => {
        scanVideoElements();
        scanResources();
      });

      observer.observe(document.documentElement || document.body, {
        childList: true,
        subtree: true,
        attributes: true
      });

      setInterval(() => {
        scanVideoElements();
        scanResources();
      }, 500);

      scanVideoElements();
      scanResources();
    })();
    """
}

@MainActor
private final class MediaCandidateCollector: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
  private let sourceURL: URL
  private let userAgent: String

  private var continuation: CheckedContinuation<[URL], Never>?
  private var discoveryDeadlineTask: Task<Void, Error>?
  private var candidateGraceTask: Task<Void, Error>?
  private var hasCommittedPage = false
  private var candidateSet: Set<URL>
  private var candidateOrder: [URL] = []

  init(sourceURL: URL, userAgent: String, excluding related: Set<URL>) {
    self.sourceURL = sourceURL
    self.userAgent = userAgent
    self.candidateSet = related
    super.init()
  }

  func collect() async -> (urls: [URL], cookies: [HTTPCookie]) {
    let config = WKWebViewConfiguration()
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    config.defaultWebpagePreferences.allowsContentJavaScript = true
    config.websiteDataStore = .nonPersistent()

    let controller = WKUserContentController()
    controller.add(self, name: "linkstrVideo")
    controller.addUserScript(
      WKUserScript(
        source: SocialVideoExtractionService.injectionScript,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
      )
    )
    config.userContentController = controller

    let webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = self
    webView.customUserAgent = userAgent
    defer {
      controller.removeScriptMessageHandler(forName: "linkstrVideo")
      webView.stopLoading()
      webView.navigationDelegate = nil
    }

    let urls = await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<[URL], Never>) in
        self.continuation = continuation
        if Task.isCancelled {
          finish()
          return
        }

        discoveryDeadlineTask = finishAfter(SocialVideoTimingDefaults.webViewProbeTimeout)
        webView.load(WebNavigationGuard.webViewRequest(for: sourceURL))
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        self?.finish()
      }
    }

    guard !Task.isCancelled, !urls.isEmpty else { return ([], []) }
    let cookies = await playbackCookies(from: config.websiteDataStore.httpCookieStore)
    return Task.isCancelled ? ([], []) : (urls, cookies)
  }

  private func finishAfter(_ seconds: TimeInterval) -> Task<Void, Error> {
    Task { [weak self] in
      try await Task.sleep(for: .seconds(seconds))
      self?.finish()
    }
  }

  // WebKit can stall after returning a video URL. Keep the URL if the cookie request times out.
  private func playbackCookies(from store: WKHTTPCookieStore) async -> [HTTPCookie] {
    let stream = AsyncStream<[HTTPCookie]> { continuation in
      let timeout = Task {
        try await Task.sleep(for: .seconds(SocialVideoTimingDefaults.requestTimeout))
        continuation.finish()
      }
      continuation.onTermination = { _ in timeout.cancel() }
      store.getAllCookies { cookies in
        continuation.yield(cookies)
        continuation.finish()
      }
    }
    var iterator = stream.makeAsyncIterator()
    return await iterator.next() ?? []
  }

  private static let highConfidencePatterns = [
    ".mp4", ".m3u8",
    "/aweme/v1/play/", "/video/tos/",
    "video.xx.fbcdn.net", "cdninstagram.com", "video.twimg.com"
  ]

  private func registerCandidate(_ url: URL, from frame: WKFrameInfo) {
    guard continuation != nil else { return }
    let origin = frame.securityOrigin
    guard origin.protocol == "https", origin.port == 0 || origin.port == 443,
      let frameOrigin = URL(string: "https://\(origin.host)"),
      WebNavigationGuard.allowsPage(frameOrigin, from: sourceURL),
      WebNavigationGuard.allowsMedia(url)
    else { return }

    let lower = url.absoluteString.lowercased()
    guard SocialVideoExtractionService.isLikelyMediaURLString(lower) else { return }

    if candidateSet.insert(url).inserted {
      candidateOrder.append(url)

      if Self.highConfidencePatterns.contains(where: lower.contains) {
        discoveryDeadlineTask?.cancel()
        discoveryDeadlineTask = nil

        guard candidateGraceTask == nil else { return }
        candidateGraceTask = finishAfter(SocialVideoTimingDefaults.candidateCollectionGracePeriod)
      }
    }
  }

  private func finish() {
    guard let continuation else { return }
    discoveryDeadlineTask?.cancel()
    candidateGraceTask?.cancel()
    continuation.resume(returning: candidateOrder)
    self.continuation = nil
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    hasCommittedPage = true
  }

  private func allowsNavigation(to url: URL, isMainFrame: Bool) -> Bool {
    if !isMainFrame { return WebNavigationGuard.allowsSubframe(url) }
    if WebNavigationGuard.allowsDiscoveryPage(url, from: sourceURL) { return true }
    // Blocking a later navigation still leaves the committed page able to report video.
    if !hasCommittedPage { finish() }
    return false
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor response: WKNavigationResponse,
    decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
  ) {
    let allowed = response.response.url.map { allowsNavigation(to: $0, isMainFrame: response.isForMainFrame) }
    decisionHandler(allowed == true ? .allow : .cancel)
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
    registerCandidate(url, from: navigationAction.sourceFrame)
    guard let frame = navigationAction.targetFrame else { return decisionHandler(.cancel) }
    decisionHandler(allowsNavigation(to: url, isMainFrame: frame.isMainFrame) ? .allow : .cancel)
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard message.name == "linkstrVideo",
      let body = message.body as? String,
      let url = URL(string: body)
    else {
      return
    }

    registerCandidate(url, from: message.frameInfo)
  }
}
