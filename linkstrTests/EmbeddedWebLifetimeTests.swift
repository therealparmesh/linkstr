import WebKit
import XCTest

@testable import linkstr

final class EmbeddedWebLifetimeTests: XCTestCase {
  func testWebViewSendsProjectReferrerOnlyToTheTikTokPlayer() throws {
    for raw in [
      "https://www.tiktok.com/player/v1/123456789",
      "HTTPS://WWW.TIKTOK.COM/player/v1/123456789"
    ] {
      let player = try XCTUnwrap(URL(string: raw))
      XCTAssertEqual(
        WebNavigationGuard.webViewRequest(for: player).value(forHTTPHeaderField: "Referer"),
        "https://github.com/therealparmesh/linkstr",
        raw
      )
    }
    for raw in [
      "https://www.tiktok.com/@example/video/123456789", "https://www.tiktok.com.example.org/player/v1/123456789",
      "https://www.youtube.com/embed/abc123", "https://www.instagram.com/reel/abc123/"
    ] {
      let url = try XCTUnwrap(URL(string: raw))
      XCTAssertNil(WebNavigationGuard.webViewRequest(for: url).value(forHTTPHeaderField: "Referer"), raw)
    }
  }

  func testEmbedAcceptsProviderRedirectsAndKeepsThirdPartyFramesOutOfTheMainPage() throws {
    let source = try XCTUnwrap(URL(string: "http://m.facebook.com:80/plugins/video.php?href=post"))
    XCTAssertEqual(
      WebNavigationGuard.securePageURL(source)?.absoluteString, "https://m.facebook.com/plugins/video.php?href=post"
    )
    let embed = EmbeddedWebSource.url(source)
    let redirected = try XCTUnwrap(URL(string: "https://www.facebook.com/plugins/video.php"))
    XCTAssertTrue(embed.allowsNavigation(to: redirected, isMainFrame: true))
    let widget = try XCTUnwrap(URL(string: "https://platform.twitter.com/embed/Tweet.html"))
    XCTAssertTrue(embed.allowsNavigation(to: widget, isMainFrame: false))
    XCTAssertFalse(embed.allowsNavigation(to: widget, isMainFrame: true))
    XCTAssertNil(
      WebNavigationGuard.securePageURL(
        try XCTUnwrap(URL(string: "https://www.facebook.com:99999999999999999999/"))
      )
    )
    for raw in [
      "http://m.facebook.com/", "https://facebook.com.example.org/", "https://user@facebook.com/",
      "https://www.facebook.com:8443/", "https://www.facebook.com:99999999999999999999/",
      "data:text/html,other", "file:///private/example", "linkstr://post"
    ] {
      XCTAssertFalse(embed.allowsNavigation(to: try XCTUnwrap(URL(string: raw)), isMainFrame: true), raw)
    }
  }

  func testInstagramDiscoveryStaysOnPostWhileVisiblePlayerCanShowSignIn() throws {
    let post = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/Abc123/"))
    let same = try XCTUnwrap(URL(string: "https://m.instagram.com/p/Abc123/?l=1"))
    let other = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/abc123/"))
    let outside = try XCTUnwrap(URL(string: "https://example.org/reel/Abc123/"))
    let login = try XCTUnwrap(URL(string: "https://www.instagram.com/accounts/login/"))
    XCTAssertTrue(WebNavigationGuard.allowsDiscoveryPage(same, from: post))
    for url in [other, outside, login] {
      XCTAssertFalse(WebNavigationGuard.allowsDiscoveryPage(url, from: post))
    }
    XCTAssertTrue(EmbeddedWebSource.url(post).allowsNavigation(to: login, isMainFrame: true))
  }

  func testFallbackAllowsXRedirectsWithoutTrustingThirdPartyMirrors() throws {
    let old = try XCTUnwrap(URL(string: "https://twitter.com/user/status/123"))
    let current = try XCTUnwrap(URL(string: "https://x.com/user/status/123"))
    let mirror = try XCTUnwrap(URL(string: "https://fixupx.com/user/status/123"))
    XCTAssertTrue(WebNavigationGuard.allowsPage(current, from: old))
    XCTAssertTrue(WebNavigationGuard.allowsPage(current, from: mirror))
    XCTAssertFalse(WebNavigationGuard.allowsPage(mirror, from: current))
  }

