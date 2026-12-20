import SwiftUI

struct LinkstrCenteredEmptyStateView: View {
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let title: String
  let systemImage: String?
  let description: String
  var actionTitle: String?
  var actionSystemImage: String?
  var action: (() -> Void)?

  var body: some View {
    VStack(spacing: LinkstrTheme.rowSpacing) {
      if let systemImage, !dynamicTypeSize.isAccessibilitySize {
        Circle()
          .fill(LinkstrTheme.panelElevated)
          .frame(width: 60, height: 60)
          .overlay {
            Image(systemName: systemImage)
              .font(LinkstrTheme.font(.title2, weight: .semibold))
              .foregroundStyle(LinkstrTheme.accent)
          }
          .accessibilityHidden(true)
      }
      Text(title)
        .font(LinkstrTheme.font(.headline, weight: .semibold))
        .foregroundStyle(LinkstrTheme.textPrimary)
        .multilineTextAlignment(.center)

      Text(description)
        .font(LinkstrTheme.font(.footnote))
        .foregroundStyle(LinkstrTheme.textSecondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 0 : 28)

      if let actionTitle, let action {
        Button(action: action) {
          LinkstrActionButtonLabel(title: actionTitle, systemImage: actionSystemImage)
        }
        .linkstrPrimaryButton()
        .frame(maxWidth: 280)
        .padding(.top, LinkstrTheme.metaSpacing)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? LinkstrTheme.screenHorizontalPadding : 24)
  }
}

struct LinkstrEmptyPage<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    GeometryReader { bounds in
      ScrollView {
        content.frame(maxWidth: .infinity, minHeight: bounds.size.height)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
  }
}
