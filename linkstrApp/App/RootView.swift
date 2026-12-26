import SwiftUI

private enum PresentedDeepLink: Identifiable {
  case sharedLink(URL)
  case share(LinkstrDeepLinkCodec.ShareDraft, ownerPubkey: String)
  case mediaSave(LinkstrDeepLinkCodec.MediaSaveDraft)

  var id: String {
    switch self {
    case .sharedLink(let url):
      return "sharedLink:\(url.absoluteString)"
    case .share(let draft, _):
      return "share:\(draft.id.uuidString)"
    case .mediaSave(let draft):
      return "mediaSave:\(draft.id.uuidString)"
    }
  }
}

@MainActor
struct RootView: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @EnvironmentObject private var session: AppSession
  @EnvironmentObject private var deepLinkHandler: DeepLinkHandler
  @ObservedObject private var pushNotifications: PushNotificationService
  @State private var sharedPlaybackReloadID = 0
  @State private var toasts: LinkstrToastPresenter

  init(
    pushNotifications: PushNotificationService? = nil,
    toasts: LinkstrToastPresenter? = nil
  ) {
    self.pushNotifications = pushNotifications ?? .shared
    _toasts = State(initialValue: toasts ?? LinkstrToastPresenter())
  }

  private var presentedDeepLink: PresentedDeepLink? {
    if canPresentShareComposer, let draft = deepLinkHandler.pendingShareDraft,
      let ownerPubkey = session.identityService.pubkeyHex
    {
      return .share(draft, ownerPubkey: ownerPubkey)
    }
    if canPresentMediaSave, let draft = deepLinkHandler.pendingMediaSaveDraft {
      return .mediaSave(draft)
    }
    if canPresentMediaSave, let url = deepLinkHandler.pendingSharedURL {
      return .sharedLink(url)
    }
    return nil
  }

  private var presentedDeepLinkBinding: Binding<PresentedDeepLink?> {
    Binding(
      get: { presentedDeepLink },
      set: { route in
        guard route == nil else { return }
        switch presentedDeepLink {
        case .sharedLink:
          deepLinkHandler.clearSharedLinkDetail()
        case .share(let draft, _):
          deepLinkHandler.clearShareDraft(matching: draft)
        case .mediaSave(let draft):
          deepLinkHandler.clearMediaSaveDraft(matching: draft)
        case nil:
          break
        }
      }
    )
  }

  private var canPresentShareComposer: Bool {
    session.didFinishBoot
      && !session.shouldShowOnboarding
      && session.identityLoadError == nil
      && session.identityService.pubkeyHex != nil
  }

  private var canOpenRelaySettings: Bool {
    session.didFinishBoot
      && !session.shouldShowOnboarding
      && !session.didRestoreBackup
      && session.restoreRecoveryError == nil
      && session.identityLoadError == nil
  }

  private var errorToastScope: String? {
    if session.restoreRecoveryError != nil { return "restore-recovery" }
    if session.didRestoreBackup { return "restoring-backup" }
    if session.didFinishBoot, session.identityLoadError != nil { return "identity-recovery" }
    guard session.hasIdentity, let ownerPubkey = session.identityService.pubkeyHex else { return nil }
    return "account:\(ownerPubkey)"
  }

  private var relayConnectivityState: AppSession.RelayConnectivityState {
    session.relayConnectivityState(for: session.configuredRelays.filter(\.isEnabled))
  }

  private var canPresentMediaSave: Bool {
    session.didFinishBoot
      && !session.isRestoringBackup
      && session.restoreRecoveryError == nil
      && session.identityLoadError == nil
  }

  var body: some View {
    ZStack {
      LinkstrBackgroundView()
      Group {
        if let error = session.restoreRecoveryError {
          LinkstrStorageRecoveryView(
            title: "restore paused",
            message: "linkstr couldn’t finish restoring your account. retry to continue.",
            diagnostics: error, primaryActionTitle: "retry restore",
            onPrimaryAction: { Task { await session.boot() } },
            secondaryActionTitle: nil, onSecondaryAction: nil)
        } else if session.didRestoreBackup {
          LinkstrBootLoadingView(statusMessage: "restoring backup…")
        } else if !session.didFinishBoot {
          LinkstrBootLoadingView(statusMessage: session.bootStatusMessage)
            .transition(.opacity)
        } else if let error = session.identityLoadError {
          LinkstrStorageRecoveryView(
            title: "account unavailable",
            message: "linkstr couldn’t read your saved account from keychain. unlock your device and retry.",
            diagnostics: error,
            primaryActionTitle: "retry",
            onPrimaryAction: { session.retryIdentityRecovery() },
            secondaryActionTitle: nil,
            onSecondaryAction: nil
          )
        } else if session.shouldShowOnboarding {
          OnboardingView()
            .transition(.opacity)
        } else {
          MainTabView(
            ownerPubkey: session.identityService.pubkeyHex ?? "",
            relaySettingsRequest: toasts.relaySettingsRequest
          )
          .environment(\.isUnderlyingMediaCovered, presentedDeepLink != nil)
          .transition(.opacity)
        }
      }
      .animation(reduceMotion ? nil : .default, value: session.didFinishBoot)
      .animation(reduceMotion ? nil : .default, value: session.shouldShowOnboarding)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .tint(LinkstrTheme.accent)
    .safeAreaInset(edge: .top, spacing: 0) {
      if session.isUsingRecoveryStore {
        Text("temporary mode · local changes won’t be saved")
          .font(LinkstrTheme.font(.footnote, weight: .medium))
          .foregroundStyle(LinkstrTheme.amber)
          .padding(LinkstrTheme.compactSpacing)
          .frame(maxWidth: .infinity)
          .background(LinkstrTheme.panel)
      }
    }
    .onReceive(pushNotifications.$pendingNavigation.receive(on: RunLoop.main)) { _ in
      guard let request = pushNotifications.pendingNavigation else { return }
      deepLinkHandler.clearPendingRoutes()
      session.pendingSessionNavigationRequest = request
      pushNotifications.clearPendingNavigation(id: request.id)
    }
    .onAppear {
      presentPendingComposeError()
    }
    .onReceive(session.composeErrorDidChange.receive(on: RunLoop.main)) {
      presentPendingComposeError()
    }
    .onChange(of: errorToastScope) { _, scope in
      toasts.dismissErrors(outside: scope)
    }
    .onChange(of: relayConnectivityState) { _, state in
      toasts.dismissError(matching: session.staleRelayAlertMessages(for: state))
    }
    .onChange(of: session.foregroundCycleID) { _, _ in
      toasts.dismissError(matching: [session.relayOfflineMessage])
    }
    .onReceive(NotificationCenter.default.publisher(for: .linkstrSuccessToast)) { notification in
      guard let message = notification.object as? String else { return }
      toasts.show(message, isSuccess: true)
    }
    .onChange(of: toasts.relaySettingsRequest) { _, _ in
      deepLinkHandler.clearPendingRoutes()
    }
    .fullScreenCover(item: presentedDeepLinkBinding) { route in
      switch route {
      case .sharedLink(let sourceURL):
        NavigationStack {
          DeepLinkDetailView(sourceURL: sourceURL, reloadID: sharedPlaybackReloadID)
            .linkstrBarChrome()
            .linkstrSheetHeader(title: "shared link") {
              LinkstrHeaderButton(title: "close shared link", icon: "xmark") {
                deepLinkHandler.clearSharedLinkDetail()
              }
            } actions: {
              if URLClassifier.mediaStrategy(for: sourceURL) != .link {
                LinkstrHeaderButton(title: "refresh playback", icon: "arrow.clockwise") { sharedPlaybackReloadID += 1 }
              }
            }
        }
      case .share(let draft, let ownerPubkey):
        ShareComposerView(draft: draft, ownerPubkey: ownerPubkey)
          .id(draft.id)
      case .mediaSave(let draft):
        ShareMediaSaveView(draft: draft)
          .id(draft.id)
      }
    }
    .environment(toasts)
  }

  private func presentPendingComposeError() {
    guard session.shouldPresentComposeErrorToast, let newValue = session.takeComposeError() else { return }
    toasts.show(
      newValue,
      isSuccess: false,
      opensRelaySettings: canOpenRelaySettings && session.isRelayConnectionAlertMessage(newValue),
      scope: errorToastScope
    )
  }
}

private struct LinkstrBootLoadingView: View {
  let statusMessage: String

  var body: some View {
    VStack(spacing: 18) {
      LinkstrAppIconBadge(size: 72)

      VStack(spacing: LinkstrTheme.compactSpacing) {
        Text("loading linkstr")
          .font(LinkstrTheme.font(.title3, weight: .semibold))
          .foregroundStyle(LinkstrTheme.textPrimary)

        Text(statusMessage)
          .font(LinkstrTheme.font(.footnote))
          .foregroundStyle(LinkstrTheme.textSecondary)
          .multilineTextAlignment(.center)
          .padding(.horizontal, 24)
      }

      ProgressView()
        .tint(LinkstrTheme.accent)
    }
    .padding(.horizontal, 24)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    .safeAreaInset(edge: .top, spacing: 0) { LinkstrToastOutlet() }
  }
}
