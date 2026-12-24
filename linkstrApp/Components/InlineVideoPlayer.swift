import AVFoundation
import AVKit
import SwiftUI
import UIKit

struct InlineVideoPlayer: View {
  @AppStorage("loopLocalVideos") private var loopLocalVideos = true
  @Environment(\.scenePhase) private var scenePhase

  let media: PlayableMedia
  @Binding var isShowingFullscreenPlayer: Bool
  let toggleVideoFit: () -> Void
  var onPlaybackReady: (() -> Void)?
  var onPlaybackFailed: (() -> Void)?
  var onAspectRatioChange: ((CGFloat) -> Void)?
  var immersive = false
  var isCovered = false
  var watchBottomInset: CGFloat = 0
  var watchVideoInsets: EdgeInsets?
  var watchLoadingInsets = EdgeInsets()
  var onWatchControlsHeightChange: (CGFloat) -> Void = { _ in }
  @State private var player: AVPlayer?
  @State private var statusObservation: NSKeyValueObservation?
  @State private var presentationSizeObservation: NSKeyValueObservation?
  @State private var resumeAfterCover = false
  @State private var isVisible = false

  private var shouldSuspend: Bool { isCovered || (immersive && scenePhase != .active) }

  var body: some View {
    ZStack(alignment: .topTrailing) {
      Group {
        if let player {
          Group {
            if immersive {
              WatchVideoSurface(
                player: player, bottomInset: watchBottomInset,
                videoInsets: watchVideoInsets, onControlsHeightChange: onWatchControlsHeightChange,
                toggleVideoFit: toggleVideoFit
              )
            } else {
              VideoPlayer(player: player)
            }
          }
          .scopedPlaybackAudioSession()
        } else if immersive {
          WatchContentArea(topInset: watchLoadingInsets.top, bottomInset: watchLoadingInsets.bottom) { _ in
            LinkstrMediaLoadingView()
          }
        } else {
          LinkstrMediaLoadingView()
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

      if player != nil, !immersive {
        Button {
          isShowingFullscreenPlayer = true
        } label: {
          LinkstrToolbarIcon(symbol: "arrow.up.left.and.arrow.down.right")
            .foregroundStyle(LinkstrTheme.textPrimary)
            .background(.regularMaterial, in: Circle())
        }
        .accessibilityLabel("full screen")
        .padding(8)
      }
    }
    .background {
      if let player {
        SystemPlayerPresentation(player: player, isPresented: $isShowingFullscreenPlayer)
          .frame(width: 0, height: 0)
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)
    ) { notification in
      guard isVisible, loopLocalVideos, !shouldSuspend,
        let endedItem = notification.object as? AVPlayerItem,
        let player,
        player.currentItem === endedItem
      else { return }

      player.seek(to: .zero)
      player.play()
    }
    .onAppear { isVisible = true }
    .task(id: media.playbackURL) {
      statusObservation?.invalidate()
      statusObservation = nil
      presentationSizeObservation?.invalidate()
      presentationSizeObservation = nil
      player?.pause()
      player = nil

      guard let asset = await media.loadVideoAsset() else {
        guard !Task.isCancelled, isVisible else { return }
        onPlaybackFailed?()
        return
      }
      guard !Task.isCancelled, isVisible else { return }
      onPlaybackReady?()

      let item = AVPlayerItem(asset: asset)
      statusObservation = item.observe(\.status, options: [.initial, .new]) { observed, _ in
        if observed.status == .failed {
          Task { @MainActor in
            guard player?.currentItem === observed else { return }
            onPlaybackFailed?()
          }
        }
      }
      presentationSizeObservation = item.observe(
        \.presentationSize,
        options: [.initial, .new]
      ) { observed, _ in
        guard
          let aspectRatio = MediaPresentationGeometry.aspectRatio(
            for: observed.presentationSize
          )
        else { return }
        Task { @MainActor in
          guard player?.currentItem === observed else { return }
          onAspectRatioChange?(aspectRatio)
        }
      }
      let newPlayer = AVPlayer(playerItem: item)
      player = newPlayer
      resumeAfterCover = shouldSuspend
      if !shouldSuspend { newPlayer.play() }
    }
    .onChange(of: shouldSuspend) { _, shouldSuspend in
      guard isVisible, let player else { return }
      if shouldSuspend {
        resumeAfterCover = player.timeControlStatus != .paused
        player.pause()
      } else if resumeAfterCover {
        resumeAfterCover = false
        player.play()
      }
    }
    .onDisappear {
      isVisible = false
      resumeAfterCover = false
      guard !isShowingFullscreenPlayer else { return }
      player?.pause()
      player = nil
      statusObservation?.invalidate()
      statusObservation = nil
      presentationSizeObservation?.invalidate()
      presentationSizeObservation = nil
    }
  }
}

private struct SystemPlayerPresentation: UIViewControllerRepresentable {
  let player: AVPlayer
  @Binding var isPresented: Bool

  func makeUIViewController(context: Context) -> SystemPlayerPresenter {
    SystemPlayerPresenter()
  }

  func updateUIViewController(_ controller: SystemPlayerPresenter, context: Context) {
    controller.update(player: player, isPresented: isPresented) { isPresented = false }
  }

  static func dismantleUIViewController(_ controller: SystemPlayerPresenter, coordinator: ()) {
    controller.teardown()
  }
}

private final class SystemPlayerPresenter: UIViewController, AVPlayerViewControllerDelegate {
  private var player: AVPlayer?
  private var playerController: AVPlayerViewController?
  private var wantsPresentation = false
  private var onDismiss: (() -> Void)?

  func update(player: AVPlayer, isPresented: Bool, onDismiss: @escaping () -> Void) {
    self.player = player
    self.onDismiss = onDismiss
    wantsPresentation = isPresented
    if isPresented {
      presentPlayerIfNeeded()
    } else if playerController != nil {
      dismissPlayer(animated: true)
    }
  }

  func teardown() {
    let wasPresenting = playerController != nil || wantsPresentation
    let notifyDismiss = wasPresenting ? onDismiss : nil
    if wasPresenting {
      player?.pause()
    }
    dismissPlayer(animated: false)
    wantsPresentation = false
    player = nil
    onDismiss = nil
    if let notifyDismiss {
      DispatchQueue.main.async(execute: notifyDismiss)
    }
  }

  func dismissPlayer(animated: Bool) {
    guard let playerController else { return }
    wantsPresentation = false
    self.playerController = nil
    playerController.player = nil
    // Dismantling an idle child must not dismiss the containing SwiftUI presentation.
    playerController.dismiss(animated: animated)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    presentPlayerIfNeeded()
  }

  private func presentPlayerIfNeeded() {
    guard wantsPresentation, playerController == nil, viewIfLoaded?.window != nil, let player else { return }
    let pausedPosition = player.timeControlStatus == .paused ? player.currentTime() : nil
    let controller = AVPlayerViewController()
    controller.player = player
    controller.delegate = self
    // Keep the inline player and its pause/seek state alive underneath the native player.
    controller.modalPresentationStyle = .overFullScreen
    controller.exitsFullScreenWhenPlaybackEnds = false
    playerController = controller
    present(controller, animated: true) {
      guard let pausedPosition, pausedPosition.isNumeric,
        player.timeControlStatus == .paused, player.currentTime() != pausedPosition
      else { return }
      player.seek(to: pausedPosition, toleranceBefore: .zero, toleranceAfter: .zero)
    }
  }

  func playerViewController(
    _ playerViewController: AVPlayerViewController,
    willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
  ) {
    coordinator.animate(alongsideTransition: nil) { [weak self] context in
      guard !context.isCancelled else { return }
      self?.wantsPresentation = false
      self?.playerController = nil
      self?.onDismiss?()
    }
  }
}

private struct ScopedPlaybackAudioSessionModifier: ViewModifier {
  @State private var hasAcquiredPlaybackAudioSession = false

  func body(content: Content) -> some View {
    content
      .onAppear {
        guard !hasAcquiredPlaybackAudioSession else { return }
        MediaAudioSessionController.shared.acquirePlayback()
        hasAcquiredPlaybackAudioSession = true
      }
      .onDisappear {
        guard hasAcquiredPlaybackAudioSession else { return }
        MediaAudioSessionController.shared.releasePlayback()
        hasAcquiredPlaybackAudioSession = false
      }
  }
}

extension View {
  func scopedPlaybackAudioSession() -> some View {
    modifier(ScopedPlaybackAudioSessionModifier())
  }
}
