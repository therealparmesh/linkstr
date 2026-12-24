import SwiftUI
import UIKit

private struct LinkstrActionButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled
  let tint: Color
  var prominent = false

  func makeBody(configuration: Configuration) -> some View {
    let shape = RoundedRectangle(cornerRadius: LinkstrTheme.fieldCornerRadius)
    let foreground = prominent ? LinkstrTheme.background : tint
    let fill = prominent ? tint : tint.opacity(0.18)
    return configuration.label
      .font(LinkstrTheme.font(.subheadline, weight: .semibold))
      .foregroundStyle(isEnabled ? foreground : LinkstrTheme.textSecondary)
      .padding(.horizontal, LinkstrTheme.fieldHorizontalPadding)
      .padding(.vertical, LinkstrTheme.fieldVerticalPadding)
      .frame(minHeight: LinkstrTheme.actionButtonMinHeight)
      .background(isEnabled ? fill : LinkstrTheme.panelElevated, in: shape)
      .contentShape(shape)
      .opacity(configuration.isPressed ? 0.8 : 1)
  }
}

extension View {
  func linkstrFieldChrome(fill: Color = LinkstrTheme.panel) -> some View {
    let shape = RoundedRectangle(cornerRadius: LinkstrTheme.fieldCornerRadius, style: .continuous)
    return background(shape.fill(fill))
      .overlay { shape.stroke(LinkstrTheme.separator, lineWidth: 1) }
  }

  func linkstrInputField() -> some View {
    font(LinkstrTheme.font(.subheadline))
      .foregroundStyle(LinkstrTheme.textPrimary)
      .padding(.horizontal, LinkstrTheme.fieldHorizontalPadding)
      .padding(.vertical, LinkstrTheme.fieldVerticalPadding)
      .frame(maxWidth: .infinity, minHeight: LinkstrTheme.minimumInteractiveDimension, alignment: .leading)
      .linkstrFieldChrome()
  }

  func linkstrKeyboardDismissal(_ focus: FocusState<Bool>.Binding) -> some View {
    keyboardDismissal(isEditing: focus.wrappedValue) { focus.wrappedValue = false }
  }

  func linkstrKeyboardDismissal<Field>(_ focus: FocusState<Field?>.Binding) -> some View {
    keyboardDismissal(isEditing: focus.wrappedValue != nil) { focus.wrappedValue = nil }
  }

  private func keyboardDismissal(isEditing: Bool, dismiss: @escaping () -> Void) -> some View {
    scrollDismissesKeyboard(.immediately)
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if isEditing {
          Button(action: dismiss) {
            Text("done")
              .font(LinkstrTheme.font(.subheadline, weight: .semibold))
              .frame(
                minWidth: LinkstrTheme.minimumInteractiveDimension,
                minHeight: LinkstrTheme.minimumInteractiveDimension
              )
              .contentShape(Rectangle())
          }
          .tint(LinkstrTheme.accent)
          .padding(.horizontal, LinkstrTheme.screenHorizontalPadding)
          .frame(maxWidth: .infinity, alignment: .trailing)
          .background(.bar)
        }
      }
  }

  func linkstrPrimaryButton(prominent: Bool = true) -> some View {
    buttonStyle(
      LinkstrActionButtonStyle(
        tint: prominent ? LinkstrTheme.accent : LinkstrTheme.textSecondary, prominent: prominent))
  }

  func linkstrSecondaryButton() -> some View {
    buttonStyle(LinkstrActionButtonStyle(tint: LinkstrTheme.textSecondary))
  }

  func linkstrCautionButton(prominent: Bool = false) -> some View {
    buttonStyle(LinkstrActionButtonStyle(tint: LinkstrTheme.amber, prominent: prominent))
  }

  func linkstrDestructiveButton(prominent: Bool = false) -> some View {
    buttonStyle(LinkstrActionButtonStyle(tint: LinkstrTheme.destructive, prominent: prominent))
  }

  func linkstrNativeBackSwipe(enabled: Bool = true) -> some View {
    background {
      LinkstrNativeBackSwipeBridge(isEnabled: enabled)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }

  func linkstrBarChrome() -> some View {
    linkstrNavigationBarChrome()
      .toolbarBackground(.visible, for: .tabBar)
      .toolbarBackground(LinkstrTheme.chrome, for: .tabBar)
      .toolbarColorScheme(.dark, for: .tabBar)
  }
}

