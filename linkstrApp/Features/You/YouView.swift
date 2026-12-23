import SwiftUI
import UIKit

struct YouView: View {
  @EnvironmentObject private var session: AppSession
  let openSettings: () -> Void
  @State private var qrImage: UIImage?
  @State private var isEditingProfile = false
  @State private var profileNameDraft = ""
  @State private var isSavingProfileName = false
  @State private var profileFeedback = LinkstrSheetMutationFeedback()
  @FocusState private var isProfileNameFieldFocused: Bool

  var body: some View {
    ZStack {
      LinkstrBackgroundView()
      content
        .linkstrPinnedPageHeader {
          LinkstrPageHeader(title: "you") {
            LinkstrHeaderButton(title: "settings", icon: "gearshape", action: openSettings)
          }
        }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .onChange(of: session.currentProfileName) { previous, _ in
      guard !isSavingProfileName else { return }
      if !isEditingProfile || !canSaveProfileName
        || normalizedProfileNameDraft == NostrProfileMetadata.normalizedChosenName(previous)
      {
        syncProfileNameDraft()
      } else {
        profileFeedback.record(errorMessage: "your profile changed on another device. save to publish your edit.")
      }
    }
    .onChange(of: profileNameDraft) { _, _ in
      profileFeedback.clear()
    }
  }

  @ViewBuilder
  private var content: some View {
    if let npub = session.identityService.npub {
      ScrollView {
        VStack(alignment: .leading, spacing: LinkstrTheme.sectionStackSpacing) {
          profileHeader(npub: npub)
          identitySection(npub: npub)
        }
        .linkstrPageContentLayout(topPadding: LinkstrTheme.pinnedPageContentTopPadding)
      }
      .task(id: npub) {
        qrImage = QRCodeGenerator.image(for: npub)
      }
      .sheet(isPresented: $isEditingProfile, onDismiss: syncProfileNameDraft) {
        NavigationStack {
          ScrollView {
            VStack(alignment: .leading, spacing: LinkstrTheme.sectionStackSpacing) {
              profileNameSection
            }
            .linkstrPageContentLayout()
          }
          .background(LinkstrBackgroundView())
          .navigationBarTitleDisplayMode(.inline)
          .linkstrSheetHeader(title: "edit profile") {
            LinkstrHeaderButton(title: "cancel", icon: "xmark") { isEditingProfile = false }
              .disabled(isSavingProfileName)
          } actions: {
            LinkstrHeaderButton(
              title: profileNameButtonTitle,
              icon: isClearingProfileName ? "trash" : "checkmark",
              foreground: isClearingProfileName ? LinkstrTheme.destructive : LinkstrTheme.accent,
              action: submitProfileName
            )
            .disabled(!canSaveProfileName || isSavingProfileName)
          }
          .safeAreaInset(edge: .bottom, spacing: 0) {
            if let status = profileNameStatus {
              LinkstrSheetStatusFooter(message: status.message, messageColor: status.color)
            }
          }
          .interactiveDismissDisabled(isSavingProfileName)
          .linkstrKeyboardDismissal($isProfileNameFieldFocused)
          .linkstrBarChrome()
        }
      }
    }
  }

  private var profileNameSection: some View {
    LinkstrInsetSection(
      title: "profile name",
      footer: profileNameFooter
    ) {
      TextField("name others see", text: $profileNameDraft, prompt: LinkstrTheme.placeholder("name others see"))
        .font(LinkstrTheme.font(.subheadline))
        .textInputAutocapitalization(.words)
        .autocorrectionDisabled(true)
        .submitLabel(.done)
        .focused($isProfileNameFieldFocused)
        .onSubmit(submitProfileName)
        .linkstrInputField()
        .disabled(isSavingProfileName)

      if !profileNameDraft.isEmpty {
        Button {
          profileNameDraft = ""
        } label: {
          LinkstrActionButtonLabel(title: "clear text", systemImage: "xmark.circle")
        }
        .linkstrSecondaryButton()
        .disabled(isSavingProfileName)
      }
    }
  }

  private func profileHeader(npub: String) -> some View {
    Button {
      syncProfileNameDraft()
      isEditingProfile = true
    } label: {
      HStack(spacing: LinkstrTheme.rowSpacing) {
        LinkstrContactAvatar(name: session.currentProfileName, size: 68, seed: npub)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: LinkstrTheme.metaSpacing) {
          Text(session.currentProfileName ?? LinkstrResolvedIdentity.shortenedNPub(npub))
            .typesettingLanguage(.init(languageCode: .unavailable))
            .font(LinkstrTheme.font(.title2, weight: .semibold))
            .foregroundStyle(LinkstrTheme.textPrimary)
            .fixedSize(horizontal: false, vertical: true)

          Text("edit profile")
            .font(LinkstrTheme.font(.subheadline, weight: .semibold))
            .foregroundStyle(LinkstrTheme.accent)
        }
        .multilineTextAlignment(.leading)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .accessibilityElement(children: .combine)
    }
    .buttonStyle(.plain)
  }

  private func identitySection(npub: String) -> some View {
    VStack(spacing: LinkstrTheme.compactSpacing) {
      Text("your public key")
        .font(LinkstrTheme.font(.subheadline, weight: .semibold))
        .foregroundStyle(LinkstrTheme.textPrimary)
        .accessibilityAddTraits(.isHeader)
      if let qrImage {
        Image(uiImage: qrImage)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(maxWidth: 174)
          .padding(10)
          .background(LinkstrTheme.textPrimary, in: .rect(cornerRadius: 16))
          .accessibilityLabel("QR code for your public key")
      }

      Text(npub)
        .typesettingLanguage(.init(languageCode: .unavailable))
        .font(LinkstrTheme.font(.caption).monospaced())
        .foregroundStyle(LinkstrTheme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .accessibilityLabel("public key: \(npub)")

      LinkstrAdaptiveButtonRow {
        Button {
          UIPasteboard.general.string = npub
          LinkstrToast.showSuccess("public key copied")
        } label: {
          LinkstrActionButtonLabel(title: "copy", systemImage: "doc.on.doc")
        }
        .linkstrSecondaryButton()
        .accessibilityLabel("copy public key")

        ShareLink(item: npub) {
          LinkstrActionButtonLabel(title: "share", systemImage: "square.and.arrow.up")
        }
        .linkstrSecondaryButton()
        .accessibilityLabel("share public key")
      }
      .frame(maxWidth: 300)
    }
    .frame(maxWidth: .infinity)
  }
}

private extension YouView {
  var profileNameStatus: LinkstrSheetFooterStatus? {
    profileFeedback.footerStatus(isRunning: isSavingProfileName, progressMessage: "saving profile name…")
  }

  private var normalizedProfileNameDraft: String? {
    NostrProfileMetadata.normalizedChosenName(profileNameDraft)
  }

  private var canSaveProfileName: Bool {
    normalizedProfileNameDraft
      != NostrProfileMetadata.normalizedChosenName(session.currentProfileName)
  }

  private var isClearingProfileName: Bool {
    normalizedProfileNameDraft == nil && session.currentProfileName != nil
  }

  private var profileNameFooter: String {
    guard let current = session.currentProfileName, canSaveProfileName else {
      return "saving publishes this name on nostr."
    }
    return isClearingProfileName
      ? "saving removes “\(current)” from your nostr profile."
      : "saving replaces “\(current)” on your nostr profile."
  }

  private var profileNameButtonTitle: String {
    if isSavingProfileName {
      return "saving profile name…"
    }
    if isClearingProfileName {
      return "clear profile name"
    }
    return "save profile name"
  }

  private func saveProfileName() {
    guard canSaveProfileName, !isSavingProfileName else { return }
    isSavingProfileName = true
    profileFeedback.clear()

    Task { @MainActor in
      let result = await session.performFormMutation {
        await session.updateOwnProfileName(profileNameDraft)
      }
      isSavingProfileName = false
      if result.didSucceed {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        syncProfileNameDraft()
        isEditingProfile = false
      } else {
        profileFeedback.record(errorMessage: result.errorMessage)
      }
    }
  }

  private func submitProfileName() {
    isProfileNameFieldFocused = false
    saveProfileName()
  }

  private func syncProfileNameDraft() {
    profileFeedback.clear()
    profileNameDraft = session.currentProfileName ?? ""
  }
}
