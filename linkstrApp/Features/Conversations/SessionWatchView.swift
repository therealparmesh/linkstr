import SwiftUI
import UIKit

extension SessionPostsView {
  // Keep nested media reload IDs out of the pager's selected post.
  private struct WatchPageID: Hashable {
    let postID: String
  }

  private var watchPagePosition: Binding<WatchPageID?> {
    Binding(
      get: { watchPostID.map { WatchPageID(postID: $0) } },
      set: { watchPostID = $0?.postID }
    )
  }

  func watchView(isEdgeBackEnabled: Bool) -> some View {
    GeometryReader { proxy in
      watchPager(insets: proxy.safeAreaInsets)
        .ignoresSafeArea(.container, edges: [.top, .bottom])
    }
    .background {
      WatchEdgeBackRecognizerBridge(
        isEnabled: isEdgeBackEnabled,
        isRightToLeft: layoutDirection == .rightToLeft,
        onEvent: handleWatchEdgeBack
      )
      .frame(width: 0, height: 0)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
  }

  private func handleWatchEdgeBack(_ event: WatchEdgeBackEvent) {
    guard showsWatch, !isFinishingWatchDismiss else { return }
    switch event {
    case .changed(let translation, let width):
      watchDragWidth = max(1, width)
      guard !reduceMotion else { return }
      watchDismissToken = UUID()
      isRevealingWatchTimeline = true
      watchDragOffset = min(watchDragWidth, max(0, translation))
    case .ended(let translation, let velocity, let width):
      let containerWidth = max(1, width)
      watchDragWidth = containerWidth
      let projected = translation + velocity * 0.2
      let shouldDismiss = velocity >= -250 && (translation > containerWidth * 0.35 || projected > containerWidth * 0.5)
      if shouldDismiss {
        if reduceMotion {
          browsePosts()
        } else {
          let token = UUID()
          watchDismissToken = token
          isFinishingWatchDismiss = true
          isRevealingWatchTimeline = true
          withAnimation(.spring(duration: 0.25, bounce: 0)) {
            watchDragOffset = containerWidth
          } completion: {
            guard watchDismissToken == token else { return }
            browsePosts()
          }
        }
      } else {
        cancelWatchEdgeBack()
      }
    case .cancelled:
      cancelWatchEdgeBack()
    }
  }

  private func cancelWatchEdgeBack() {
    let token = UUID()
    watchDismissToken = token
    if reduceMotion {
      watchDragOffset = 0
      isRevealingWatchTimeline = false
      return
    }
    withAnimation(.spring(duration: 0.25, bounce: 0)) {
      watchDragOffset = 0
    } completion: {
      guard watchDismissToken == token else { return }
      isRevealingWatchTimeline = false
    }
  }

  private func watchPager(insets: EdgeInsets) -> some View {
    ScrollViewReader { proxy in
      watchPages(insets: insets)
        .onGeometryChange(for: CGSize.self) {
          $0.size
        } action: { previous, current in
          guard previous != .zero, previous != current, let watchPostID else { return }
          proxy.scrollTo(WatchPageID(postID: watchPostID), anchor: .top)
        }
        .onAppear {
          guard let watchPostID, rootPosts.contains(where: { $0.rootID == watchPostID }) else { return }
          proxy.scrollTo(WatchPageID(postID: watchPostID), anchor: .top)
        }
    }
  }

  private func watchPages(insets: EdgeInsets) -> some View {
    ScrollView(.vertical) {
      LazyVStack(spacing: 0) {
        ForEach(rootPosts, id: \.rootID) { post in
          watchPage(post, insets: insets)
            .id(WatchPageID(postID: post.rootID))
        }
      }
      .scrollTargetLayout()
    }
    .scrollIndicators(.hidden)
    .scrollTargetBehavior(.paging)
    .scrollPosition(id: watchPagePosition, anchor: .center)
    .defaultScrollAnchor(.top, for: .alignment)
    .background(LinkstrTheme.background)
    .onChange(of: rootPosts.map(\.rootID), initial: true) { previous, current in
      guard let first = current.first else { return }
      if let watchPostID, current.contains(watchPostID) { return }
      let index = watchPostID.flatMap { previous.firstIndex(of: $0) } ?? 0
      watchPostID = current.indices.contains(index) ? current[index] : current.last ?? first
    }
    .onChange(of: watchPostID, initial: true) { _, postID in
      if showsWatch, !isPaging, let postID { activateWatchPost(postID) }
    }
    .onScrollPhaseChange { _, phase in
      isPaging = phase != .idle
      if showsWatch, !isPaging, let watchPostID { activateWatchPost(watchPostID) }
    }
    .accessibilityScrollAction { edge in
      switch edge {
      case .top: advanceWatch(by: -1)
      case .bottom: advanceWatch(by: 1)
      default: break
      }
    }
  }

  private func watchPage(_ post: SessionMessageEntity, insets: EdgeInsets) -> some View {
    let selectedPostID = activeWatchPostID ?? watchPostID ?? rootPosts.first?.rootID
    return Group {
      if post.rootID == selectedPostID {
        let index = contacts.byPubkey
        PostDetailView(
          ownerPubkey: ownerPubkey,
          sessionID: sessionID,
          postID: post.rootID,
          sender: post.senderPubkey == ownerPubkey
            ? "you" : session.resolvedIdentity(for: post.senderPubkey, contacts: index).displayName,
          contacts: index,
          back: browsePosts,
          canDelete: post.senderPubkey == ownerPubkey,
          watchInsets: insets,
          isCovered: !showsWatch || isPaging || isPresentingMembers
            || isPresentingNewPost || postPendingDelete != nil,
          delete: {
            guard !isDeletingPost else { return }
            postPendingDelete = post
          }
        )
      } else {
        WatchPostBackdrop(post: post)
          .accessibilityHidden(true)
      }
    }
    .containerRelativeFrame([.horizontal, .vertical])
  }

  private func activateWatchPost(_ postID: String) {
    guard activeWatchPostID != postID else { return }
    activeWatchPostID = postID
  }

  private func advanceWatch(by delta: Int) {
    guard let index = rootPosts.firstIndex(where: { $0.rootID == watchPostID }),
      rootPosts.indices.contains(index + delta)
    else { return }
    watchPostID = rootPosts[index + delta].rootID
  }
}

private enum WatchEdgeBackEvent {
  case changed(translation: CGFloat, width: CGFloat)
  case ended(translation: CGFloat, velocity: CGFloat, width: CGFloat)
  case cancelled
}

private struct WatchEdgeBackRecognizerBridge: UIViewControllerRepresentable {
  let isEnabled: Bool
  let isRightToLeft: Bool
  let onEvent: (WatchEdgeBackEvent) -> Void

