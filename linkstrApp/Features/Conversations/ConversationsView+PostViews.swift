import SwiftUI

extension SessionPostsView {
  func timelineView() -> some View {
    let contentState = contentState
    return ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: LinkstrTheme.listBlockSpacing) {
          if contentState.postCount > 0 {
            timelineSummary(contentState.postCountLabel)
          }

          if !contentState.canCreatePosts, contentState.postCount > 0 {
            LinkstrReadOnlyBanner()
          }

          if contentState.postCount == 0 {
            LinkstrCenteredEmptyStateView(
              title: "no posts yet",
              systemImage: contentState.canCreatePosts ? "link.badge.plus" : "link",
              description: contentState.canCreatePosts
                ? "share the first link with this session." : "this session is read-only.",
              actionTitle: contentState.canCreatePosts ? "share a link" : nil,
              actionSystemImage: "square.and.pencil",
              action: contentState.canCreatePosts ? { isPresentingNewPost = true } : nil
            )
            .frame(maxWidth: .infinity, minHeight: 260)
          }

          if !contentState.timelineRows.isEmpty {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(contentState.timelineRows) { row in
                timelineRow(row)
                  .id(row.id)
              }
            }
          }
        }
        .linkstrPageContentLayout(topPadding: LinkstrTheme.pinnedPageContentTopPadding)
      }
      .onChange(
        of: pendingScrollPostID.map { target in rootPosts.contains { $0.rootID == target } } == true,
        initial: true
      ) { _, isAvailable in
        guard isAvailable, let postID = pendingScrollPostID else { return }
        proxy.scrollTo(postID, anchor: .top)
        pendingScrollPostID = nil
      }
      .onScrollPhaseChange { _, phase in
        if phase == .tracking || phase == .interacting { pendingScrollPostID = nil }
      }
    }
  }

  private func timelineSummary(_ postCountLabel: String) -> some View {
    Text(postCountLabel)
      .font(LinkstrTheme.font(.caption, weight: .medium))
      .foregroundStyle(LinkstrTheme.textSecondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .overlay(alignment: .trailing) {
        if hasUnreadLinks {
          Button {
            session.markSessionRead(sessionID: sessionID, ownerPubkey: ownerPubkey)
          } label: {
            Group {
              let label = Label("mark all as read", systemImage: "checkmark.circle")
              if dynamicTypeSize.isAccessibilitySize {
                label.labelStyle(.iconOnly)
                  .font(.system(size: LinkstrTheme.toolbarSymbolSize, weight: .semibold))
              } else {
                label
              }
            }
            .font(LinkstrTheme.font(.footnote, weight: .semibold))
            .foregroundStyle(LinkstrTheme.accent)
            .frame(
              minWidth: LinkstrTheme.minimumInteractiveDimension, minHeight: LinkstrTheme.minimumInteractiveDimension
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
  }

  private var contentState: SessionPostsContentState {
    let myPubkey = session.identityService.pubkeyHex
    let contactIndex = contacts.byPubkey
    var identities: [String: LinkstrResolvedIdentity] = [:]
    func identity(for key: String) -> LinkstrResolvedIdentity {
      if let cached = identities[key] { return cached }
      let identity = session.resolvedIdentity(for: key, contacts: contactIndex)
      identities[key] = identity
      return identity
    }

    let reactionSummariesByPostID = makeReactionSummariesByPostID(
      reactions: reactions,
      myPubkey: myPubkey
    )
    let membershipRows = SessionMembershipTimelineBuilder.changes(
      from: memberIntervals.map {
        SessionMembershipTimelineInterval(
          memberPubkey: $0.memberPubkey,
          startAt: $0.startAt,
          endAt: $0.endAt
        )
      }
    ).map { change in
      let name = change.memberPubkey == myPubkey ? "you" : identity(for: change.memberPubkey).displayName
      return SessionMembershipChangeRow(change: change, displayName: name)
    }
    let entries =
      rootPosts.map(SessionTimelineEntry.post)
      + membershipRows.map(SessionTimelineEntry.membershipChange)
    let sortedEntries = entries.sorted { lhs, rhs in
      if lhs.timestamp != rhs.timestamp {
        return lhs.timestamp > rhs.timestamp
      }
      return lhs.sortPriority < rhs.sortPriority
    }
    let timelineRows: [SessionTimelineRow] = sortedEntries.enumerated().map { index, entry in
      switch entry {
      case .membershipChange(let change):
        return .membershipChange(change)
      case .post(let post):
        let previousPost = index > 0 ? sortedEntries[index - 1].post : nil
        let nextPost = index < sortedEntries.count - 1 ? sortedEntries[index + 1].post : nil
        let sender = identity(for: post.senderPubkey)
        let isOutgoing = post.senderPubkey == myPubkey
        return .post(
          PostListRow(
            post: post,
            sender: sender,
            isOutgoing: isOutgoing,
            showsSenderHeader: previousPost?.senderPubkey != post.senderPubkey,
            isFollowedBySameSender: nextPost?.senderPubkey == post.senderPubkey,
            hasUnreadPost: !isOutgoing && post.readAt == nil,
            reactionSummaries: reactionSummariesByPostID[post.rootID] ?? []
          )
        )
      }
    }

    return SessionPostsContentState(
      canCreatePosts: canShareLinks,
      postCount: rootPosts.count,
      timelineRows: timelineRows
    )
  }

  @ViewBuilder
  func timelineRow(_ row: SessionTimelineRow) -> some View {
    switch row {
    case .post(let postListRow):
      postRow(postListRow)
    case .membershipChange(let changeRow):
      SessionMembershipChangeRowView(row: changeRow)
    }
  }

  @ViewBuilder
  func postRow(_ row: PostListRow) -> some View {
    let postLink = Button {
      showPost(row.post.rootID)
    } label: {
      PostListRowView(row: row)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onAppear {
      session.refreshMetadataForVisiblePostIfNeeded(row.post)
    }

    timelinePostActions(postLink, row: row)
  }

  func makeReactionSummariesByPostID(
    reactions: [SessionReactionEntity],
    myPubkey: String?
  ) -> [String: [ReactionSummary]] {
    let reactionsByPostID = Dictionary(grouping: reactions, by: \.postID)
    var summariesByPostID: [String: [ReactionSummary]] = [:]
    summariesByPostID.reserveCapacity(reactionsByPostID.count)

    for (postID, reactionsForPost) in reactionsByPostID {
      summariesByPostID[postID] = ReactionSummary.summaries(
        from: reactionsForPost,
        myPubkey: myPubkey
      )
    }

    return summariesByPostID
  }

}

// MARK: - Post Card Views

struct PostListRowView: View {
  let row: PostListRow

  private var bottomSpacing: CGFloat {
    row.isFollowedBySameSender ? 6 : 14
  }

  var body: some View {
    VStack(alignment: .leading, spacing: LinkstrTheme.tightSpacing) {
      if row.showsSenderHeader {
        HStack(spacing: LinkstrTheme.compactSpacing) {
          LinkstrContactAvatar(
            name: row.sender.avatarName, size: 24, seed: row.sender.npub
          )
          .accessibilityHidden(true)
          Text(row.senderLabel)
            .font(LinkstrTheme.font(.caption, weight: .semibold))
            .foregroundStyle(row.isOutgoing ? LinkstrTheme.accent : LinkstrTheme.textSecondary)
        }
        .padding(.leading, LinkstrTheme.fieldHorizontalPadding)
      }

      PostCardView(row: row)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.bottom, bottomSpacing)
    .accessibilityCustomContent(LocalizedStringKey("sender"), row.senderLabel)
  }
}

struct PostCardView: View {
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let row: PostListRow
  private var post: SessionMessageEntity { row.post }

  var body: some View {
    let source = LinkstrPostPreview.source(for: post.url)
    let title = LinkstrPostPreview.title(for: post) ?? source ?? "link unavailable"
    HStack(alignment: .top, spacing: LinkstrTheme.rowSpacing) {
      if !dynamicTypeSize.isAccessibilitySize, LinkstrPostPreview.showsThumbnail(for: post) {
        LinkstrPostThumbnail(post: post, width: 58, height: 58, size: .listRow)
      }

      VStack(alignment: .leading, spacing: LinkstrTheme.compactSpacing) {
        Text(title)
          .font(LinkstrTheme.font(.headline, weight: .semibold))
          .foregroundStyle(LinkstrTheme.textPrimary)
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
          .fixedSize(horizontal: false, vertical: true)

        if let noteText = LinkstrPostPreview.text(post.note) {
          Text(noteText)
            .font(LinkstrTheme.font(.subheadline))
            .foregroundStyle(LinkstrTheme.textSecondary)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
        }

        if let source, source != title {
          let sourceLabel = Text(source)
            .font(LinkstrTheme.font(.caption, weight: .medium))
            .foregroundStyle(LinkstrTheme.textSecondary)
          ViewThatFits(in: .horizontal) {
            HStack(spacing: LinkstrTheme.compactSpacing) {
              sourceLabel
              timestamp
            }.fixedSize()
            VStack(alignment: .leading, spacing: LinkstrTheme.metaSpacing) {
              sourceLabel.lineLimit(2)
              timestamp
            }
          }
        } else {
          timestamp
        }

        if !row.reactionSummaries.isEmpty {
          LinkstrReactionRow(
            summaries: row.reactionSummaries,
            mode: .readOnly,
            onToggleEmoji: nil
          )
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      if !dynamicTypeSize.isAccessibilitySize {
        LinkstrDisclosureIndicator()
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, LinkstrTheme.fieldHorizontalPadding)
    .padding(.vertical, LinkstrTheme.fieldVerticalPadding)
    .linkstrCardSurface(
      fill: row.isOutgoing ? LinkstrTheme.panelElevated : LinkstrTheme.panel,
      border: row.isOutgoing ? LinkstrTheme.accent.opacity(0.22) : LinkstrTheme.separator
    )
  }

  private var timestamp: some View {
    HStack(spacing: LinkstrTheme.tightSpacing) {
      if row.hasUnreadPost {
        Circle()
          .fill(LinkstrTheme.accent)
          .frame(width: 7, height: 7)
          .accessibilityLabel("unread")
      }

      Text(post.timestamp.linkstrListTimestampLabel)
        .font(LinkstrTheme.font(.caption, weight: .medium))
        .foregroundStyle(LinkstrTheme.textSecondary)
    }
  }
}
