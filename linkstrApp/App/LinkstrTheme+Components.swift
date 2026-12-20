import SwiftUI

struct LinkstrSectionHeading: View {
  let title: String
  let accessory: String?

  var body: some View {
    let heading = Text(title)
      .font(LinkstrTheme.font(.subheadline, weight: .semibold))
      .foregroundStyle(LinkstrTheme.textPrimary)
      .accessibilityAddTraits(.isHeader)
    Group {
      if let accessory, !accessory.isEmpty {
        let detail = Text(accessory)
          .font(LinkstrTheme.font(.caption, weight: .medium))
          .foregroundStyle(LinkstrTheme.textSecondary)
        ViewThatFits(in: .horizontal) {
          HStack(spacing: LinkstrTheme.compactSpacing) {
            heading.fixedSize()
            Spacer(minLength: 0)
            detail.fixedSize()
          }
          VStack(alignment: .leading, spacing: LinkstrTheme.metaSpacing) {
            heading
            detail
          }
        }
      } else {
        heading
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct LinkstrInsetSection<Content: View>: View {
  var title: String?
  var accessory: String?
  var footer: String?
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: LinkstrTheme.compactSpacing) {
      if let title {
        LinkstrSectionHeading(title: title, accessory: accessory)
      }

      VStack(alignment: .leading, spacing: LinkstrTheme.buttonRowSpacing) {
        content
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if let footer, !footer.isEmpty {
        Text(footer)
          .font(LinkstrTheme.font(.caption))
          .foregroundStyle(LinkstrTheme.textSecondary)
      }
    }
  }
}

struct LinkstrSearchField: View {
  let prompt: String
  @Binding var text: String
  var submitLabel: SubmitLabel = .search
  var onSubmit: (() -> Void)?

  var body: some View {
    HStack(spacing: LinkstrTheme.compactSpacing) {
      Image(systemName: "magnifyingglass")
        .font(LinkstrTheme.font(.footnote, weight: .semibold))
        .foregroundStyle(LinkstrTheme.textTertiary)
        .accessibilityHidden(true)

      TextField(prompt, text: $text, prompt: LinkstrTheme.placeholder(prompt))
        .accessibilityLabel(prompt)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled(true)
        .submitLabel(submitLabel)
        .padding(.trailing, text.isEmpty ? 0 : LinkstrTheme.searchClearButtonTextInset)
        .onSubmit {
          onSubmit?()
        }
    }
    .linkstrInputField()
    .overlay(alignment: .trailing) {
      if !text.isEmpty {
        Button {
          text = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(LinkstrTheme.font(.footnote))
            .foregroundStyle(LinkstrTheme.textTertiary)
            .frame(
              width: LinkstrTheme.minimumInteractiveDimension,
              height: LinkstrTheme.minimumInteractiveDimension
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("clear search")
      }
    }
  }
}

struct LinkstrInputAssistRow: View {
  @ScaledMetric(relativeTo: .footnote) private var iconHeight: CGFloat = 13
  @Binding var text: String
  var isDisabled = false
  var onScan: (() -> Void)?
  var onEdit: () -> Void = {}

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: LinkstrTheme.inputAssistButtonSpacing) {
        actions
      }
      VStack(alignment: .leading, spacing: LinkstrTheme.metaSpacing) {
        actions
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.bottom, LinkstrTheme.inputAssistBottomSpacing)
    .disabled(isDisabled)
    .opacity(isDisabled ? 0.65 : 1)
    .controlSize(.small)
  }

  @ViewBuilder
  private var actions: some View {
    assistButton("paste", systemImage: "doc.on.clipboard") {
      let clipboard = UIPasteboard.general
      if let value = clipboard.string ?? clipboard.url?.absoluteString {
        text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        onEdit()
      }
    }

    if let onScan {
      assistButton("scan", systemImage: "qrcode.viewfinder", action: onScan)
    }

    if !text.isEmpty {
      assistButton("clear", systemImage: "xmark.circle", tint: LinkstrTheme.destructive.opacity(0.9)) {
        text = ""
        onEdit()
      }
    }
  }

  private func assistButton(
    _ title: String,
    systemImage: String,
    tint: Color = LinkstrTheme.textSecondary,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: LinkstrTheme.inputAssistIconSpacing) {
        Image(systemName: systemImage)
          .resizable()
          .scaledToFit()
          .frame(height: iconHeight)
          .accessibilityHidden(true)
        Text(title)
      }
      .font(LinkstrTheme.font(.footnote, weight: .medium))
      .foregroundStyle(tint)
      .frame(minWidth: LinkstrTheme.minimumInteractiveDimension)
      .frame(minHeight: LinkstrTheme.minimumInteractiveDimension)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

struct LinkstrSheetStatusFooter: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let message: String
  var messageColor: Color = LinkstrTheme.textSecondary

  var body: some View {
    Text(message)
      .font(LinkstrTheme.font(.caption))
      .foregroundStyle(messageColor)
      .frame(maxWidth: .infinity, minHeight: 14, alignment: .center)
      .multilineTextAlignment(.center)
      .padding(.horizontal, LinkstrTheme.screenHorizontalPadding)
      .padding(.top, LinkstrTheme.fieldVerticalPadding)
      .padding(.bottom, LinkstrTheme.fieldVerticalPadding)
      .background(LinkstrTheme.chrome)
      .overlay(alignment: .top) {
        Rectangle()
          .fill(LinkstrTheme.separator)
          .frame(height: 1)
      }
      .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
      .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: message)
  }
}

struct LinkstrSheetFooterStatus {
  let message: String
  let color: Color
}

struct LinkstrSheetMutationFeedback {
  private(set) var errorMessage: String?

  mutating func clear() {
    errorMessage = nil
  }

  mutating func record(errorMessage: String?) {
    let trimmed = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    self.errorMessage = trimmed.isEmpty ? nil : trimmed
  }

  func footerStatus(
    isRunning: Bool,
    progressMessage: String,
    validationMessage: String? = nil,
    validationColor: Color = LinkstrTheme.textSecondary
  ) -> LinkstrSheetFooterStatus? {
    if isRunning {
      return LinkstrSheetFooterStatus(
        message: progressMessage,
        color: LinkstrTheme.textSecondary
      )
    }

    if let errorMessage {
      return LinkstrSheetFooterStatus(
        message: errorMessage,
        color: LinkstrTheme.destructive.opacity(0.9)
      )
    }

    guard let validationMessage, !validationMessage.isEmpty else { return nil }
    return LinkstrSheetFooterStatus(message: validationMessage, color: validationColor)
  }
}

struct LinkstrReadOnlyBanner: View {
  var body: some View {
    HStack(alignment: .top, spacing: LinkstrTheme.buttonRowSpacing) {
      Image(systemName: "person.crop.circle.badge.xmark")
        .font(LinkstrTheme.font(.footnote, weight: .semibold))
        .foregroundStyle(LinkstrTheme.textSecondary)

      Text("you're no longer a member. this session is read-only.")
        .font(LinkstrTheme.font(.caption))
        .foregroundStyle(LinkstrTheme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, LinkstrTheme.fieldHorizontalPadding)
    .padding(.vertical, LinkstrTheme.listRowVerticalPadding)
    .linkstrFieldChrome(fill: LinkstrTheme.panelMuted)
  }
}

enum LinkstrAvatarStyleResolver {
  static func contactInitials(for name: String) -> String {
    let parts =
      name
      .split(whereSeparator: \.isWhitespace)
      .filter { $0.contains(where: \.isLetter) || $0.contains(where: \.isNumber) }

    guard let first = parts.first, let last = parts.last else { return "?" }
    let initials =
      parts.count == 1 ? String(first.prefix(2)) : String(first.prefix(1) + last.prefix(1))
    return String(initials.uppercased().prefix(2))
  }

  static func colorIndex(for seed: String, paletteSize: Int) -> Int {
    Int(stableHash(for: seed) % UInt64(paletteSize))
  }

  private static func stableHash(for seed: String) -> UInt64 {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for scalar in seed.unicodeScalars {
      hash ^= UInt64(scalar.value)
      hash &*= 1_099_511_628_211
    }
    return hash
  }
}

struct LinkstrContactAvatar: View {
  let name: String?
  let size: CGFloat
  let seed: String

  var body: some View {
    Circle()
      .fill(avatarColor)
      .frame(width: size, height: size)
      .overlay {
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          Text(LinkstrAvatarStyleResolver.contactInitials(for: name))
            .font(.system(size: size * 0.32, weight: .semibold))
            .lineLimit(1)
        } else {
          Image(systemName: "person.fill")
            .font(.system(size: size * 0.4, weight: .medium))
        }
      }
      .foregroundStyle(LinkstrTheme.background)
      .accessibilityHidden(true)
  }

  private var avatarColor: Color {
    let colors = [LinkstrTheme.accent, LinkstrTheme.accentPink, LinkstrTheme.textSecondary]
    return colors[LinkstrAvatarStyleResolver.colorIndex(for: seed, paletteSize: colors.count)]
  }
}
