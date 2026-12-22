import Foundation
import NostrSDK

// MARK: - Post Creation & Deletion

extension AppSession {
  @discardableResult
  func createSessionPostAwaitingRelay(
    url: String,
    note: String?,
    session: SessionEntity,
    reviewedPeerPubkeys: Set<String>,
    timeoutSeconds: TimeInterval = RelayMutationDefaults.timeoutSeconds,
    pollIntervalSeconds: TimeInterval = RelayMutationDefaults.pollIntervalSeconds
  ) async -> Bool {
    let owner = session.ownerPubkey
    let sessionID = session.sessionID
    guard owner == identityService.pubkeyHex else {
      composeError = "this session belongs to a different account."
      return false
    }
    guard let normalizedURL = LinkstrURLValidator.normalizedWebURL(from: url) else {
      composeError = "enter a valid link."
      return false
    }
    guard isCurrentUserActiveMember(of: session) else {
      composeError = "you're no longer a member of this session."
      return false
    }
    let sourceService = nostrService
    do {
      try await prepareRelayMutationIfNeeded(
        timeoutSeconds: timeoutSeconds, pollIntervalSeconds: pollIntervalSeconds)
      try checkMutationContext(ownerPubkey: owner, sourceService: sourceService)
    } catch MutationPreparationError.relayBlocked {
      return false
    } catch {
      reportMutationError(error, ownerPubkey: owner, sourceService: sourceService)
      return false
    }

    guard
      let recipients = resolveOutboundRecipients(
        sessionID: sessionID, ownerPubkey: owner, senderPubkey: owner
      )
    else { return false }
    // Membership can change between the tap and the first line of the send task.
    guard recipients.allSatisfy({ $0 == owner || reviewedPeerPubkeys.contains($0) }) else {
      composeError = "session members changed. review the recipients before sharing again."
      return false
    }
    let draft = RootPostDraft(
      ownerPubkey: owner, sessionID: sessionID, recipientPubkeys: recipients, normalizedURL: normalizedURL, note: note)
    if !isRelayPublicationEnabledForCurrentProcess() {
      return createPostLocally(draft)
    }
    return await createPostAwaitingRelayDelivery(draft)
  }

  @discardableResult
  private func createPostLocally(_ draft: RootPostDraft) -> Bool {
    do {
      let eventID = makeLocalEventID()
      guard try persistSentRootPost(draft, receipt: localSendReceipt(withRumorEventID: eventID)) else { return false }
      composeError = nil
      return true
    } catch {
      report(error: error)
      return false
    }
  }

  @discardableResult
  func deletePostAwaitingRelay(
    _ post: SessionMessageEntity,
    timeoutSeconds: TimeInterval = RelayMutationDefaults.timeoutSeconds,
    pollIntervalSeconds: TimeInterval = RelayMutationDefaults.pollIntervalSeconds
  ) async -> Bool {
    guard !Task.isCancelled else { return false }
    guard let keypair = identityService.keypair else {
      composeError = "you're signed out. sign in to manage this post."
      return false
    }
    let owner = keypair.publicKey.hex
    guard canDeletePost(post, owner: owner) else { return false }
    let storageID = post.storageID
    let sourceService = nostrService
    do {
      try await prepareRelayMutationIfNeeded(
        timeoutSeconds: timeoutSeconds, pollIntervalSeconds: pollIntervalSeconds
      )
      try checkMutationContext(ownerPubkey: owner, sourceService: sourceService)
      guard let current = try messageStore.message(storageID: storageID) else {
        composeError = "this post is no longer available."
        return false
      }
      guard canDeletePost(current, owner: owner) else { return false }
      let draft = try makeRootDeletionDraft(post: current, owner: owner)
      if isRelayPublicationEnabledForCurrentProcess() {
        return await performRelayPostDeletion(draft: draft, keypair: keypair)
      }
      try persistRootDeletion(draft, eventID: makeLocalEventID())
      composeError = nil
      return true
    } catch MutationPreparationError.relayBlocked {
      return false
    } catch {
      reportMutationError(error, ownerPubkey: owner, sourceService: sourceService)
      return false
    }
  }