  @MainActor
  func testEmbedLinksOpenExternallyWithoutReplacingDocument() async throws {
    let coordinator = EmbeddedWebView.Coordinator()
    let configuration = WKWebViewConfiguration()
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.uiDelegate = coordinator
    webView.navigationDelegate = coordinator
    let base = try XCTUnwrap(URL(string: "https://telegram.org"))
    let document = """
      <body class="linkstr-embed-ready">
      <a id="profile" href="https://example.org/profile">profile</a>
      <button id="popup" onclick="window.open('https://example.org/popup')">open post</button>
      <iframe srcdoc="<a id='quote' target='_blank' href='https://example.org/quote'>quote</a>"></iframe>
      </body>
      """
    coordinator.source = .html(document: document, baseURL: base)
    let ready = expectation(description: "widget loads with the provider base URL")
    coordinator.onContentReadyChange = { if $0 { ready.fulfill() } }
    webView.loadHTMLString(document, baseURL: base)
    await fulfillment(of: [ready], timeout: 5)
    let initialURL = try XCTUnwrap(webView.url)
    XCTAssertEqual(initialURL.host, base.host)
    for id in ["profile", "quote", "popup"] {
      let opened = expectation(description: "opens the tapped link")
      coordinator.openLink = { url in
        XCTAssertEqual(url.absoluteString, "https://example.org/" + id)
        opened.fulfill()
      }
      let doc = id == "quote" ? "frames[0].document" : "document"
      _ = try await webView.evaluateJavaScript("\(doc).getElementById('\(id)').click(); true")
      await fulfillment(of: [opened], timeout: 3)
    }
    XCTAssertEqual(webView.url, initialURL)
  }

  @MainActor
  func testOldDocumentMetricsCannotUpdateReplacementDocument() async throws {
    let coordinator = EmbeddedWebView.Coordinator()
    let webView = DeferredMetricsWebView()
    var heights: [CGFloat] = []
    var readiness: [Bool] = []
    coordinator.onIntrinsicHeightChange = { heights.append($0) }
    coordinator.onContentReadyChange = { readiness.append($0) }
    defer { coordinator.clearHandlers() }

    coordinator.source = .html(document: "old document", baseURL: nil)
    coordinator.prepareForNewLoad()
    let oldPoll = expectation(description: "old document metric evaluation starts")
    webView.onEvaluation = { oldPoll.fulfill() }
    coordinator.webView(webView, didFinish: nil)
    await fulfillment(of: [oldPoll], timeout: 2)
    let oldCompletion = try XCTUnwrap(webView.pendingCompletion)

    coordinator.source = .html(document: "new document", baseURL: nil)
    coordinator.prepareForNewLoad()
    heights.removeAll()
    readiness.removeAll()
    oldCompletion(["height": CGFloat(900), "ready": true], nil)
    XCTAssertTrue(heights.isEmpty, "Old document height must not resize the replacement")
    XCTAssertTrue(readiness.isEmpty, "Old readiness must not reveal the replacement before it is ready")

    let newPoll = expectation(description: "replacement document metric evaluation starts")
    webView.onEvaluation = { newPoll.fulfill() }
    coordinator.webView(webView, didFinish: nil)
    await fulfillment(of: [newPoll], timeout: 2)
    let newCompletion = try XCTUnwrap(webView.pendingCompletion)
    newCompletion(["height": CGFloat(240), "ready": true], nil)
    XCTAssertEqual(heights, [240])
    XCTAssertEqual(readiness, [true])
  }
  @MainActor
  func testTwitterFallbackBecomesReadyWithoutReportingAVisiblePost() async throws {
    for stalledWidget in [false, true] {
      try await assertTwitterFallback(stalledWidget: stalledWidget)
    }
  }

