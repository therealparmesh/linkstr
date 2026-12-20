import SwiftUI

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

  func linkstrEdgeBack(action: (() -> Void)? = nil) -> some View {
    modifier(LinkstrEdgeBackGesture(action: action))
  }

  func linkstrBarChrome() -> some View {
    linkstrNavigationBarChrome()
      .toolbarBackground(.visible, for: .tabBar)
      .toolbarBackground(LinkstrTheme.chrome, for: .tabBar)
      .toolbarColorScheme(.dark, for: .tabBar)
  }
}

private struct LinkstrEdgeBackGesture: ViewModifier {
  let action: (() -> Void)?
  @Environment(\.dismiss) private var dismiss
  @Environment(\.layoutDirection) private var layoutDirection
  func body(content: Content) -> some View {
    content.overlay(alignment: .leading) {
      // Own touches at the edge so a back swipe cannot also activate a row beneath it.
      Color.clear
        .frame(width: 16)
        .contentShape(Rectangle())
        .accessibilityHidden(true)
        .gesture(
          DragGesture(minimumDistance: 18).onEnded { value in
            let horizontal =
              (layoutDirection == .leftToRight ? 1.0 : -1.0) * value.translation.width
            if horizontal >= 55, horizontal > abs(value.translation.height) {
              if let action { action() } else { dismiss() }
            }
          }
        )
    }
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
