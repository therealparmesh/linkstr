import SwiftUI

struct EditContactView: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var session: AppSession

  let contact: ContactEntity

  @FocusState private var isEditingField: Bool
  @State private var pendingRemoval: ContactEntity?
  @State private var alias: String
  @State private var aliasChanged = false

  init(contact: ContactEntity) {
    self.contact = contact
    _alias = State(initialValue: contact.localAlias ?? "")
  }

  var body: some View {
    let identity = session.resolvedIdentity(for: contact)
    ZStack {
      LinkstrBackgroundView()
      ScrollView {
        VStack(alignment: .leading, spacing: LinkstrTheme.sectionStackSpacing) {
          LinkstrInsetSection(title: "contact") {
            HStack(spacing: LinkstrTheme.rowSpacing) {
              LinkstrContactAvatar(name: identity.avatarName, size: LinkstrTheme.contactAvatarSize, seed: identity.npub)
              Text(identity.displayName).font(LinkstrTheme.font(.headline, weight: .semibold))
            }
          }

          LinkstrInsetSection(
            title: "private alias",
            footer: aliasChanged && canSaveAlias
              ? "your private alias changed on another device. save to replace it."
              : "only you see this alias."
          ) {
            TextField("optional alias", text: $alias, prompt: LinkstrTheme.placeholder("optional alias"))
              .focused($isEditingField)
              .font(LinkstrTheme.font(.subheadline))
              .textInputAutocapitalization(.words)
              .submitLabel(.done)
              .onSubmit(saveAlias)
              .linkstrInputField()
          }

          if let nostrChosenName = identity.chosenName {
            LinkstrInsetSection(title: "published nostr name") {
              Text(nostrChosenName)
                .font(LinkstrTheme.font(.footnote))
                .foregroundStyle(
                  contact.localAlias == nil
                    ? LinkstrTheme.textPrimary : LinkstrTheme.accentPink.opacity(0.88)
                )
                .lineLimit(3)
                .textSelection(.enabled)
                .linkstrInputField()
            }
          }

          LinkstrInsetSection(title: "public key (npub)") {
            Text(contact.npub)
              .typesettingLanguage(.init(languageCode: .unavailable))
              .font(LinkstrTheme.font(.footnote))
              .foregroundStyle(LinkstrTheme.textSecondary)
              .fixedSize(horizontal: false, vertical: true)
              .textSelection(.enabled)
              .linkstrInputField()
          }

          Button(role: .destructive) {
            pendingRemoval = contact
          } label: {
            LinkstrActionButtonLabel(title: "remove contact", systemImage: "person.crop.circle.badge.minus")
          }
          .linkstrDestructiveButton()
        }
        .linkstrPageContentLayout(topPadding: LinkstrTheme.pinnedPageContentTopPadding)
      }
      .linkstrKeyboardDismissal($isEditingField)
    }
    .onChange(of: persistedAlias) { previous, current in
      if normalizedAlias == previous { alias = current }
      aliasChanged = normalizedAlias != current
    }
    .contactRemoval(pending: $pendingRemoval) { dismiss() }
    .linkstrPinnedPageHeader {
      LinkstrPageHeader(title: "edit contact", backLabel: "back to contacts") {
        LinkstrHeaderButton(title: "save alias", icon: "checkmark", action: saveAlias)
          .disabled(!canSaveAlias)
      }
    }
    .linkstrNativeBackSwipe()
    .toolbarVisibility(.hidden, for: .navigationBar)
  }

  private func saveAlias() {
    guard canSaveAlias else { return }
    let didSave = session.updateContactAlias(.init(contact), alias: alias)
    if didSave {
      dismiss()
    }
  }

  private var canSaveAlias: Bool {
    normalizedAlias != persistedAlias
  }

  private var normalizedAlias: String {
    alias.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var persistedAlias: String {
    contact.localAlias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }
}
