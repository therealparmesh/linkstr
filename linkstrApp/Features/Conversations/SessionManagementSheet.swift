import SwiftData
import SwiftUI
import UIKit

struct SessionManagementSheet: View {
  enum Field: Hashable {
    case sessionName
    case search
  }

  @Environment(\.dismiss) var dismiss
  @EnvironmentObject var session: AppSession
  @Query
  var contacts: [ContactEntity]
  @Query
  var activeMembers: [SessionMemberEntity]

  let sessionEntity: SessionEntity

  struct PendingMemberChange: Identifiable {
    let member: ContactPresentation
    let isRemoving: Bool

    var id: String { member.id }
  }

  @State var draft = SessionEditDraft()
  @State var query = ""
  @State var pendingContactAddition: ContactPresentation?
  @State var pendingMemberChange: PendingMemberChange?
  @State var isSaving = false
  @State var isDeletingSession = false
  @State var isPresentingDeleteConfirmation = false
  @State var isPresentingAddContact = false
  @State var mutationFeedback = LinkstrSheetMutationFeedback()
  @FocusState var focusedField: Field?

  init(sessionEntity: SessionEntity) {
    self.sessionEntity = sessionEntity
    let ownerPubkey = sessionEntity.ownerPubkey
    let sessionID = sessionEntity.sessionID
    _contacts = Query(
      filter: #Predicate<ContactEntity> { contact in
        contact.ownerPubkey == ownerPubkey && contact.targetPubkey != ownerPubkey
      },
      sort: [SortDescriptor(\ContactEntity.createdAt)]
    )
    _activeMembers = Query(
      filter: #Predicate<SessionMemberEntity> { member in
        member.ownerPubkey == ownerPubkey
          && member.sessionID == sessionID
          && member.isActive == true
      },
      sort: [SortDescriptor(\SessionMemberEntity.createdAt)]
    )
  }

  var body: some View {
    let snapshot = SessionEditSnapshot(sessionEntity, members: Set(activeMembers.map(\.memberPubkey)))
    let orderedContacts = sortedContacts
    let index = orderedContacts.byPubkey
    let currentMembers = visibleCurrentMembers(contacts: index)
    let includesYou = session.identityService.pubkeyHex.map(draft.members.contains) ?? false
    let lookupPubkeys = orderedContacts.map(\.targetPubkey) + currentMembers.map(\.pubkey)

    NavigationStack {
      ZStack {
        LinkstrBackgroundView()
        ScrollView {
          VStack(alignment: .leading, spacing: LinkstrTheme.sectionStackSpacing) {
            LinkstrInsetSection(title: "session name", footer: creatorLabel(contacts: index)) {
              if canManageSession {
                TextField("session name", text: $draft.name, prompt: LinkstrTheme.placeholder("session name"))
                  .font(LinkstrTheme.font(.subheadline))
                  .focused($focusedField, equals: .sessionName)
                  .textInputAutocapitalization(.words)
                  .submitLabel(.done)
                  .onSubmit { focusedField = nil }
                  .linkstrInputField()
              } else {
                Text(sessionEntity.name)
                  .font(LinkstrTheme.font(.subheadline))
                  .foregroundStyle(LinkstrTheme.textPrimary)
                  .lineLimit(3)
                  .textSelection(.enabled)
                  .linkstrInputField()
              }
            }
            LinkstrInsetSection(
              title: "members",
              accessory: includesYou ? "\(draft.members.count) including you" : "\(draft.members.count)",
              footer: canManageSession ? "new members receive only links shared after they join." : nil
            ) {
              if currentMembers.isEmpty {
                Text(includesYou ? "only you are in this session." : "no active members.")
                  .font(LinkstrTheme.font(.footnote))
                  .foregroundStyle(LinkstrTheme.textSecondary)
              } else {
                VStack(spacing: 0) {
                  ForEach(currentMembers) { member in
                    let identity = member.identity
                    HStack(spacing: LinkstrTheme.rowSpacing) {
                      LinkstrContactAvatar(
                        name: identity.avatarName, size: LinkstrTheme.memberAvatarSize, seed: identity.npub
                      )
                      .accessibilityHidden(true)

                      LinkstrContactIdentityView(identity: identity)
                        .frame(maxWidth: .infinity, alignment: .leading)

                      if member.contact == nil {
                        LinkstrHeaderButton(
                          title: "add \(identity.displayName) to contacts", icon: "person.badge.plus"
                        ) {
                          pendingContactAddition = member
                        }
                      }

                      if canManageSession {
                        LinkstrHeaderButton(
                          title: "remove \(identity.displayName) from session",
                          icon: "person.badge.minus",
                          foreground: LinkstrTheme.destructive
                        ) {
                          pendingMemberChange = PendingMemberChange(member: member, isRemoving: true)
                        }
                      }
                    }
                    .padding(.vertical, LinkstrTheme.listRowVerticalPadding)
                    .contentShape(Rectangle())
                    .contextMenu {
                      Button("copy public key", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = identity.npub
                      }
                      if canManageSession {
                        Button("remove from session", systemImage: "person.badge.minus", role: .destructive) {
                          pendingMemberChange = PendingMemberChange(member: member, isRemoving: true)
                        }
                      }
                    }
                    .accessibilityAction(named: Text("copy public key")) { UIPasteboard.general.string = identity.npub }

                    if member.pubkey != currentMembers.last?.pubkey {
                      LinkstrListRowDivider(leadingInset: LinkstrTheme.memberAvatarSize + LinkstrTheme.rowSpacing)
                    }
                  }
                }
              }
            }

            if canManageSession {
              if let changes = pendingChanges(contacts: index) {
                LinkstrInsetSection(title: "changes to save") {
                  Text(changes).font(LinkstrTheme.font(.subheadline)).foregroundStyle(LinkstrTheme.textPrimary)
                }
              }
              managementSections(contacts: orderedContacts)
            } else {
              readOnlySections
            }
          }
          .linkstrPageContentLayout()
          .disabled(isSaving || isDeletingSession)
        }
      }
      .linkstrBarChrome()
      .linkstrSheetHeader(title: canManageSession ? "manage session" : "session members") {
        LinkstrHeaderButton(
          title: canManageSession ? "cancel" : "close", icon: "xmark"
        ) {
          dismiss()
        }
        .disabled(isSaving || isDeletingSession)
      } actions: {
        if canManageSession {
          LinkstrHeaderButton(title: "save session", icon: "checkmark", action: saveSession)
            .disabled(isSaving || isDeletingSession || !canSave)
        }
      }
      .contactAddition(pending: $pendingContactAddition)
      .sheet(item: $pendingMemberChange) { change in
        let member = change.member
        let isRemoving = change.isRemoving
        LinkstrConfirmationSheet(
          title: isRemoving ? "remove from session" : "add to session",
          message: isRemoving
            ? "remove \(member.identity.displayName) from this session when you save? your contacts stay unchanged."
            : "add \(member.identity.displayName) to this session when you save?",
          isDestructive: isRemoving,
          onConfirm: {
            mutationFeedback.clear()
            if isRemoving {
              draft.members.remove(member.pubkey)
            } else {
              draft.members.insert(member.pubkey)
            }
          }
        )
      }
      .sheet(isPresented: $isPresentingDeleteConfirmation) {
        LinkstrConfirmationSheet(
          title: "delete session",
          message:
            "linkstr notifies known members and removes this session from this device. "
            + "older copies may remain on relays.",
          onConfirm: {
            guard !isDeletingSession else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            mutationFeedback.clear()
            isDeletingSession = true
            Task { @MainActor in
              let result = await session.performFormMutation {
                await session.deleteSessionAwaitingRelay(sessionEntity)
              }
              isDeletingSession = false
              if result.didSucceed {
                dismiss()
              } else {
                mutationFeedback.record(errorMessage: result.errorMessage)
              }
            }
          }
        )
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if let footerStatus {
          LinkstrSheetStatusFooter(
            message: footerStatus.message,
            messageColor: footerStatus.color
          )
        }
      }
      .linkstrKeyboardDismissal($focusedField)
      .task(id: Set(lookupPubkeys)) {
        session.requestRemoteProfilesIfNeeded(pubkeyHexes: lookupPubkeys)
      }
      .onChange(of: snapshot, initial: true) { _, current in
        pendingMemberChange = nil
        draft.sync(current)
      }
      .onChange(of: draft.name) { _, _ in mutationFeedback.clear() }
      .alert("session updated", isPresented: $draft.needsReview) {
        Button("review changes") {}
      } message: {
        Text("another device updated this session. review the name and members before saving.")
      }
    }
    .interactiveDismissDisabled(isSaving || isDeletingSession)
    .sheet(isPresented: $isPresentingAddContact) {
      AddContactSheet()
    }
  }
}

struct SessionEditDraft {
  private(set) var original: SessionEditSnapshot?
  var name = ""
  var members = Set<String>()
  var needsReview = false

  var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  var hasChanges: Bool {
    guard let original else { return false }
    return trimmedName != original.name || members != original.members
  }

  mutating func sync(_ current: SessionEditSnapshot) {
    // Carry forward only explicit edits. A stale full set could reinvite a removed member.
    if let original, hasChanges {
      if trimmedName == original.name { name = current.name }
      let added = members.subtracting(original.members)
      let removed = original.members.subtracting(members)
      members = current.members.union(added).subtracting(removed)
    } else {
      name = current.name
      members = current.members
    }
    original = current
    needsReview = hasChanges
  }
}
