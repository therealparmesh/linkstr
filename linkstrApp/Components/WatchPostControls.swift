import SwiftUI

extension EnvironmentValues {
  @Entry var watchPanelBackground = LinkstrTheme.watchOverlay
}

struct WatchPostSummary {
  let author: String
  let timestamp: String
  let editNote: (() -> Void)?
  let caption: String?
  let note: String?
  let reactions: [ReactionSummary]
  let toggleReaction: ((String) -> Void)?
  let pickReaction: (() -> Void)?
  @Binding var expanded: Bool
}

/// Post details and actions stay separate from playback and post paging.
struct WatchPostControls<Content: View>: View {
  @Environment(\.watchPanelBackground) private var panelBackground
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  let summary: WatchPostSummary
  let topInset: CGFloat
  let bottomInset: CGFloat
  let playbackControlsHeight: CGFloat
  var showsLinkPreview = false
  var reservesExpandedSpace = false
  var onReservedHeightChange: (CGFloat) -> Void = { _ in }
  @ViewBuilder let content: (WatchReactionActions) -> Content
  private var isExpanded: Bool { summary.expanded }
  @State private var headerHeight = LinkstrTheme.minimumInteractiveDimension
  @State private var contentHeight: CGFloat = .infinity

  var body: some View {
    GeometryReader { proxy in
      let bottom = bottomInset + playbackControlsHeight
      let availableHeight = max(1, proxy.size.height - topInset - bottom - LinkstrTheme.screenTopPadding)
      let panelShape = UnevenRoundedRectangle(
        topLeadingRadius: LinkstrTheme.cardCornerRadius,
        bottomLeadingRadius: 0,
        bottomTrailingRadius: 0,
        topTrailingRadius: LinkstrTheme.cardCornerRadius,
        style: .continuous
      )
      VStack(spacing: 0) {
        header
          .onGeometryChange(for: CGFloat.self) {
            $0.size.height
          } action: {
            headerHeight = $0
          }
        ZStack(alignment: .topLeading) {
          if isExpanded {
            detailsView(availableHeight: max(1, min(proxy.size.height / 2, availableHeight - headerHeight)))
              .transition(.identity)
          } else {
            collapsedBody
              .transition(.identity)
          }
        }
        .clipped()
      }
      .padding(.bottom, playbackControlsHeight == 0 ? LinkstrTheme.metaSpacing : 0)
      .onGeometryChange(for: CGFloat.self) {
        $0.size.height
      } action: { height in
        if !isExpanded || reservesExpandedSpace { onReservedHeightChange(height) }
      }
      .linkstrReadableContent()
      .background(panelBackground, in: panelShape)
      .overlay {
        panelShape
          .strokeBorder(LinkstrTheme.separator, lineWidth: 1)
          .mask(alignment: .top) {
            LinearGradient(
              colors: [.white, .white, .clear],
              startPoint: .top,
              endPoint: .bottom
            )
            .frame(height: LinkstrTheme.cardCornerRadius)
          }
          .allowsHitTesting(false)
      }
      .clipShape(panelShape)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
      .padding(.bottom, bottom)
    }
    .background(alignment: .bottom) {
      if playbackControlsHeight == 0 {
        panelBackground
          .frame(height: bottomInset)
          .allowsHitTesting(false)
      }
    }
    .accessibilityAction(.escape) { setExpanded(false) }
  }

  private var collapsedCaption: String? {
    let preview = summary.note ?? (showsLinkPreview ? nil : summary.caption)
    return preview.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
  }