private struct LinkstrNativeBackSwipeBridge: UIViewControllerRepresentable {
  let isEnabled: Bool

  func makeUIViewController(context: Context) -> LinkstrNativeBackSwipeController {
    LinkstrNativeBackSwipeController(isEnabled: isEnabled)
  }

  func updateUIViewController(_ controller: LinkstrNativeBackSwipeController, context: Context) {
    controller.setEnabled(isEnabled)
  }

  static func dismantleUIViewController(_ controller: LinkstrNativeBackSwipeController, coordinator: ()) {
    controller.detach()
  }
}

private final class LinkstrNativeBackSwipeController: UIViewController {
  private let token = UUID()
  private var isEnabled: Bool
  private weak var attachedNavigationController: UINavigationController?

  init(isEnabled: Bool) {
    self.isEnabled = isEnabled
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
    syncWithNavigationController()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    syncWithNavigationController()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    syncWithNavigationController()
  }

  func setEnabled(_ enabled: Bool) {
    isEnabled = enabled
    syncWithNavigationController()
  }

  func detach() {
    if let nav = attachedNavigationController {
      LinkstrInteractivePopProxy.existing(for: nav)?.unregister(token: token)
    }
    attachedNavigationController = nil
  }

  private func syncWithNavigationController() {
    let currentNav = navigationController
    if let previousNav = attachedNavigationController, previousNav !== currentNav {
      LinkstrInteractivePopProxy.existing(for: previousNav)?.unregister(token: token)
    }
    attachedNavigationController = currentNav
    guard let currentNav else { return }
    LinkstrInteractivePopProxy.proxy(for: currentNav).register(
      token: token, owner: self, isEnabled: isEnabled
    )
  }
}

@MainActor
private final class LinkstrInteractivePopProxy: NSObject, UIGestureRecognizerDelegate {
  private struct Scope {
    weak var owner: AnyObject?
    var isEnabled: Bool
  }

  private static var associationKey: UInt8 = 0

  private weak var navigationController: UINavigationController?
  private weak var originalDelegate: (any UIGestureRecognizerDelegate)?
  private var scopes: [UUID: Scope] = [:]

  private init(navigationController: UINavigationController) {
    self.navigationController = navigationController
    super.init()
  }

  static func existing(for navigationController: UINavigationController) -> LinkstrInteractivePopProxy? {
    objc_getAssociatedObject(navigationController, &associationKey) as? LinkstrInteractivePopProxy
  }

  static func proxy(for navigationController: UINavigationController) -> LinkstrInteractivePopProxy {
    if let existing = existing(for: navigationController) {
      return existing
    }
    let proxy = LinkstrInteractivePopProxy(navigationController: navigationController)
    objc_setAssociatedObject(
      navigationController, &associationKey, proxy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
    )
    return proxy
  }

  func register(token: UUID, owner: AnyObject, isEnabled: Bool) {
    pruneDeadScopes()
    scopes[token] = Scope(owner: owner, isEnabled: isEnabled)
    installIfNeeded()
  }

  func unregister(token: UUID) {
    scopes.removeValue(forKey: token)
    pruneDeadScopes()
    if scopes.isEmpty {
      restoreOriginalDelegateIfNeeded()
    }
  }

  private func pruneDeadScopes() {
    scopes = scopes.filter { $0.value.owner != nil }
  }

