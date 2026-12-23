import Foundation
import NostrSDK
import SwiftData

// MARK: - Own Profile & Link Metadata

extension AppSession {
  @discardableResult
  func updateOwnProfileName(
    _ profileName: String?,
    timeoutSeconds: TimeInterval = RelayMutationDefaults.timeoutSeconds,
    pollIntervalSeconds: TimeInterval = RelayMutationDefaults.pollIntervalSeconds
  ) async -> Bool {
    guard let keypair = identityService.keypair, let ownerPubkey = identityService.pubkeyHex else {
      composeError = "you're signed out. sign in to manage your profile."
      return false
    }

    let sourceService = nostrService
    let revision = (latestAppliedProfileMetadataCreatedAt, latestAppliedProfileMetadataEventID)
    let conflict = "your profile changed on another device. review your name before saving again."
    do {
      let normalizedProfileName = try NostrProfileMetadata.validatedOwnChosenName(profileName)
      try await prepareRelayMutationIfNeeded(
        timeoutSeconds: timeoutSeconds, pollIntervalSeconds: pollIntervalSeconds)
      try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
      let timestamp = try await nextPublicationTimestamp(
        after: latestAppliedProfileMetadataCreatedAt, subject: "profile",
        publicationOverridden: testingOverrides.publishRelayEvent != nil)
      try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
      guard revision == (latestAppliedProfileMetadataCreatedAt, latestAppliedProfileMetadataEventID) else {
        composeError = conflict
        return false
      }
      let content = try NostrProfileMetadata.mergedContent(
        existingContent: currentProfileMetadataContent, chosenName: normalizedProfileName)
      let event = try NostrEvent.Builder<NostrEvent>(kind: .metadata)
        .createdAt(timestamp).content(content).build(signedBy: keypair)
      if isRelayPublicationEnabledForCurrentProcess() {
        _ = try await publishEventAwaitingRelayAcceptance(event)
      }
      try checkMutationContext(ownerPubkey: ownerPubkey, sourceService: sourceService)
      guard
        event.id == latestAppliedProfileMetadataEventID
          || shouldApplyOwnProfileMetadata(createdAt: event.createdDate, eventID: event.id)
      else {
        composeError = conflict
        return false
      }
      try persistOwnProfileMetadataState(
        ownerPubkey: ownerPubkey, chosenName: normalizedProfileName, content: content,
        createdAt: event.createdDate, eventID: event.id)
      composeError = nil
      return true
    } catch MutationPreparationError.relayBlocked {
      return false
    } catch {
      reportMutationError(error, ownerPubkey: ownerPubkey, sourceService: sourceService)
      return false
    }
  }

  // MARK: - Link Metadata Queue

  func refreshMetadataForVisiblePostIfNeeded(_ message: SessionMessageEntity) {
    guard shouldFetchLinkMetadataForCurrentProcess() else { return }

    let storageID = message.storageID
    guard needsMetadataRefresh(message) else {
      metadataRefreshRetryAfterByStorageID.removeValue(forKey: storageID)
      return
    }
    guard !isMetadataRefreshCoolingDown(storageID: storageID) else { return }
    guard enqueuedMetadataStorageIDs.insert(storageID).inserted else { return }
    pendingMetadataRefreshes.append(storageID)
    processMetadataQueueIfNeeded()
  }

  func cancelPendingMetadataRefreshesForHiddenSession() {
    metadataRefreshQueueGeneration += 1
    pendingMetadataRefreshes.removeAll(keepingCapacity: true)
    pendingMetadataRefreshHead = 0
    if let activeMetadataRefreshStorageID {
      enqueuedMetadataStorageIDs = [activeMetadataRefreshStorageID]
    } else {
      enqueuedMetadataStorageIDs.removeAll()
      metadataRefreshTask?.cancel()
      metadataRefreshTask = nil
    }
  }

  func processMetadataQueueIfNeeded() {
    guard metadataRefreshTask == nil else { return }
    let generation = metadataRefreshQueueGeneration

    metadataRefreshTask = Task { @MainActor in
      var hasPendingSave = false
      while generation == metadataRefreshQueueGeneration,
        pendingMetadataRefreshHead < pendingMetadataRefreshes.count
      {
        let storageID = pendingMetadataRefreshes[pendingMetadataRefreshHead]
        pendingMetadataRefreshHead += 1
        activeMetadataRefreshStorageID = storageID

        let didUpdate = await refreshQueuedMetadata(storageID: storageID)
        guard !Task.isCancelled else { return }
        hasPendingSave = hasPendingSave || didUpdate
        enqueuedMetadataStorageIDs.remove(storageID)
        activeMetadataRefreshStorageID = nil
      }

      guard !Task.isCancelled else { return }
      if hasPendingSave {
        try? modelContext.save()
      }

      if generation == metadataRefreshQueueGeneration {
        pendingMetadataRefreshes.removeAll(keepingCapacity: true)
        pendingMetadataRefreshHead = 0
      }
      metadataRefreshTask = nil
      if generation != metadataRefreshQueueGeneration, !pendingMetadataRefreshes.isEmpty {
        processMetadataQueueIfNeeded()
      }
    }
  }

