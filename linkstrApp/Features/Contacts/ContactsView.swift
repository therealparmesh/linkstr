import SwiftData
import SwiftUI
import UIKit

struct ContactsView: View {
  @EnvironmentObject private var session: AppSession
  @ObservedObject private var nostrService: NostrDMService
  let addContact: () -> Void
  let openAddedYou: () -> Void

  @Query
  private var contacts: [ContactEntity]

  @FocusState private var isEditingField: Bool
  @State private var selectedContact: ContactEntity?
  @State private var pendingContactRemoval: ContactEntity?
  @State private var query = ""

  init(
    ownerPubkey: String, openAddedYou: @escaping () -> Void, nostrService: NostrDMService,
    addContact: @escaping () -> Void
  ) {
    self.nostrService = nostrService
    self.openAddedYou = openAddedYou
    self.addContact = addContact
    _contacts = Query(
      filter: #Predicate<ContactEntity> { contact in
        contact.ownerPubkey == ownerPubkey
      },
      sort: [SortDescriptor(\ContactEntity.createdAt)]
    )
  }

  private var preparedContacts: [ContactPresentation] {
    contacts.map {
      ContactPresentation(pubkey: $0.targetPubkey, identity: session.resolvedIdentity(for: $0), contact: $0)
    }.sorted(by: ContactPresentation.ordered)
  }

  var body: some View {
    let profileLookupPubkeys = contacts.map(\.targetPubkey)

    ZStack {
      LinkstrBackgroundView()
      content
        .linkstrPinnedPageHeader {
          heading(showsAddContact: !contacts.isEmpty || nostrService.contactListLoadState != .ready)
        }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .contactRemoval(pending: $pendingContactRemoval)
    .onChange(of: contacts.map(\.persistentModelID)) { _, ids in
      if let selectedContact, !ids.contains(selectedContact.persistentModelID) { self.selectedContact = nil }
      if let pendingContactRemoval, !ids.contains(pendingContactRemoval.persistentModelID) {
        self.pendingContactRemoval = nil
      }
    }
    .task(id: Set(profileLookupPubkeys)) {
      session.requestRemoteProfilesIfNeeded(pubkeyHexes: profileLookupPubkeys)
    }
    .navigationDestination(item: $selectedContact) { contact in
      EditContactView(contact: contact)
    }
  }

  @ViewBuilder
  private var content: some View {
    let orderedContacts = preparedContacts
    let visibleContacts = ContactPresentation.filtered(orderedContacts, query: query)

    if orderedContacts.isEmpty {
      LinkstrEmptyPage {
        VStack(spacing: LinkstrTheme.sectionStackSpacing) {
          addedYouShortcut
            .padding(.horizontal, LinkstrTheme.screenHorizontalPadding)
            .padding(.top, LinkstrTheme.pinnedPageContentTopPadding)

          if nostrService.contactListLoadState == .unavailable {
            retryState
          } else if nostrService.contactListLoadState == .ready {
            LinkstrCenteredEmptyStateView(
              title: "no contacts",
              systemImage: "person.2.slash",
              description: "add people you want to share links with.",
              actionTitle: "add contact",
              actionSystemImage: "person.badge.plus",
              action: addContact
            )
          } else {
            LinkstrLoadingStateView(title: "loading contacts")
              .frame(maxHeight: .infinity)
          }
        }
        .linkstrReadableContent()
      }
    } else {
      ScrollView {
        VStack(alignment: .leading, spacing: LinkstrTheme.listBlockSpacing) {
          LinkstrSearchField(prompt: "search contacts", text: $query)
            .focused($isEditingField)
          addedYouShortcut

          if visibleContacts.isEmpty {
            LinkstrCenteredEmptyStateView(
              title: "no contacts found",
              systemImage: "magnifyingglass",
              description: "try another search.",
              actionTitle: "clear search",
              actionSystemImage: "xmark.circle",
              action: { query = "" }
            )
            .frame(maxWidth: .infinity, minHeight: 220)
          } else {
            LazyVStack(spacing: 0) {
              ForEach(visibleContacts) { row in
                if let contact = row.contact {
                  Button {
                    selectedContact = contact
                  } label: {
                    ContactRowView(identity: row.identity)
                  }
                  .buttonStyle(.plain)
                  .overlay(alignment: .bottom) {
                    LinkstrListRowDivider(leadingInset: LinkstrTheme.contactAvatarSize + LinkstrTheme.rowSpacing)
                  }
                  .contextMenu {
                    Button("copy public key", systemImage: "doc.on.doc") {
                      UIPasteboard.general.string = row.identity.npub
                    }
                    Button("remove contact", systemImage: "person.crop.circle.badge.minus", role: .destructive) {
                      pendingContactRemoval = contact
                    }
                  }
                  .accessibilityHint("edit contact")
                  .accessibilityAction(named: Text("copy public key")) {
                    UIPasteboard.general.string = row.identity.npub
                  }
                  .accessibilityAction(named: Text("remove contact")) { pendingContactRemoval = contact }
                }
              }
            }
          }
        }
        .linkstrPageContentLayout(topPadding: LinkstrTheme.pinnedPageContentTopPadding)
      }
      .linkstrKeyboardDismissal($isEditingField)
    }
  }

  private func heading(showsAddContact: Bool) -> some View {
    LinkstrPageHeader(title: "contacts") {
      if showsAddContact {
        LinkstrHeaderButton(title: "add contact", icon: "person.badge.plus", action: addContact)
      }
    }
  }

  private var addedYouShortcut: some View {
    LinkstrPageShortcut(title: "added you", icon: "person.crop.circle.badge.plus", action: openAddedYou)
      .accessibilityHint("view people who added you")
  }

  @ViewBuilder
  private var retryState: some View {
    if session.configuredRelays.contains(where: \.isEnabled) {
      LinkstrCenteredEmptyStateView(
        title: "couldn’t load contacts",
        systemImage: "wifi.exclamationmark",
        description: "check your connection and try again.",
        actionTitle: "try again",
        actionSystemImage: "arrow.clockwise",
        action: {
          session.startNostrIfPossible()
          nostrService.refreshFollowList()
        }
      )
    } else {
      NoEnabledRelaysView()
    }
  }
}

struct NoEnabledRelaysView: View {
  @Environment(LinkstrToastPresenter.self) private var presenter

  var body: some View {
    LinkstrCenteredEmptyStateView(
      title: "no relays enabled", systemImage: "antenna.radiowaves.left.and.right.slash",
      description: "enable a relay to sync your contacts.",
      actionTitle: "open relay settings", actionSystemImage: "gearshape",
      action: { presenter.openRelaySettings() }
    )
  }
}

private struct ContactRowView: View {
  let identity: LinkstrResolvedIdentity

  var body: some View {
    HStack(spacing: LinkstrTheme.rowSpacing) {
      LinkstrContactAvatar(name: identity.avatarName, size: LinkstrTheme.contactAvatarSize, seed: identity.npub)
        .accessibilityHidden(true)

      LinkstrContactIdentityView(identity: identity)
        .frame(maxWidth: .infinity, alignment: .leading)

      LinkstrDisclosureIndicator()
    }
    .padding(.vertical, LinkstrTheme.fieldVerticalPadding)
    .contentShape(Rectangle())
  }
}