  func makeUIViewController(context: Context) -> WatchEdgeBackController {
    WatchEdgeBackController(isEnabled: isEnabled, isRightToLeft: isRightToLeft, onEvent: onEvent)
  }

  func updateUIViewController(_ controller: WatchEdgeBackController, context: Context) {
    controller.update(isEnabled: isEnabled, isRightToLeft: isRightToLeft, onEvent: onEvent)
  }

  static func dismantleUIViewController(_ controller: WatchEdgeBackController, coordinator: ()) {
    controller.detach()
  }
}

private final class WatchEdgeBackController: UIViewController, UIGestureRecognizerDelegate {
  private var isEnabled: Bool
  private var isRightToLeft: Bool
  private var onEvent: ((WatchEdgeBackEvent) -> Void)?
  private weak var attachedView: UIView?
  private lazy var recognizer: UIScreenEdgePanGestureRecognizer = {
    let gesture = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
    gesture.delegate = self
    gesture.cancelsTouchesInView = true
    gesture.edges = isRightToLeft ? .right : .left
    gesture.isEnabled = isEnabled
    return gesture
  }()

  init(isEnabled: Bool, isRightToLeft: Bool, onEvent: @escaping (WatchEdgeBackEvent) -> Void) {
    self.isEnabled = isEnabled
    self.isRightToLeft = isRightToLeft
    self.onEvent = onEvent
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func loadView() {
    let container = UIView()
    container.isHidden = true
    container.isUserInteractionEnabled = false
    view = container
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    syncWithHostView()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    syncWithHostView()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    syncWithHostView()
  }

  func update(isEnabled: Bool, isRightToLeft: Bool, onEvent: @escaping (WatchEdgeBackEvent) -> Void) {
    self.isEnabled = isEnabled
    self.isRightToLeft = isRightToLeft
    self.onEvent = onEvent
    syncWithHostView()
  }

  func detach() {
    recognizer.isEnabled = false
    attachedView?.removeGestureRecognizer(recognizer)
    attachedView = nil
    onEvent = nil
  }

  private var hostViewController: UIViewController? {
    var current = parent
    while let next = current?.parent, !(next is UINavigationController), !(next is UITabBarController) {
      current = next
    }
    return current
  }

  private var hasPresentedModal: Bool {
    hostViewController?.presentedViewController != nil
      || navigationController?.presentedViewController != nil
  }

  private func syncWithHostView() {
    let targetView = hostViewController?.view
    if let previousView = attachedView, previousView !== targetView {
      previousView.removeGestureRecognizer(recognizer)
    }
    attachedView = targetView
    guard let targetView else { return }
    let targetEdges: UIRectEdge = isRightToLeft ? .right : .left
    if recognizer.edges != targetEdges {
      recognizer.edges = targetEdges
    }
    if recognizer.isEnabled != isEnabled {
      recognizer.isEnabled = isEnabled
    }
    if recognizer.view !== targetView {
      targetView.addGestureRecognizer(recognizer)
    }
  }

  @objc private func handleEdgePan(_ sender: UIScreenEdgePanGestureRecognizer) {
    guard let hostView = attachedView else { return }
    let width = max(1, hostView.bounds.width)
    let sign: CGFloat = isRightToLeft ? -1 : 1
    let translation = max(0, sign * sender.translation(in: hostView).x)
    let velocity = sign * sender.velocity(in: hostView).x
    switch sender.state {
    case .began, .changed:
      onEvent?(.changed(translation: translation, width: width))
    case .ended:
      onEvent?(.ended(translation: translation, velocity: velocity, width: width))
    case .cancelled, .failed:
      onEvent?(.cancelled)
    default:
      break
    }
  }

  func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    guard isEnabled,
      gestureRecognizer === recognizer,
      let hostView = attachedView,
      !hasPresentedModal
    else { return false }
    let velocity = recognizer.velocity(in: hostView)
    let translation = recognizer.translation(in: hostView)
    let sign: CGFloat = isRightToLeft ? -1 : 1
    let horizontalVelocity = sign * velocity.x
    if horizontalVelocity != 0 || velocity.y != 0 {
      return horizontalVelocity > 0 && horizontalVelocity > abs(velocity.y)
    }
    let horizontalTranslation = sign * translation.x
    return horizontalTranslation > 0 && horizontalTranslation > abs(translation.y)
  }

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
  ) -> Bool {
    guard isEnabled,
      gestureRecognizer === recognizer,
      otherGestureRecognizer !== gestureRecognizer,
      !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer)
    else { return false }
    return otherGestureRecognizer is UIPanGestureRecognizer
  }
}