  private func refreshQueuedMetadata(storageID: String) async -> Bool {
    do {
      guard let message = try messageStore.message(storageID: storageID) else { return false }
      return try await refreshMetadata(for: message) == .updated
    } catch {
      guard !Task.isCancelled else { return false }
      report(error: error)
      return false
    }
  }

  enum PostPreviewRefreshResult {
    case updated
    case unchanged
    case unavailable
    case interrupted
  }

  func refreshMetadata(for message: SessionMessageEntity, force: Bool = false) async throws
    -> PostPreviewRefreshResult
  {
    guard let url = message.url else { return .unavailable }
    guard force || needsMetadataRefresh(message) else {
      metadataRefreshRetryAfterByStorageID.removeValue(forKey: message.storageID)
      return .interrupted
    }
    let storageID = message.storageID
    let owner = message.ownerPubkey

    let preview: LinkPreviewData?
    if let fetchLinkPreview = testingOverrides.fetchLinkPreview {
      preview = await fetchLinkPreview(url)
    } else {
      preview = await URLMetadataService.shared.fetchPreview(for: url)
    }
    guard !Task.isCancelled, identityService.pubkeyHex == owner,
      let message = try messageStore.message(storageID: storageID)
    else { return .interrupted }
    defer { updateMetadataRefreshCooldown(for: message) }
    guard let preview else { return .unavailable }
    return try applyFetchedPreview(preview, url: url, to: message)
  }

  private func applyFetchedPreview(
    _ preview: LinkPreviewData,
    url: String,
    to message: SessionMessageEntity
  ) throws -> PostPreviewRefreshResult {
    let currentPreviewVersion = LinkMetadataRefreshPolicy.currentPreviewVersion(
      for: message.linkType)
    let isVersionUpgrade = LinkMetadataRefreshPolicy.isOutdatedPreviewVersion(
      message.metadataPreviewVersion, for: message.linkType)

    let currentTitle = LinkMetadataRefreshPolicy.normalizedTitle(message.metadataTitle)
    let usableCurrentTitle = LinkstrPostPreview.displayTitle(currentTitle, for: url)
    let previewTitle = LinkstrPostPreview.displayTitle(preview.title, for: url)
    let currentThumbnail = ManagedLocalFileScope.shared.normalizedManagedPath(message.thumbnailURL)
    let previewThumbnail = ManagedLocalFileScope.shared.normalizedManagedPath(preview.thumbnailPath)
    guard previewTitle != nil || previewThumbnail != nil else { return .unavailable }

    let resolvedTitle = previewTitle ?? usableCurrentTitle
    let resolvedThumbnail =
      previewThumbnail
      ?? currentThumbnail.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }

    // Fresh artwork can replace the file at the same path; notify thumbnail views to reload it.
    guard
      isVersionUpgrade
        || resolvedTitle != currentTitle
        || resolvedThumbnail != currentThumbnail
        || previewThumbnail != nil
    else { return .unchanged }

