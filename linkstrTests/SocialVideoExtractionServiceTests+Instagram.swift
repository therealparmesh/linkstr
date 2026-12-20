import XCTest

@testable import linkstr

extension SocialVideoExtractionServiceTests {
  func testInstagramPageCombinesSignedCandidatesWithoutFoldingCase() throws {
    let page = try XCTUnwrap(URL(string: "https://m.instagram.com/reel/Requested/next/?site=mobile"))
    let first = "https://cdn.example.org/Clip.mp4?Sig=Ab%2Fc%3D&n=1&n=2+3"
    let second = first.replacingOccurrences(of: "Clip", with: "clip")
    let third = first.replacingOccurrences(of: "Sig=Ab", with: "Sig=ab")
    let html = """
      <script>{"code":"Requested","video_versions":[
        {"url":"\(first)"},{"url":"\(second)"},{"url":"https://device.local/clip.mp4"}
      ]}</script>
      <meta property="og:video" content="\(first)">
      <meta property="og:video:url" content="\(third)">
      <meta property="og:video" content="../Clip.mp4?Sig=Ab%2Fc&amp;n=1">
      <meta property="og:video" content="//user@cdn.example.org/movie.mp4">
      """
    let urls = SocialVideoExtractionService.extractInstagramPageVideoURLs(
      fromHTML: html, expectedPostID: "Requested", relativeTo: page)
    XCTAssertEqual(
      urls.map(\.absoluteString),
      [first, second, third, "https://m.instagram.com/reel/Requested/Clip.mp4?Sig=Ab%2Fc&n=1"])
  }

  func testInstagramFallbackExcludesRecommendationsButKeepsCarouselAndUnlabelledVideo() throws {
    let page = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/Requested/"))
    let child = "https://cdn.example.org/child.mp4"
    let other = "https://cdn.example.org/other.mp4"
    let clip = "https://cdn.example.org/clip.mp4?sig=Ab(123)"
    let html = """
      <script>{"items":[
        {"code":"Requested","carousel_media":[{"code":"Child","video_url":"\(child)"}]},
        {"code":"Related","video_versions":[{"url":"\(other)"},{"url":"\(child)"}]}
      ]}</script>
      <video src="\(clip)"></video>
      """
    let related = SocialVideoExtractionService.relatedInstagramVideos(in: html, pageURL: page)
    let urls = SocialVideoExtractionService.fallbackMediaURLs(in: html, excluding: related)
    XCTAssertEqual(urls.map(\.absoluteString), [child, clip])
  }

  func testSignedInstagramVideoWithoutMP4SuffixIsRecognizedOnBothCDNs() {
    for url in [
      "https://scontent-dfw5-2.cdninstagram.com/o1/v/t16/f2/m86/"
        + "8A4D5A0D62B8E6B4D3F1E9D3C7A4B8C?stp=dst-jpg_e15_fr_qp1080x1080"
        + "&_nc_ht=scontent-dfw5-2.cdninstagram.com&oe=67FA0D8F&oh=00_AYBexample",
      "https://scontent-lax3-2.xx.fbcdn.net/o1/v/t16/f2/m86/"
        + "2D6C9F7A8B4E1D3C5A7B9E2F4D6C8A0?stp=dst-jpg_e15_fr_qp1080x1080"
        + "&efg=eyJ2ZW5jb2RlX3RhZyI6InYxX3YxMCJ9"
        + "&_nc_ht=scontent-lax3-2.xx.fbcdn.net&oe=67FA0D8F&oh=00_AYBexample"
    ] {
      XCTAssertTrue(SocialVideoExtractionService.isLikelyMediaURLString(url.lowercased()), url)
    }
  }

  func testLikelyMediaURLRejectsInstagramCDNImageURL() {
    let url =
      "https://scontent-dfw5-2.cdninstagram.com/v/t51.82787-15/"
      + "611216339_17928777444190749_4481488707119326601_n.jpg"
      + "?stp=cmp1_dst-jpg_e35_s640x640_tt6&_nc_cat=108&ccb=7-5"
      + "&_nc_sid=18de74&_nc_ht=scontent-dfw5-2.cdninstagram.com&oe=69D1EEB6"

    XCTAssertFalse(SocialVideoExtractionService.isLikelyMediaURLString(url.lowercased()))
  }
}
