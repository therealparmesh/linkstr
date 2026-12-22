import Foundation
import SwiftData

extension SessionMessageStore {
  func clearCachedMedia() throws {
    let files = try ManagedLocalFileScope.shared.files(in: .videos)
    try clearCachedMedia(messages: storageMessages(), including: files)
  }

  func managedStorageUsage() async throws -> ManagedStorageUsage {
    let (previews, videos) = try await Task.detached(priority: .utility) {
      func bytes(_ cache: ManagedLocalFileScope.Cache) throws -> Int64 {
        try ManagedLocalFileScope.shared.files(in: cache).reduce(0) { $0 + LocalFileMetrics.allocatedSize(at: $1) }
      }
      return try (bytes(.previews), bytes(.videos))
    }.value
    // A title can exist without a thumbnail, and iOS can evict files independently.
    func hasRecord(_ predicate: Predicate<SessionMessageEntity>) throws -> Bool {
      var request = FetchDescriptor(predicate: predicate)
      request.fetchLimit = 1
      return try modelContext.fetchCount(request) > 0
    }
    return try ManagedStorageUsage(
      previewBytes: previews, cachedMediaBytes: videos,
      hasPreviews: previews > 0
        || hasRecord(#Predicate { $0.encryptedMetadataTitle != nil || $0.encryptedThumbnailURL != nil }),
      hasDownloads: videos > 0 || hasRecord(#Predicate { $0.cachedMediaPath != nil || $0.cachedMediaSourceURL != nil })
    )
  }

  private func storageMessages() throws -> [SessionMessageEntity] {
    return try modelContext.fetch(FetchDescriptor<SessionMessageEntity>())
  }

  func clearCachedMedia(messages: [SessionMessageEntity], including files: Set<URL> = []) throws {
    var didChange = false
    var clearedMediaURLs = files
    for message in messages {
      if let cachedMediaURL = ManagedLocalFileScope.shared.managedFileURL(
        fromPath: message.cachedMediaPath)
      {
        clearedMediaURLs.insert(cachedMediaURL)
      }

      let hadCachedMedia =
        message.cachedMediaPath != nil
        || message.cachedMediaSourceURL != nil
      guard hadCachedMedia else { continue }

      message.cachedMediaPath = nil
      message.cachedMediaSourceURL = nil
      didChange = true
    }
    if didChange { try modelContext.save() }
    try removeUnreferencedFiles(clearedMediaURLs)
  }

  func clearCachedMetadata() throws {
    let messages = try storageMessages()
    var didChange = false
    var clearedThumbnailURLs = try ManagedLocalFileScope.shared.files(in: .previews)
    for message in messages {
      let currentThumbnailPath = ManagedLocalFileScope.shared.normalizedManagedPath(
        message.thumbnailURL)
      let hadCachedMetadata =
        message.encryptedMetadataTitle != nil
        || message.encryptedThumbnailURL != nil
        || message.metadataPreviewVersion != nil
      guard hadCachedMetadata else { continue }

      if let currentThumbnailPath {
        clearedThumbnailURLs.insert(URL(fileURLWithPath: currentThumbnailPath))
      }
      try message.setMetadata(title: nil, thumbnailURL: nil, previewVersion: nil)
      didChange = true
    }

    if didChange { try modelContext.save() }
    try removeUnreferencedFiles(clearedThumbnailURLs)
  }

  func managedStoredFileURLs(for messages: [SessionMessageEntity]) -> Set<URL> {
    Set(
      messages.flatMap { message in
        [
          ManagedLocalFileScope.shared.managedFileURL(fromPath: message.thumbnailURL),
          ManagedLocalFileScope.shared.managedFileURL(fromPath: message.cachedMediaPath)
        ].compactMap { $0 }
      }
    )
  }

  func removeManagedFiles(at fileURLs: Set<URL>) {
    try? removeUnreferencedFiles(fileURLs)
  }

  private func removeUnreferencedFiles(_ fileURLs: Set<URL>) throws {
    guard !fileURLs.isEmpty else { return }
    let remainingMessages = try storageMessages()
    var failure: Error?
    let retainedURLs = managedStoredFileURLs(for: remainingMessages)
    for fileURL in fileURLs.subtracting(retainedURLs) {
      ThumbnailImageCache.shared.removeImage(at: fileURL.path)
      do {
        try FileManager.default.removeItem(at: fileURL)
      } catch CocoaError.fileNoSuchFile {
        continue
      } catch {
        failure = error
      }
    }
    if let failure { throw failure }
  }
}