    try message.setMetadata(
      title: resolvedTitle,
      thumbnailURL: resolvedThumbnail,
      previewVersion: currentPreviewVersion
    )
    return .updated
  }

  private func isMetadataRefreshCoolingDown(storageID: String) -> Bool {
    guard let retryAfter = metadataRefreshRetryAfterByStorageID[storageID] else { return false }
    guard retryAfter > .now else {
      metadataRefreshRetryAfterByStorageID.removeValue(forKey: storageID)
      return false
    }
    return true
  }

  private func updateMetadataRefreshCooldown(for message: SessionMessageEntity) {
    let storageID = message.storageID
    guard needsMetadataRefresh(message) else {
      metadataRefreshRetryAfterByStorageID.removeValue(forKey: storageID)
      return
    }

    if metadataRefreshRetryAfterByStorageID[storageID] == nil,
      metadataRefreshRetryAfterByStorageID.count >= CacheLimits.maximumEntryCount,
      let earliestStorageID = metadataRefreshRetryAfterByStorageID.min(by: {
        $0.value < $1.value
      })?.key
    {
      metadataRefreshRetryAfterByStorageID.removeValue(forKey: earliestStorageID)
    }

    let retryInterval =
      testingOverrides.metadataRefreshRetryInterval
      ?? AppSessionTimingDefaults.metadataRefreshRetryInterval
    metadataRefreshRetryAfterByStorageID[storageID] = .now.addingTimeInterval(retryInterval)
  }

  func needsMetadataRefresh(_ message: SessionMessageEntity) -> Bool {
    guard message.kind == .root else { return false }
    guard message.url != nil else { return false }
    return LinkMetadataRefreshPolicy.needsRefresh(
      linkType: message.linkType,
      title: message.metadataTitle,
      thumbnailPath: ManagedLocalFileScope.shared.normalizedManagedPath(message.thumbnailURL),
      previewVersion: message.metadataPreviewVersion
    )
  }

  func invalidateTransientMediaCaches(for url: URL) async {
    await URLMetadataService.shared.invalidate(for: url)
    await URLCanonicalizationService.shared.invalidate(for: url)

    switch URLClassifier.classify(url) {
    case .telegram:
      await TelegramPost.invalidate(url)
    case .twitter:
      await TwitterStatusResolutionService.shared.invalidate(for: url)
    case .instagram, .tiktok, .facebook:
      await SocialPostResolutionService.shared.invalidate(for: url)
    case .youtube, .rumble, .generic:
      break
    }
  }

  @discardableResult
  func refreshPostMetadata(_ message: SessionMessageEntity) async -> PostPreviewRefreshResult {
    let owner = message.ownerPubkey
    let storageID = message.storageID
    guard identityService.pubkeyHex == owner else { return .interrupted }
    do {
      if let urlString = message.url, let url = URL(string: urlString) {
        await invalidateTransientMediaCaches(for: url)
      }
      guard !Task.isCancelled, identityService.pubkeyHex == owner,
        let message = try messageStore.message(storageID: storageID)
      else { return .interrupted }
      let result = try await refreshMetadata(for: message, force: true)
      guard !Task.isCancelled, identityService.pubkeyHex == owner, result != .interrupted else {
        return .interrupted
      }
      if result == .updated {
        try modelContext.save()
      }
      composeError = nil
      return result
    } catch {
      guard !Task.isCancelled, identityService.pubkeyHex == owner else { return .interrupted }
      report(error: error)
      return .interrupted
    }
  }

  // MARK: - Profile Metadata State

  func persistIncomingProfileMetadata(_ incoming: ReceivedProfileMetadata) {
    guard let ownerPubkey = identityService.pubkeyHex else { return }
    let normalizedEventID = NostrValueNormalizer.normalizedEventID(incoming.eventID)

    if incoming.authorPubkey == ownerPubkey {
      guard shouldApplyOwnProfileMetadata(createdAt: incoming.createdAt, eventID: normalizedEventID) else { return }
      do {
        try persistOwnProfileMetadataState(
          ownerPubkey: ownerPubkey, chosenName: incoming.chosenName, content: incoming.rawContent,
          createdAt: incoming.createdAt, eventID: normalizedEventID)
      } catch {
        reportIncomingPersistenceError(error)
      }
      return
    }

    updateRemoteProfileSnapshot(
      pubkeyHex: incoming.authorPubkey,
      chosenName: incoming.chosenName,
      createdAt: incoming.createdAt,
      eventID: normalizedEventID
    )
  }

  func resetProfileMetadataStateInMemory() {
    latestAppliedProfileMetadataCreatedAt = nil
    latestAppliedProfileMetadataEventID = nil
    currentProfileMetadataContent = nil
    currentProfileName = nil
  }

  func loadPersistedProfileMetadataState(ownerPubkey: String) {
    do {
      let profileMetadata = try accountStateStore.profileMetadata(ownerPubkey: ownerPubkey)
      currentProfileName = NostrProfileMetadata.normalizedChosenName(profileMetadata.chosenName)
      currentProfileMetadataContent = profileMetadata.content
      latestAppliedProfileMetadataCreatedAt = profileMetadata.createdAt
      latestAppliedProfileMetadataEventID = NostrValueNormalizer.normalizedEventID(
        profileMetadata.eventID
      )
    } catch {
      resetProfileMetadataStateInMemory()
    }
  }

  private func shouldApplyOwnProfileMetadata(createdAt: Date, eventID: String?) -> Bool {
    NostrValueNormalizer.shouldApplyReplaceableEvent(
      currentUpdatedAt: latestAppliedProfileMetadataCreatedAt,
      currentEventID: latestAppliedProfileMetadataEventID,
      incomingUpdatedAt: createdAt, incomingEventID: eventID)
  }

  private func persistOwnProfileMetadataState(
    ownerPubkey: String, chosenName: String?, content: String?, createdAt: Date, eventID: String?
  ) throws {
    let normalizedChosenName = NostrProfileMetadata.normalizedChosenName(chosenName)
    let normalizedEventID = NostrValueNormalizer.normalizedEventID(eventID)
    let trimmedContent = content?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedContent = trimmedContent?.isEmpty == true ? nil : trimmedContent
    try accountStateStore.setProfileMetadata(
      ownerPubkey: ownerPubkey, chosenName: normalizedChosenName, content: normalizedContent,
      createdAt: createdAt, eventID: normalizedEventID)
    currentProfileName = normalizedChosenName
    currentProfileMetadataContent = normalizedContent
    latestAppliedProfileMetadataCreatedAt = createdAt
    latestAppliedProfileMetadataEventID = normalizedEventID
  }
}
