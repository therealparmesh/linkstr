import Foundation
import UniformTypeIdentifiers

#if LINKSTR_TESTS
  @testable import linkstr
#endif

enum SharedLinkExtractor {
  private struct ProviderCandidate {
    let provider: NSItemProvider
    let typeIdentifier: String
  }

  private static let preferredTypeIdentifiers = [
    UTType.url.identifier,
    UTType.plainText.identifier,
    UTType.text.identifier
  ]

  static func extract(
    from inputItems: [Any],
    completion: @escaping (String?) -> Void
  ) {
    let extractionPlan = makeExtractionPlan(from: inputItems)
    loadFirstURL(
      from: extractionPlan.candidates,
      directTexts: extractionPlan.directTexts,
      at: 0,
      completion: completion
    )
  }

  private static func makeExtractionPlan(
    from inputItems: [Any]
  ) -> (candidates: [ProviderCandidate], directTexts: [String]) {
    var attachments: [NSItemProvider] = []
    var directTexts: [String] = []

    for case let item as NSExtensionItem in inputItems {
      if let title = normalizedText(item.attributedTitle?.string) {
        directTexts.append(title)
      }
      if let contentText = normalizedText(item.attributedContentText?.string) {
        directTexts.insert(contentText, at: 0)
      }
      attachments.append(contentsOf: item.attachments ?? [])
    }

    var candidates: [ProviderCandidate] = []
    for typeIdentifier in preferredTypeIdentifiers {
      for provider in attachments where provider.hasItemConformingToTypeIdentifier(typeIdentifier) {
        if typeIdentifier == UTType.text.identifier,
          provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        {
          continue
        }
        candidates.append(ProviderCandidate(provider: provider, typeIdentifier: typeIdentifier))
      }
    }

    return (candidates, directTexts)
  }

  private static func loadFirstURL(
    from candidates: [ProviderCandidate],
    directTexts: [String],
    at index: Int,
    completion: @escaping (String?) -> Void
  ) {
    guard index < candidates.count else {
      completion(directTexts.lazy.compactMap(url(fromText:)).first)
      return
    }

    let candidate = candidates[index]
    candidate.provider.loadItem(
      forTypeIdentifier: candidate.typeIdentifier, options: nil
    ) { item, _ in
      DispatchQueue.main.async {
        if let item, let url = attachmentURL(item, type: candidate.typeIdentifier) {
          completion(url)
        } else {
          loadFirstURL(
            from: candidates,
            directTexts: directTexts,
            at: index + 1,
            completion: completion
          )
        }
      }
    }
  }

  private static func attachmentURL(_ item: Any, type: String) -> String? {
    // A URL supplied by NSItemProvider can arrive as an encoded NSURL instead of text.
    if type == UTType.url.identifier, let data = item as? Data,
      let url = try? NSURL.object(withItemProviderData: data, typeIdentifier: type),
      let normalized = urlString(from: url)
    {
      return normalized
    }
    return urlString(from: item)
  }

  private static func urlString(from item: Any) -> String? {
    if let url = item as? URL {
      return LinkstrDeepLinkCodec.webURL(fromInput: url.absoluteString)
    }

    if let string = item as? String {
      return url(fromText: string)
    }

    if let attributedString = item as? NSAttributedString {
      return url(fromText: attributedString.string)
    }

    if let data = item as? Data, let string = String(data: data, encoding: .utf8) {
      return url(fromText: string)
    }

    if let dictionary = item as? NSDictionary {
      return dictionary.allValues.lazy.compactMap(urlString(from:)).first
    }

    if let array = item as? NSArray {
      return array.lazy.compactMap(urlString(from:)).first
    }

    return nil
  }

  private static func url(fromText text: String) -> String? {
    guard let normalized = normalizedText(text) else { return nil }

    if !normalized.contains(where: \.isWhitespace), let directURL = LinkstrDeepLinkCodec.webURL(fromInput: normalized) {
      return directURL
    }

    guard let detector = linkDetector else { return nil }
    let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
    for match in detector.matches(in: normalized, options: [], range: nsRange) {
      guard let matchedURL = match.url,
        let url = LinkstrDeepLinkCodec.webURL(fromInput: matchedURL.absoluteString)
      else {
        continue
      }
      return url
    }

    return nil
  }

  private static func normalizedText(_ text: String?) -> String? {
    let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
  }

  private static let linkDetector = try? NSDataDetector(
    types: NSTextCheckingResult.CheckingType.link.rawValue
  )
}