  private func detailsView(availableHeight: CGFloat) -> some View {
    ScrollView {
      content(WatchReactionActions(summary: summary))
        .padding(.bottom, LinkstrTheme.compactSpacing)
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          contentHeight = $0
        }
    }
    .scrollBounceBehavior(.basedOnSize)
    .frame(height: min(contentHeight, availableHeight), alignment: .top)
  }

  private var collapsedBody: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let caption = collapsedCaption {
        Button {
          setExpanded(true)
        } label: {
          Text(caption)
            .font(LinkstrTheme.font(.subheadline))
            .foregroundStyle(LinkstrTheme.textPrimary)
            .lineLimit(verticalSizeClass == .compact ? 1 : 2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, LinkstrTheme.screenHorizontalPadding)
            .padding(.bottom, LinkstrTheme.metaSpacing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHidden(true)
        .contextMenu {
          if summary.note != nil, let editNote = summary.editNote {
            Button("edit note", systemImage: "pencil", action: editNote)
          }
        }
      }
      WatchReactionActions(summary: summary)
    }
  }

  private var header: some View {
    let caption = isExpanded ? nil : collapsedCaption
    return Button {
      setExpanded(!isExpanded)
    } label: {
      HStack(alignment: .center, spacing: LinkstrTheme.rowSpacing) {
        let layout =
          dynamicTypeSize.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: LinkstrTheme.metaSpacing))
          : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: LinkstrTheme.compactSpacing))
        layout {
          Text(summary.author).font(LinkstrTheme.font(.caption, weight: .semibold)).lineLimit(1)
          Text(summary.timestamp).font(LinkstrTheme.font(.caption)).lineLimit(1)
        }
        .foregroundStyle(LinkstrTheme.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.up")
          .font(LinkstrTheme.font(.subheadline, weight: .semibold))
          .dynamicTypeSize(...DynamicTypeSize.xLarge)
          .foregroundStyle(LinkstrTheme.textSecondary)
          .rotationEffect(.degrees(isExpanded ? 180 : 0))
          .frame(width: LinkstrTheme.minimumInteractiveDimension)
          .accessibilityHidden(true)
      }
      .padding(.trailing, -LinkstrTheme.toolbarOpticalInset)
      .padding(.horizontal, LinkstrTheme.screenHorizontalPadding)
      .padding(.top, LinkstrTheme.panelPadding)
      .padding(.bottom, LinkstrTheme.compactSpacing)
      .frame(maxWidth: .infinity, minHeight: LinkstrTheme.minimumInteractiveDimension, alignment: .top)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(summary.author), \(summary.timestamp), \(caption ?? "post details")")
    .accessibilityIdentifier("post details")
    .accessibilityValue(isExpanded ? "expanded" : "collapsed")
    .accessibilityHint(isExpanded ? "hide post details" : "show post details")
    .contextMenu {
      if !isExpanded, summary.note != nil, let editNote = summary.editNote {
        Button("edit note", systemImage: "pencil", action: editNote)
      }
    }
    .accessibilityActions {
      if !isExpanded, summary.note != nil, let editNote = summary.editNote {
        Button("edit note", action: editNote)
      }
    }
    .accessibilityAction(.escape) { setExpanded(false) }
  }

  private func setExpanded(_ expanded: Bool) {
    withAnimation(reduceMotion ? nil : .default) {
      summary.expanded = expanded
    }
  }
}

struct WatchReactionActions: View {
  let summary: WatchPostSummary

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: LinkstrTheme.metaSpacing) {
        chips(showsSuggestions: true)
        picker
      }
      .fixedSize(horizontal: true, vertical: false)

      HStack(spacing: LinkstrTheme.metaSpacing) {
        ScrollView(.horizontal) {
          chips(showsSuggestions: summary.reactions.isEmpty)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        picker
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .foregroundStyle(LinkstrTheme.textPrimary)
    .padding(.horizontal, LinkstrTheme.screenHorizontalPadding)
  }

  private func chips(showsSuggestions: Bool) -> some View {
    LinkstrReactionRow(
      summaries: summary.reactions,
      mode: .watch,
      onToggleEmoji: summary.toggleReaction,
      showsSuggestions: showsSuggestions
    )
  }

  @ViewBuilder private var picker: some View {
    if let pickReaction = summary.pickReaction {
      Button(action: pickReaction) {
        Image(systemName: "face.smiling")
          .overlay(alignment: .topTrailing) {
            Image(systemName: "plus")
              .font(.system(size: 8, weight: .bold))
              .padding(2)
              .background(LinkstrTheme.background, in: Circle())
              .offset(x: 4, y: -3)
          }
          .font(LinkstrTheme.font(.title3, weight: .semibold))
          .foregroundStyle(LinkstrTheme.accent)
          .linkstrReactionChip(compact: true)
      }
      .buttonStyle(ReactionPressButtonStyle())
      .accessibilityLabel("add reaction")
    }
  }
}