  private func performRelayPostDeletion(draft: RootDeletionDraft, keypair: Keypair) async -> Bool {
    let sourceService = nostrService
    do {
      let deletionRequestEventID: String?
      if draft.publishedTransportEventIDs.isEmpty {
        deletionRequestEventID = nil
      } else {
        deletionRequestEventID = try await publishEventAwaitingRelayAcceptance(
          makeRelayDeletionEvent(
            publishedTransportEventIDs: draft.publishedTransportEventIDs,
            reason: "linkstr post deletion request",
            signedBy: keypair
          )
        )
      }
      try checkMutationContext(ownerPubkey: draft.ownerPubkey, sourceService: sourceService)

      let deletionWatermarkEventID: String
      do {
        deletionWatermarkEventID = try await sendPayloadAwaitingRelayAcceptance(
          payload: draft.payload,
          recipientPubkeyHexes: draft.recipientPubkeys
        ).rumorEventID
      } catch {
        try checkMutationContext(ownerPubkey: draft.ownerPubkey, sourceService: sourceService)
        if let deletionRequestEventID {
          try persistRootDeletion(draft, eventID: deletionRequestEventID)
          composeError = "post deleted, but other members may keep seeing it until sync catches up."
          return true
        }
        throw error
      }

      try checkMutationContext(ownerPubkey: draft.ownerPubkey, sourceService: sourceService)
      try persistRootDeletion(draft, eventID: deletionWatermarkEventID)
      if deletionRequestEventID == nil {
        composeError =
          "post deleted, but relay deletion is unavailable for older copies of this post."
      } else {
        composeError = nil
      }
      return true
    } catch {
      reportMutationError(error, ownerPubkey: draft.ownerPubkey, sourceService: sourceService)
      return false
    }
  }

  private func createPostAwaitingRelayDelivery(_ draft: RootPostDraft) async -> Bool {
    let sourceService = nostrService
    do {
      let receipt = try await sendPayloadAwaitingRelayAcceptance(
        payload: draft.payload,
        recipientPubkeyHexes: draft.recipientPubkeys
      )
      try checkMutationContext(ownerPubkey: draft.ownerPubkey, sourceService: sourceService)
      guard try persistSentRootPost(draft, receipt: receipt) else { return false }
      schedulePushEnqueue(
        PushEnqueueRequest(
          notificationType: "new_post",
          eventID: receipt.rumorEventID,
          conversationID: draft.payload.conversationID,
          recipientPubkeys: draft.recipientPubkeys,
          emoji: nil
        )
      )
      composeError = nil
      return true
    } catch {
      reportMutationError(error, ownerPubkey: draft.ownerPubkey, sourceService: sourceService)
      return false
    }
  }
}

// MARK: - Post Draft Construction & Persistence

extension AppSession {
  private func canDeletePost(_ post: SessionMessageEntity, owner: String) -> Bool {
    guard post.kind == .root else {
      composeError = "only root posts can be deleted."
      return false
    }
    guard post.ownerPubkey == owner else {
      composeError = "this post belongs to a different account."
      return false
    }
    guard post.senderMatchesHash(LocalDataCrypto.shared.digestHex(owner)) else {
      composeError = "you can only delete posts you sent."
      return false
    }
    return true
  }

  private func makeRootDeletionDraft(post: SessionMessageEntity, owner: String) throws -> RootDeletionDraft {
    RootDeletionDraft(
      payload: LinkstrPayload(
        conversationID: post.conversationID,
        rootID: post.rootID,
        kind: .rootDelete,
        url: nil,
        note: nil,
        timestamp: Int64(Date.now.timeIntervalSince1970)
      ),
      ownerPubkey: owner,
      recipientPubkeys: try resolveDeletionRecipients(sessionID: post.conversationID, ownerPubkey: owner),
      publishedTransportEventIDs: post.publishedTransportEventIDs
    )
  }

