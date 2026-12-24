import SwiftUI
import UIKit

struct LinkstrAdaptiveButtonRow<Content: View>: View {
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @ViewBuilder let content: Content

  var body: some View {
    let layout =
      dynamicTypeSize >= .xLarge
      ? AnyLayout(VStackLayout(spacing: LinkstrTheme.buttonRowSpacing))
      : AnyLayout(HStackLayout(spacing: LinkstrTheme.buttonRowSpacing))

    layout { content }
  }
}

struct SettingsView: View {
  @State private var relaysExpanded: Bool
  @State private var confirmingRelayReset = false

  init(showRelays: Bool) {
    _relaysExpanded = State(initialValue: showRelays)
  }

  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @EnvironmentObject var session: AppSession

  @AppStorage("loopLocalVideos") private var loopLocalVideos = true

  @FocusState private var isEditingField: Bool
  @State private var relayURL = ""
  @State private var showsRelayAddressError = false
  @State var revealedNsec = ""
  @State var isNsecVisible = false
  @State var isPresentingLogoutOptions = false
  @State var isPresentingDeleteAccountConfirm = false
  @State private var isConfirmingAccountDeletion = false
  @State var isDeletingAccount = false
  @State var storageUsage: ManagedStorageUsage?
  @State var isRefreshingStorageUsage = false
  @State var storageUsageRefreshID = 0

