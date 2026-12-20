import SwiftData
import SwiftUI

struct ShareComposerView: View {
  @EnvironmentObject private var appSession: AppSession
  @EnvironmentObject private var deepLinkHandler: DeepLinkHandler
  let draft: LinkstrDeepLinkCodec.ShareDraft

  @Query private var sessions: [SessionEntity]
  @Query private var members: [SessionMemberEntity]
  @Query private var contacts: [ContactEntity]
  private let ownerPubkeyHash: String
  private let ownerPubkey: String
  private enum DestinationSheet: String, Identifiable {
    case picker, create
    var id: String { rawValue }
  }

  @State private var sheet: DestinationSheet?
  @State private var link: String
  @State private var note: String
  @State private var selectedSessionID: String?

  init(draft: LinkstrDeepLinkCodec.ShareDraft, ownerPubkey: String) {
    self.draft = draft
    self.ownerPubkey = ownerPubkey
    ownerPubkeyHash = LocalDataCrypto.shared.digestHex(ownerPubkey)
    _members = Query(
      filter: #Predicate<SessionMemberEntity> { $0.ownerPubkey == ownerPubkey && $0.isActive },
      sort: [SortDescriptor(\SessionMemberEntity.createdAt), SortDescriptor(\SessionMemberEntity.storageID)]
    )
    _contacts = Query(filter: #Predicate<ContactEntity> { $0.ownerPubkey == ownerPubkey })
    _link = State(initialValue: draft.url)
    _note = State(initialValue: draft.note ?? "")
    _sessions = Query(
      filter: #Predicate<SessionEntity> { session in
        session.ownerPubkey == ownerPubkey
      },
      sort: [SortDescriptor(\SessionEntity.updatedAt, order: .reverse)]
    )
  }

  private var activeSessions: [SessionEntity] {
    // The send operation rechecks membership at publication time.
    let now = Date.now
    let activeIDs = Set(
      members.lazy.filter {
        $0.memberPubkeyHash == ownerPubkeyHash && $0.updatedAt <= now
      }.map(\.sessionID))
    return sessions.filter { !$0.isArchived && activeIDs.contains($0.sessionID) }
  }

  private func memberAvatars(for sessionIDs: Set<String>) -> [String: [SessionMemberAvatar]] {
    let index = contacts.byPubkey
    return SessionMemberAvatar.grouped(
      members, sessionIDs: sessionIDs, ownerHash: ownerPubkeyHash, contacts: index, appSession: appSession
    )
  }

  var body: some View {
    let destinations = activeSessions
    let selected = destinations.first { $0.sessionID == selectedSessionID }
    let recipients = selected.map { memberAvatars(for: [$0.sessionID])[$0.sessionID, default: []] } ?? []
    let requestID = deepLinkHandler.latestRequestID
    LinkstrShareForm(
      target: selected, recipients: recipients, link: $link, note: $note,
      cancel: { deepLinkHandler.clearShareDraft(matching: draft) },
      onSent: { id, name in
        guard deepLinkHandler.latestRequestID == requestID, deepLinkHandler.pendingShareDraft == draft else { return }
        appSession.requestSessionNavigation(to: id)
        LinkstrToast.showSuccess("shared to \(name)")
        deepLinkHandler.clearShareDraft(matching: draft)
      },
      destination: { endEditing in
        selectedSessionRow(
          selected, recipients: recipients, hasDestinations: !destinations.isEmpty, endEditing: endEditing)
      }
    )
    .preferredColorScheme(.dark)
    .onAppear {
      if selectedSessionID == nil, destinations.count == 1 { selectedSessionID = destinations[0].sessionID }
    }
    .sheet(item: $sheet) { route in
      switch route {
      case .create:
        NewSessionSheet(ownerPubkey: ownerPubkey) { selectedSessionID = $0 }
      case .picker:
        ShareSessionPickerSheet(
          sessions: destinations,
          avatarsBySessionID: memberAvatars(for: Set(destinations.map(\.sessionID))),
          selectedSessionID: $selectedSessionID,
          createSession: { sheet = .create }
        )
        .presentationDetents([.fraction(0.86), .large])
        .presentationDragIndicator(.visible)
      }
    }
  }

  @ViewBuilder
  private func selectedSessionRow(
    _ selectedSession: SessionEntity?, recipients: [SessionMemberAvatar],
    hasDestinations: Bool, endEditing: @escaping () -> Void
  ) -> some View {
    if hasDestinations {
      Button {
        endEditing()
        sheet = .picker
      } label: {
        if let selectedSession {
          ShareSelectedSessionRow(session: selectedSession, memberAvatars: recipients, isSelectable: true)
        } else {
          LinkstrActionButtonLabel(title: "choose a session", systemImage: "bubble.left.and.bubble.right")
            .foregroundStyle(LinkstrTheme.accent)
            .frame(minHeight: 50)
            .linkstrInputField()
        }
      }
      .buttonStyle(.plain)
      .accessibilityHint("choose where to share this link")
    } else {
      LinkstrCenteredEmptyStateView(
        title: "no active sessions",
        systemImage: "bubble.left.and.bubble.right",
        description: "create a session to share this link.",
        actionTitle: "new session", actionSystemImage: "plus",
        action: {
          endEditing()
          sheet = .create
        }
      )
      .frame(maxWidth: .infinity, minHeight: 140)
    }
  }
}