  private func persistSentRootPost(_ draft: RootPostDraft, receipt: SentPayloadReceipt) throws -> Bool {
    let owner = draft.ownerPubkey
    let postID = receipt.rumorEventID
    let sessionID = draft.payload.conversationID
    guard try !hasDeletedSession(ownerPubkey: owner, sessionID: sessionID),
      let session = try messageStore.session(sessionID: sessionID, ownerPubkey: owner)
    else {
      composeError = "this session is no longer available."
      return false
    }
    guard
      try !messageStore.hasRootDeletion(
        ownerPubkey: owner, sessionID: sessionID, rootID: postID, deletedByPubkey: owner)
    else {
      composeError = "this post is no longer available."
      return false
    }
    let timestamp = Date(timeIntervalSince1970: TimeInterval(draft.payload.timestamp))
    if try saveSentRootPost(draft, receipt: receipt, session: session, timestamp: timestamp) {
      return true
    }
    if !pendingIncomingMessages.isEmpty {
      drainPendingIncomingMessagesIfNeeded()
      // Another device can delete the post before our relay confirms the send.
      guard try messageStore.rootPost(ownerPubkey: owner, sessionID: sessionID, rootID: postID) != nil else {
        composeError = "this post is no longer available."
        return false
      }
    }
    return true
  }

  /// Returns true when updating an existing echoed root post; false when inserting a new post.
  private func saveSentRootPost(
    _ draft: RootPostDraft, receipt: SentPayloadReceipt, session: SessionEntity, timestamp: Date
  ) throws -> Bool {
    let owner = draft.ownerPubkey
    let postID = receipt.rumorEventID
    let sessionID = draft.payload.conversationID
    let previousUpdatedAt = session.updatedAt
    session.updatedAt = max(session.updatedAt, timestamp)
    if let existing = try messageStore.rootPost(ownerPubkey: owner, sessionID: sessionID, rootID: postID) {
      let previousStorage = existing.publishedTransportEventIDsStorage
      existing.appendPublishedTransportEventIDs(receipt.publishedEventIDs)
      do {
        try modelContext.save()
        return true
      } catch {
        existing.publishedTransportEventIDsStorage = previousStorage
        session.updatedAt = previousUpdatedAt
        throw error
      }
    }
    let message = try SessionMessageEntity(
      eventID: postID,
      ownerPubkey: owner,
      conversationID: sessionID,
      rootID: postID,
      kind: .root,
      senderPubkey: owner,
      url: draft.normalizedURL,
      note: draft.payload.note,
      timestamp: timestamp,
      isArchived: session.isArchived,
      readAt: .now,
      linkType: URLClassifier.classify(draft.normalizedURL),
      publishedTransportEventIDs: receipt.publishedEventIDs
    )
    do {
      try messageStore.insert(message)
      return false
    } catch {
      session.updatedAt = previousUpdatedAt
      throw error
    }
  }

  private func persistRootDeletion(_ draft: RootDeletionDraft, eventID: String) throws {
    try messageStore.applyRootDeletion(
      ApplyRootDeletionParams(
        ownerPubkey: draft.ownerPubkey,
        sessionID: draft.payload.conversationID,
        rootID: draft.payload.rootID,
        deletedByPubkey: draft.ownerPubkey,
        updatedAt: Date(timeIntervalSince1970: TimeInterval(draft.payload.timestamp)),
        eventID: eventID
      ))
    discardPendingPostUpdates(
      sessionID: draft.payload.conversationID,
      rootID: draft.payload.rootID
    )
  }

  func makeRelayDeletionEvent(
    publishedTransportEventIDs: [String],
    reason: String,
    signedBy keypair: Keypair
  ) throws -> NostrEvent {
    let normalizedEventIDs =
      publishedTransportEventIDs.compactMap(NostrValueNormalizer.normalizedEventID)
    guard !normalizedEventIDs.isEmpty else {
      throw LinkstrPayloadError.invalidRootID
    }

    let eventTags = try normalizedEventIDs.map { try Tag.custom(name: "e", value: $0) }

    return try NostrEvent.Builder<NostrEvent>(kind: .deletion)
      .content(reason)
      .appendTags(contentsOf: eventTags)
      .appendTags(try Tag.custom(name: "k", value: String(EventKind.giftWrap.rawValue)))
      .build(signedBy: keypair)
  }
}