  var body: some View {
    ZStack {
      LinkstrBackgroundView()
      content
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .task(id: storageUsageRefreshID) {
      await loadStorageUsage()
    }
    .onChange(of: scenePhase) { _, newValue in
      switch newValue {
      case .active:
        refreshStorageUsage()
      case .inactive, .background:
        hideSensitiveIdentityContent()
      @unknown default:
        hideSensitiveIdentityContent()
      }
    }
    .onDisappear(perform: hideSensitiveIdentityContent)
  }

  private var content: some View {
    let relaysAnchor = "relays"
    return ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: LinkstrTheme.sectionStackSpacing) {
          playbackSection
          relaysSection.id(relaysAnchor)
          storageSection
          BackupSection()
          identitySection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .linkstrPageContentLayout(topPadding: LinkstrTheme.pinnedPageContentTopPadding)
      }
      .onAppear {
        guard relaysExpanded else { return }
        // Resolve section frames after the first layout pass.
        DispatchQueue.main.async { proxy.scrollTo(relaysAnchor, anchor: .top) }
      }
    }
    .linkstrPinnedPageHeader {
      LinkstrPageHeader(title: "settings", backLabel: "back to you") { EmptyView() }
    }
    .linkstrNativeBackSwipe()
    .linkstrKeyboardDismissal($isEditingField)
    .alert("log out", isPresented: $isPresentingLogoutOptions) {
      Button("log out and keep local data") {
        session.logOut(clearLocalData: false)
      }
      if !session.isUsingRecoveryStore {
        Button("log out and clear local data", role: .destructive) {
          session.logOut(clearLocalData: true)
        }
      }
      Button("cancel", role: .cancel) {}
    } message: {
      Text(
        session.isUsingRecoveryStore
          ? "restart with local storage available to clear account data."
          : "choose whether to keep this account’s sessions, posts, and contacts on this device."
      )
    }
    .sheet(
      isPresented: $isPresentingDeleteAccountConfirm,
      onDismiss: { isConfirmingAccountDeletion = false },
      content: {
        LinkstrConfirmationSheet(
          title: isConfirmingAccountDeletion ? "confirm account deletion" : "delete account",
          message: accountDeletionMessage,
          actionTitle: isConfirmingAccountDeletion ? "delete account" : "continue",
          isDestructive: isConfirmingAccountDeletion,
          dismissOnConfirm: isConfirmingAccountDeletion,
          onConfirm: confirmAccountDeletion
        )
        .id(isConfirmingAccountDeletion)
      }
    )
  }

  private var playbackSection: some View {
    LinkstrInsetSection(title: "playback") {
      Toggle("loop local videos", isOn: $loopLocalVideos)
        .font(LinkstrTheme.font(.subheadline))
        .foregroundStyle(LinkstrTheme.textPrimary)
        .toggleStyle(.switch)
        .tint(LinkstrTheme.accent)
    }
  }

  private var relaysSection: some View {
    DisclosureGroup(isExpanded: $relaysExpanded) {
      relayControls
    } label: {
      LinkstrSectionHeading(title: "relays", accessory: relaySummary)
        .frame(minHeight: LinkstrTheme.minimumInteractiveDimension)
    }
    .tint(LinkstrTheme.accent)
    .onChange(of: relaysExpanded) { _, expanded in
      if !expanded { isEditingField = false }
    }
    .alert("restore default relays?", isPresented: $confirmingRelayReset) {
      Button("restore defaults", role: .destructive) { session.restoreDefaultRelays() }
      Button("cancel", role: .cancel) {}
    } message: {
      Text("this replaces your relay list and enables all default relays.")
    }
  }

  private var relayControls: some View {
    let relays = sortedRelays
    return LinkstrInsetSection(
      footer: "enable a writable relay to share links and publish changes."
    ) {
      if relays.isEmpty {
        Text("no relays configured yet.")
          .font(LinkstrTheme.font(.footnote))
          .foregroundStyle(LinkstrTheme.textSecondary)
      } else {
        VStack(spacing: 0) {
          ForEach(Array(relays.enumerated()), id: \.element.url) { index, relay in
            relayRow(relay)

            if index < relays.count - 1 {
              LinkstrListRowDivider()
            }
          }
        }
      }

      TextField("relay address", text: $relayURL, prompt: LinkstrTheme.placeholder("wss://relay.example.com"))
        .focused($isEditingField)
        .font(LinkstrTheme.font(.subheadline))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled(true)
        .keyboardType(.URL)
        .lineLimit(1)
        .submitLabel(.done)
        .onSubmit(addRelayFromDraft)
        .onChange(of: relayURL) { _, _ in showsRelayAddressError = false }
        .accessibilityLabel("relay address")
        .linkstrInputField()

      if showsRelayAddressError {
        Text(AppSession.invalidRelayAddressMessage)
          .font(LinkstrTheme.font(.footnote))
          .foregroundStyle(LinkstrTheme.destructive)
      }

      LinkstrAdaptiveButtonRow {
        Button {
          addRelayFromDraft()
        } label: {
          LinkstrActionButtonLabel(title: "add relay", systemImage: "plus")
        }
        .linkstrPrimaryButton()
        .disabled(relayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        Button {
          confirmingRelayReset = true
        } label: {
          LinkstrActionButtonLabel(title: "restore defaults", systemImage: "arrow.counterclockwise")
        }
        .linkstrSecondaryButton()
      }
    }
  }

  private func relayRow(_ relay: RelayEntity) -> some View {
    let layout =
      dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: LinkstrTheme.compactSpacing))
      : AnyLayout(HStackLayout(alignment: .top, spacing: LinkstrTheme.buttonRowSpacing))

    return VStack(alignment: .leading, spacing: LinkstrTheme.buttonRowSpacing) {
      layout {
        relayDetails(relay)
          .frame(maxWidth: .infinity, alignment: .leading)

        HStack(spacing: LinkstrTheme.compactSpacing) {
          Toggle(
            "enable relay",
            isOn: Binding(
              get: { relay.isEnabled }, set: { _ in session.toggleRelay(relay) }
            )
          )
          .labelsVisibility(dynamicTypeSize.isAccessibilitySize ? .visible : .hidden)
          .font(LinkstrTheme.font(.footnote))
          .tint(LinkstrTheme.accent)
          .accessibilityLabel("relay \(relay.url)")

          Menu {
            Button("remove relay", systemImage: "minus.circle", role: .destructive) {
              session.removeRelay(relay)
            }
          } label: {
            LinkstrToolbarIcon(symbol: "ellipsis")
          }
          .accessibilityLabel("actions for \(relay.url)")
        }
      }
    }
    .padding(.vertical, LinkstrTheme.listRowVerticalPadding)
  }

  private func relayDetails(_ relay: RelayEntity) -> some View {
    VStack(alignment: .leading, spacing: LinkstrTheme.metaSpacing) {
      Text(relay.url)
        .font(LinkstrTheme.font(.footnote, weight: .medium))
        .foregroundStyle(LinkstrTheme.textPrimary)
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
        .textSelection(.enabled)

      HStack(spacing: LinkstrTheme.tightSpacing) {
        Circle()
          .fill(statusDotColor(for: relay))
          .frame(width: 8, height: 8)
          .accessibilityHidden(true)

        Text(relayStatusLabel(for: relay))
          .font(LinkstrTheme.font(.caption, weight: .medium))
          .foregroundStyle(LinkstrTheme.textSecondary)
      }

      if let diagnostics = session.relayErrorMessage(for: relay) {
        LinkstrDiagnosticDisclosure(details: diagnostics)
      }
    }
  }

  private func addRelayFromDraft() {
    guard !relayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    guard RelayStore.validatedURL(from: relayURL) != nil else {
      showsRelayAddressError = true
      return
    }
    if session.addRelay(url: relayURL) {
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      relayURL = ""
    }
  }
}

private extension SettingsView {
  var accountDeletionMessage: String {
    if isConfirmingAccountDeletion {
      return "once a relay accepts the deletion request, linkstr logs you out and removes this account’s "
        + "contacts, sessions, posts, reactions, cached media and encryption keys from this device. "
        + "you can still sign in with your secret key."
    }
    return "linkstr clears your public follow list before asking relays to delete your data. "
      + "your follow list may stay empty even if deletion fails."
  }

  func confirmAccountDeletion() {
    guard isConfirmingAccountDeletion else {
      isConfirmingAccountDeletion = true
      return
    }
    guard !isDeletingAccount else { return }
    UINotificationFeedbackGenerator().notificationOccurred(.warning)
    isDeletingAccount = true
    Task { @MainActor in
      await session.deleteAccountAwaitingRelay()
      isDeletingAccount = false
    }
  }
}
