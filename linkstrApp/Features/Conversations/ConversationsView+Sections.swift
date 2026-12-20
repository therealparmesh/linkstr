import SwiftData
import SwiftUI
import UIKit

struct SessionPostsView: View {
  @Environment(\.dynamicTypeSize) var dynamicTypeSize
  @Environment(\.dismiss) var dismiss
  @EnvironmentObject var session: AppSession

  let ownerPubkey: String
  let sessionID: String

  @Query var sessionEntities: [SessionEntity]
  @Query var rootPosts: [SessionMessageEntity]
  @Query var contacts: [ContactEntity]
  @Query var members: [SessionMemberEntity]
  @Query var memberIntervals: [SessionMemberIntervalEntity]
  @Query var reactions: [SessionReactionEntity]

  @State var isPresentingNewPost = false
  @State var isPresentingMembers = false
  @State var postPendingNoteEdit: SessionMessageEntity?
  @State var postPendingDelete: SessionMessageEntity?
  @State var isDeletingPost = false
  @State var pendingScrollPostID: String?

  @State var showsWatch: Bool
  @State var watchPostID: String?
  @State var activeWatchPostID: String?
  @State var isPaging = false

  init(
    ownerPubkey: String, sessionID: String, scrollToPostID: String? = nil,
    startingWatchPostID: String? = nil
  ) {
    self.ownerPubkey = ownerPubkey
    self.sessionID = sessionID
    _pendingScrollPostID = State(initialValue: scrollToPostID)
    _showsWatch = State(initialValue: startingWatchPostID != nil)
    _watchPostID = State(initialValue: startingWatchPostID)

    let rootKindRaw = SessionMessageKind.root.rawValue
    _sessionEntities = Query(
      filter: #Predicate<SessionEntity> { session in
        session.ownerPubkey == ownerPubkey && session.sessionID == sessionID
      },
      sort: [SortDescriptor(\SessionEntity.updatedAt, order: .reverse)]
    )
    _rootPosts = Query(
      filter: #Predicate<SessionMessageEntity> { message in
        message.ownerPubkey == ownerPubkey
          && message.conversationID == sessionID
          && message.kindRaw == rootKindRaw
      },
      sort: [SortDescriptor(\.timestamp, order: .reverse), SortDescriptor(\.rootID, order: .reverse)]
    )
    _contacts = Query(
      filter: #Predicate<ContactEntity> { contact in
        contact.ownerPubkey == ownerPubkey
      },
      sort: [SortDescriptor(\ContactEntity.createdAt)]
    )
    _members = Query(
      filter: #Predicate<SessionMemberEntity> { member in
        member.ownerPubkey == ownerPubkey
          && member.sessionID == sessionID
          && member.isActive == true
      },
      sort: [SortDescriptor(\SessionMemberEntity.createdAt), SortDescriptor(\SessionMemberEntity.storageID)]
    )
    _memberIntervals = Query(
      filter: #Predicate<SessionMemberIntervalEntity> { interval in
        interval.ownerPubkey == ownerPubkey && interval.sessionID == sessionID
      },
      sort: [SortDescriptor(\SessionMemberIntervalEntity.startAt)]
    )
    _reactions = Query(
      filter: #Predicate<SessionReactionEntity> { reaction in
        reaction.ownerPubkey == ownerPubkey
          && reaction.sessionID == sessionID
          && reaction.isActive == true
      },
      sort: [SortDescriptor(\SessionReactionEntity.updatedAt, order: .reverse)]
    )
  }

  var sessionEntity: SessionEntity? {
    sessionEntities.first
  }

  var canManageSession: Bool {
    guard let sessionEntity else { return false }
    return session.canManageSession(for: sessionEntity)
  }

  var canShareLinks: Bool {
    let ownerHash = LocalDataCrypto.shared.digestHex(ownerPubkey)
    return members.contains { $0.memberMatchesHash(ownerHash) }
  }

  var hasUnreadLinks: Bool {
    let ownerHash = LocalDataCrypto.shared.digestHex(ownerPubkey)
    return rootPosts.contains { $0.readAt == nil && !$0.senderMatchesHash(ownerHash) }
  }

  private var composerMemberAvatars: [SessionMemberAvatar] {
    SessionMemberAvatar.grouped(
      members, sessionIDs: [sessionID], ownerHash: LocalDataCrypto.shared.digestHex(ownerPubkey),
      contacts: contacts.byPubkey, appSession: session
    )[sessionID, default: []]
  }

  static func firstWatchPost(in newestFirst: [SessionMessageEntity], ownerPubkey: String) -> SessionMessageEntity? {
    let ownerHash = LocalDataCrypto.shared.digestHex(ownerPubkey)
    return newestFirst.first { $0.readAt == nil && !$0.senderMatchesHash(ownerHash) } ?? newestFirst.first
  }

  func browsePosts() {
    showsWatch = false
  }

  func showPost(_ postID: String) {
    pendingScrollPostID = nil
    watchPostID = postID
    activeWatchPostID = postID
    isPaging = false
    showsWatch = true
  }

  @ViewBuilder
  private var timelineHeaderActions: some View {
    if !rootPosts.isEmpty {
      LinkstrHeaderButton(title: "open post viewer", icon: "play.rectangle") {
        if let post = Self.firstWatchPost(in: rootPosts, ownerPubkey: ownerPubkey) { showPost(post.rootID) }
      }
    }
    LinkstrHeaderButton(title: canManageSession ? "manage session" : "view members", icon: "person.2") {
      isPresentingMembers = true
    }
    if canShareLinks, !rootPosts.isEmpty {
      LinkstrHeaderButton(title: "share a link", icon: "square.and.pencil") { isPresentingNewPost = true }
    }
  }

  var body: some View {
    let sessionEntity = sessionEntity
    let profileLookupPubkeys =
      members.map(\.memberPubkey) + memberIntervals.map(\.memberPubkey)
      + rootPosts.map(\.senderPubkey) + reactions.map(\.senderPubkey)
    let isShowingWatch = sessionEntity != nil && showsWatch && !rootPosts.isEmpty
    ZStack {
      if let sessionEntity {
        timelineView()
          .linkstrPinnedPageHeader {
            LinkstrPageHeader(title: sessionEntity.name, backLabel: "back to sessions") { timelineHeaderActions }
          }
          .linkstrEdgeBack()
          .opacity(isShowingWatch ? 0 : 1)
          .allowsHitTesting(!isShowingWatch)
          .accessibilityHidden(isShowingWatch)
        if isShowingWatch {
          watchView()
        }
      } else {
        LinkstrCenteredEmptyStateView(
          title: "session unavailable",
          systemImage: "exclamationmark.triangle",
          description: "return to sessions to choose another one.",
          actionTitle: "back to sessions",
          actionSystemImage: "chevron.backward",
          action: { dismiss() }
        )
        .linkstrPinnedPageHeader {
          LinkstrPageHeader(title: "posts", backLabel: "back to sessions") { EmptyView() }
        }
        .linkstrEdgeBack()
      }
    }
    .scrollContentBackground(.hidden)
    .background(LinkstrBackgroundView())

    .toolbarVisibility(.hidden, for: .navigationBar, .tabBar)
    .sheet(isPresented: $isPresentingNewPost) {
      if let sessionEntity {
        NewPostSheet(sessionEntity: sessionEntity, memberAvatars: composerMemberAvatars)
      }
    }
    .sheet(isPresented: $isPresentingMembers) {
      if let sessionEntity {
        SessionManagementSheet(sessionEntity: sessionEntity)
      }
    }
    .sheet(item: $postPendingNoteEdit) { post in
      EditPostNoteSheet(post: post)
    }
    .sheet(item: $postPendingDelete) { post in
      LinkstrConfirmationSheet(
        title: "delete post",
        message: "linkstr sends a deletion request and removes this post from the session on this device.",
        onConfirm: {
          guard !isDeletingPost else { return }
          UINotificationFeedbackGenerator().notificationOccurred(.warning)
          isDeletingPost = true
          Task { @MainActor in
            await session.deletePostAwaitingRelay(post)
            isDeletingPost = false
          }
        }
      )
    }
    .task(id: Set(profileLookupPubkeys)) {
      session.requestRemoteProfilesIfNeeded(pubkeyHexes: profileLookupPubkeys)
    }
    .onChange(of: sessionEntity?.storageID) { previous, current in
      guard previous != nil, current == nil else { return }
      isPresentingNewPost = false
      isPresentingMembers = false
      postPendingNoteEdit = nil
      postPendingDelete = nil
      dismiss()
    }
    .onChange(of: rootPosts.isEmpty) { _, isEmpty in
      guard isEmpty else { return }
      showsWatch = false
      watchPostID = nil
      pendingScrollPostID = nil
    }
    .onDisappear {
      session.cancelPendingMetadataRefreshesForHiddenSession()
    }
  }
}

extension SessionPostsView {
  @ViewBuilder
  func timelinePostActions<Content: View>(_ postLink: Content, row: PostListRow) -> some View {
    if row.isOutgoing {
      let noteActionTitle = LinkstrPostPreview.text(row.post.note) == nil ? "add a note" : "edit note"
      postLink
        .contextMenu {
          if canShareLinks {
            Button(noteActionTitle, systemImage: "pencil") {
              postPendingNoteEdit = row.post
            }
          }
          Button(role: .destructive) {
            confirmTimelinePostDeletion(row.post)
          } label: {
            Label("delete post", systemImage: "trash")
          }
        }
        .accessibilityHint("long press for post actions.")
        .accessibilityActions {
          if canShareLinks {
            Button(noteActionTitle) {
              postPendingNoteEdit = row.post
            }
          }
          Button("delete post") { confirmTimelinePostDeletion(row.post) }
        }
    } else {
      postLink
    }
  }

  private func confirmTimelinePostDeletion(_ post: SessionMessageEntity) {
    guard !isDeletingPost else { return }
    UINotificationFeedbackGenerator().notificationOccurred(.warning)
    postPendingDelete = post
  }
}