  @MainActor
  private func assertTwitterFallback(stalledWidget: Bool) async throws {
    let coordinator = EmbeddedWebView.Coordinator()
    let handlerName = EmbeddedWebView.Coordinator.metricsHandlerName
    let config = WKWebViewConfiguration()
    config.userContentController.add(coordinator, name: handlerName)
    installManualTwitterFallbackTimer(in: config)
    let document = twitterDocument(stalledWidget: stalledWidget)
    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 600), configuration: config)
    coordinator.source = .html(document: document, baseURL: nil)
    webView.navigationDelegate = coordinator
    defer {
      config.userContentController.removeScriptMessageHandler(forName: handlerName)
      webView.navigationDelegate = nil
      webView.stopLoading()
    }

    let fallbackReady = expectation(description: "fallback is visible")
    let postRendered = expectation(description: "official widget is visible")
    var hasRenderedPost = false
    coordinator.onContentReadyChange = { if $0 { fallbackReady.fulfill() } }
    coordinator.onRenderedPostChange = {
      hasRenderedPost = $0
      if $0 { postRendered.fulfill() }
    }
    await loadEmbedFixture(document, in: webView)
    _ = try await webView.evaluateJavaScript("window.runFallbackTimer()")
    await fulfillment(of: [fallbackReady], timeout: 5)
    XCTAssertFalse(hasRenderedPost)

    try await verifyFallbackMessage(in: webView)
    _ = try await webView.evaluateJavaScript(
      """
      document.querySelector('#tweet-container').appendChild(document.createElement('twitter-widget'));
      true;
      """)
    await fulfillment(of: [postRendered], timeout: 5)
    XCTAssertTrue(hasRenderedPost)
    let fallback = try await webView.evaluateJavaScript("!!document.querySelector('.linkstr-embed-fallback')")
    XCTAssertEqual(fallback as? Bool, false, "Late success must remove recovery guidance")
    if stalledWidget {
      let placeholderSurvived = try await webView.evaluateJavaScript(
        "document.getElementById('pending-widget') != null"
      )
      XCTAssertEqual(placeholderSurvived as? Bool, true, "Do not destroy nodes owned by the provider")
    }
  }

  private func verifyFallbackMessage(in webView: WKWebView) async throws {
    let fallbackText = try await webView.evaluateJavaScript(
      "document.querySelector('.linkstr-embed-fallback')?.textContent ?? ''"
    )
    XCTAssertEqual(fallbackText as? String, EmbeddedWebSource.fallbackMessage)
    let fillsWidth = try await webView.evaluateJavaScript(
      """
      document.querySelector('.linkstr-embed-fallback').getBoundingClientRect().width >=
        document.querySelector('#tweet-container').clientWidth - 1
      """)
    XCTAssertEqual(fillsWidth as? Bool, true, "Provider placeholders must not squeeze recovery guidance")
  }

  private func installManualTwitterFallbackTimer(in config: WKWebViewConfiguration) {
    config.userContentController.addUserScript(
      WKUserScript(
        source: """
          const schedule = window.setTimeout;
          window.setTimeout = function(callback, delay, ...args) {
            if (delay === \(TwitterEmbedTimingDefaults.fallbackDelayMilliseconds)) {
              window.runFallbackTimer = () => { callback(...args); return true; };
              return 0;
            }
            return schedule.call(window, callback, delay, ...args);
          };
          """,
        injectionTime: .atDocumentStart, forMainFrameOnly: true
      ))
  }

  private func twitterDocument(stalledWidget: Bool) -> String {
    var document = TwitterEmbedDocumentBuilder.documentHTML(tweetID: "20")
      .replacingOccurrences(of: "https://platform.twitter.com/widgets.js", with: "data:text/javascript,")
    if stalledWidget {
      document = document.replacingOccurrences(
        of: "<script>",
        with: """
          <script>
          window.twttr = { widgets: { createTweet: (_, container) => {
            const placeholder = document.createElement('div');
            placeholder.id = 'pending-widget';
            container.appendChild(placeholder);
            return new Promise(() => {});
          } } };
          """)
    }
    return document
  }
}

@MainActor
private final class DeferredMetricsWebView: WKWebView {
  var pendingCompletion: (@MainActor @Sendable (Any?, Error?) -> Void)?
  var onEvaluation: (() -> Void)?

  override func evaluateJavaScript(
    _ javaScriptString: String, completionHandler: (@MainActor @Sendable (Any?, Error?) -> Void)? = nil
  ) {
    pendingCompletion = completionHandler
    let callback = onEvaluation
    onEvaluation = nil
    callback?()
  }
}