  private func installIfNeeded() {
    guard let gesture = navigationController?.interactivePopGestureRecognizer else { return }
    if gesture.delegate !== self {
      originalDelegate = gesture.delegate
      gesture.delegate = self
    }
    if !gesture.isEnabled {
      gesture.isEnabled = true
    }
  }

  private func restoreOriginalDelegateIfNeeded() {
    guard let gesture = navigationController?.interactivePopGestureRecognizer else { return }
    if gesture.delegate === self {
      gesture.delegate = originalDelegate
    }
  }

  private func canBeginInteractivePop(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    pruneDeadScopes()
    guard let navigationController,
      gestureRecognizer === navigationController.interactivePopGestureRecognizer,
      navigationController.viewControllers.count > 1,
      navigationController.transitionCoordinator == nil,
      navigationController.presentedViewController == nil,
      navigationController.topViewController?.presentedViewController == nil,
      !scopes.isEmpty,
      !scopes.values.contains(where: { !$0.isEnabled })
    else { return false }
    return true
  }

  func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    canBeginInteractivePop(gestureRecognizer)
  }

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
  ) -> Bool {
    guard canBeginInteractivePop(gestureRecognizer),
      otherGestureRecognizer !== gestureRecognizer,
      !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer)
    else { return false }
    return otherGestureRecognizer is UIPanGestureRecognizer
  }
}

struct LinkstrActionButtonLabel: View {
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let title: String
  var systemImage: String?
  @ScaledMetric(relativeTo: .subheadline) private var iconHeight: CGFloat = 15

  var body: some View {
    Group {
      if let systemImage {
        HStack(spacing: LinkstrTheme.compactSpacing) {
          Image(systemName: systemImage)
            .resizable()
            .scaledToFit()
            .frame(height: iconHeight)
            .accessibilityHidden(true)
          Text(title)
        }
      } else {
        Text(title)
      }
    }
    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity)
  }
}

enum LinkstrBrowserAction {
  static let title = "open in browser"
  static let icon = "arrow.up.right.square"
}

struct LinkstrBrowserButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      LinkstrActionButtonLabel(
        title: LinkstrBrowserAction.title, systemImage: LinkstrBrowserAction.icon)
    }
    .linkstrSecondaryButton()
  }
}

struct LinkstrListRowDivider: View {
  var leadingInset: CGFloat = 0

  var body: some View {
    Rectangle()
      .fill(LinkstrTheme.separator)
      .frame(height: 1)
      .padding(.leading, leadingInset)
  }
}

struct LinkstrAppIconBadge: View {
  var size: CGFloat = 72

  private var imageSize: CGFloat {
    size - 10
  }

  var body: some View {
    Circle()
      .fill(LinkstrTheme.panelElevated)
      .frame(width: size, height: size)
      .overlay {
        Image("LinkstrSplashIcon")
          .resizable()
          .scaledToFill()
          .frame(width: imageSize, height: imageSize)
          .clipShape(Circle())
      }
      .overlay {
        Circle()
          .stroke(LinkstrTheme.separator, lineWidth: 1)
      }
  }
}

struct LinkstrLoadingStateView: View {
  let title: String

  var body: some View {
    ProgressView {
      Text(title)
        .font(LinkstrTheme.font(.subheadline))
        .foregroundStyle(LinkstrTheme.textSecondary)
    }
    .tint(LinkstrTheme.accent)
    .frame(maxWidth: .infinity, minHeight: 220)
  }
}

struct LinkstrDiagnosticDisclosure: View {
  let details: String

  var body: some View {
    DisclosureGroup("technical details") {
      Text(details)
        .font(LinkstrTheme.font(.footnote))
        .foregroundStyle(LinkstrTheme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, LinkstrTheme.compactSpacing)
    }
    .font(LinkstrTheme.font(.subheadline, weight: .medium))
    .foregroundStyle(LinkstrTheme.textPrimary)
    .tint(LinkstrTheme.accent)
  }
}
