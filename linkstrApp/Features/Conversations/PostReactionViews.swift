import SwiftUI

struct ReactionSummary: Identifiable, Hashable {
  let emoji: String
  let count: Int
  let includesCurrentUser: Bool

  var id: String { emoji }

  var readOnlyBadgeText: String? {
    guard count > 1 else { return nil }
    return count > 10 ? "10+" : "\(count)"
  }

  static func summaries(from reactions: [SessionReactionEntity], myPubkey: String?) -> [ReactionSummary] {
    guard !reactions.isEmpty else { return [] }
    let myPubkeyHash = myPubkey.map { LocalDataCrypto.shared.digestHex($0) }
    return Dictionary(grouping: reactions, by: \.emoji)
      .map { emoji, grouped in
        ReactionSummary(
          emoji: emoji,
          count: grouped.count,
          includesCurrentUser: myPubkeyHash.map { hash in grouped.contains { $0.senderMatchesHash(hash) } } ?? false
        )
      }
      .sorted { $0.count == $1.count ? $0.emoji < $1.emoji : $0.count > $1.count }
  }
}

struct ReactionParticipantBreakdown: Identifiable, Equatable {
  let id: String
  let displayName: String
  let avatarName: String?
  let avatarSeed: String
  let isCurrentUser: Bool
  let emojis: [String]
}

enum ReactionPeopleFilter {
  static func normalizedSelection(_ selectedEmoji: String?, summaries: [ReactionSummary]) -> String? {
    selectedEmoji.flatMap { emoji in summaries.contains { $0.emoji == emoji } ? emoji : nil }
  }

  static func filteredParticipants(
    _ participants: [ReactionParticipantBreakdown], for emoji: String?
  ) -> [ReactionParticipantBreakdown] {
    guard let emoji else { return participants }
    return participants.filter { $0.emojis.contains(emoji) }
  }

  static func totalReactionCount(in summaries: [ReactionSummary]) -> Int {
    summaries.reduce(0) { $0 + $1.count }
  }
}

struct LinkstrReactionRow: View {
  enum Mode { case interactive, readOnly, watch }

  let summaries: [ReactionSummary]
  var mode: Mode = .interactive
  let onToggleEmoji: ((String) -> Void)?
  var onShowPeople: ((String) -> Void)?
  var showsSuggestions = true

  private let quickEmojis = ["❤️", "👀"]
  private let readOnlyMaxEmojiCount = 10
  private var readOnlyOverflowCount: Int { max(0, summaries.count - readOnlyMaxEmojiCount) }

  var body: some View {
    if mode == .watch {
      HStack(spacing: LinkstrTheme.metaSpacing) {
        ForEach(summaries) { summaryChip($0) }
        if showsSuggestions { suggestions }
      }
    } else {
      scrollingReactions
    }
  }

  private var scrollingReactions: some View {
    ScrollView(.horizontal) {
      HStack(alignment: .center, spacing: LinkstrTheme.tightSpacing) {
        if mode == .readOnly {
          ForEach(summaries.prefix(readOnlyMaxEmojiCount)) { readOnlySummaryText($0) }
          if readOnlyOverflowCount > 0 {
            Text("+\(readOnlyOverflowCount)")
              .font(LinkstrTheme.font(.caption))
              .foregroundStyle(LinkstrTheme.textSecondary)
              .accessibilityLabel(
                readOnlyOverflowCount == 1 ? "1 more emoji type" : "\(readOnlyOverflowCount) more emoji types"
              )
          }
        } else {
          ForEach(summaries) { summaryChip($0) }
          suggestions
        }
      }
    }
    .scrollIndicators(.hidden)
    .scrollBounceBehavior(.basedOnSize)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private var suggestions: some View {
    if onToggleEmoji != nil {
      ForEach(quickEmojis.filter { emoji in !summaries.contains { $0.emoji == emoji } }, id: \.self) {
        quickEmojiButton($0)
      }
    }
  }

  private func readOnlySummaryText(_ summary: ReactionSummary) -> some View {
    ReactionChipLabel(emoji: summary.emoji, count: summary.readOnlyBadgeText)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("\(summary.count) \(summary.emoji) reaction\(summary.count == 1 ? "" : "s")")
  }

  private func summaryChip(_ summary: ReactionSummary) -> some View {
    ReactionSummaryChip(
      summary: summary, compact: mode == .watch, onToggleEmoji: onToggleEmoji, onShowPeople: onShowPeople
    )
  }

  private func quickEmojiButton(_ emoji: String) -> some View {
    Button {
      onToggleEmoji?(emoji)
    } label: {
      ReactionChipLabel(emoji: emoji, count: nil)
    }
    .buttonStyle(ReactionChipButtonStyle(isSelected: false, compact: mode == .watch))
    .accessibilityLabel("react with \(emoji)")
  }
}

private struct ReactionSummaryChip: View {
  let summary: ReactionSummary
  let compact: Bool
  let onToggleEmoji: ((String) -> Void)?
  let onShowPeople: ((String) -> Void)?

  @State private var suppressNextTap = false
  @State private var longPressHapticCount = 0

  var body: some View {
    Button {
      if suppressNextTap {
        suppressNextTap = false
        return
      }
      if let onToggleEmoji { onToggleEmoji(summary.emoji) } else { onShowPeople?(summary.emoji) }
    } label: {
      ReactionChipLabel(emoji: summary.emoji, count: String(summary.count))
    }
    .buttonStyle(
      ReactionChipButtonStyle(
        isSelected: summary.includesCurrentUser,
        compact: compact,
        onPressStarted: { suppressNextTap = false },
        onPressCleared: { if suppressNextTap { suppressNextTap = false } },
        onLongPress: onShowPeople.map { showPeople in
          {
            suppressNextTap = true
            longPressHapticCount += 1
            showPeople(summary.emoji)
          }
        }
      )
    )
    .sensoryFeedback(.impact(weight: .medium), trigger: longPressHapticCount)
    .accessibilityLabel("\(summary.emoji), \(summary.count) reaction\(summary.count == 1 ? "" : "s")")
    .accessibilityValue(summary.includesCurrentUser ? "you reacted" : "")
    .accessibilityHint(
      onToggleEmoji == nil ? (onShowPeople != nil ? "see who reacted" : "") : "add or remove your reaction"
    )
    .accessibilityActions {
      if onToggleEmoji != nil, let onShowPeople {
        Button("see who reacted with \(summary.emoji)") { onShowPeople(summary.emoji) }
      }
    }
  }
}

struct ReactionChipButtonStyle: ButtonStyle {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  let isSelected: Bool
  let compact: Bool
  var onPressStarted: (() -> Void)?
  var onPressCleared: (() -> Void)?
  var onLongPress: (() -> Void)?

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .linkstrReactionChip(isSelected: isSelected, compact: compact, isPressed: configuration.isPressed)
      .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
      .opacity(configuration.isPressed ? 0.9 : 1)
      .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: configuration.isPressed)
      .task(id: configuration.isPressed) {
        if configuration.isPressed {
          onPressStarted?()
          guard let onLongPress else { return }
          guard (try? await Task.sleep(for: .milliseconds(450))) != nil, !Task.isCancelled else { return }
          onLongPress()
        } else if let onPressCleared {
          guard (try? await Task.sleep(for: .milliseconds(150))) != nil, !Task.isCancelled else { return }
          onPressCleared()
        }
      }
  }
}

struct ReactionPeopleSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let summaries: [ReactionSummary]
  let participants: [ReactionParticipantBreakdown]
  @State private var selectedEmoji: String?

  init(summaries: [ReactionSummary], participants: [ReactionParticipantBreakdown], initialEmoji: String?) {
    self.summaries = summaries
    self.participants = participants
    _selectedEmoji = State(initialValue: ReactionPeopleFilter.normalizedSelection(initialEmoji, summaries: summaries))
  }

  var body: some View {
    let activeEmoji = ReactionPeopleFilter.normalizedSelection(selectedEmoji, summaries: summaries)
    let filtered = ReactionPeopleFilter.filteredParticipants(participants, for: activeEmoji)
    let totalCount = ReactionPeopleFilter.totalReactionCount(in: summaries)

    NavigationStack {
      ZStack {
        LinkstrBackgroundView()
        VStack(spacing: 0) {
          LinkstrSheetHeader(title: "reactions", closeLabel: "close reactions") { dismiss() }
          if !summaries.isEmpty {
            filterBar(activeEmoji: activeEmoji, totalCount: totalCount)
              .padding(.horizontal, LinkstrTheme.screenHorizontalPadding)
              .padding(.bottom, LinkstrTheme.compactSpacing)
              .linkstrReadableContent()
          }
          ScrollView {
            if filtered.isEmpty {
              LinkstrCenteredEmptyStateView(
                title: "no reactions yet", systemImage: "face.smiling",
                description: "reactions on this post appear here."
              )
              .frame(maxWidth: .infinity, minHeight: 200)
              .linkstrPageContentLayout(topPadding: LinkstrTheme.pinnedPageContentTopPadding)
            } else {
              VStack(spacing: 0) {
                ForEach(filtered) { person in
                  participantRow(person, activeEmoji: activeEmoji)
                  if person.id != filtered.last?.id {
                    LinkstrListRowDivider(leadingInset: LinkstrTheme.memberAvatarSize + LinkstrTheme.rowSpacing)
                  }
                }
              }
              .padding(.horizontal, LinkstrTheme.fieldHorizontalPadding)
              .padding(.vertical, LinkstrTheme.metaSpacing)
              .linkstrCardSurface()
              .linkstrPageContentLayout(topPadding: LinkstrTheme.pinnedPageContentTopPadding)
            }
          }
          .scrollBounceBehavior(.basedOnSize)
        }
      }
      .toolbarVisibility(.hidden, for: .navigationBar)
    }
    .onChange(of: summaries) { _, current in
      selectedEmoji = ReactionPeopleFilter.normalizedSelection(selectedEmoji, summaries: current)
    }
  }

  private func filterBar(activeEmoji: String?, totalCount: Int) -> some View {
    ScrollViewReader { proxy in
      ScrollView(.horizontal) {
        HStack(spacing: LinkstrTheme.tightSpacing) {
          filterPill(
            emoji: nil, activeEmoji: activeEmoji,
            label: "all, \(totalCount) reaction\(totalCount == 1 ? "" : "s")"
          ) {
            HStack(spacing: LinkstrTheme.metaSpacing) {
              Text("all")
                .font(LinkstrTheme.font(.subheadline, weight: .semibold))
                .foregroundStyle(LinkstrTheme.textPrimary)
              Text("\(totalCount)")
                .font(LinkstrTheme.font(.caption, weight: .medium).monospacedDigit())
                .foregroundStyle(LinkstrTheme.textSecondary)
            }
            .fixedSize(horizontal: true, vertical: false)
          }
          ForEach(summaries) { summary in
            filterPill(
              emoji: summary.emoji, activeEmoji: activeEmoji,
              label: "\(summary.emoji), \(summary.count) reaction\(summary.count == 1 ? "" : "s")"
            ) {
              ReactionChipLabel(emoji: summary.emoji, count: String(summary.count))
            }
            .id(summary.emoji)
          }
        }
      }
      .scrollIndicators(.hidden)
      .scrollBounceBehavior(.basedOnSize)
      .onAppear { if let activeEmoji { proxy.scrollTo(activeEmoji, anchor: .center) } }
    }
  }

  private func filterPill<Label: View>(
    emoji: String?, activeEmoji: String?, label: String, @ViewBuilder content: () -> Label
  ) -> some View {
    let isSelected = activeEmoji == emoji
    return Button(action: { selectFilter(emoji) }, label: content)
      .buttonStyle(ReactionChipButtonStyle(isSelected: isSelected, compact: false))
      .accessibilityLabel(label)
      .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  private func selectFilter(_ emoji: String?) {
    withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) { selectedEmoji = emoji }
  }

  private func participantRow(_ person: ReactionParticipantBreakdown, activeEmoji: String?) -> some View {
    let contentLayout =
      dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: LinkstrTheme.metaSpacing))
      : AnyLayout(HStackLayout(alignment: .center, spacing: LinkstrTheme.compactSpacing))

    return HStack(spacing: LinkstrTheme.rowSpacing) {
      LinkstrContactAvatar(name: person.avatarName, size: LinkstrTheme.memberAvatarSize, seed: person.avatarSeed)
      contentLayout {
        Text(person.displayName)
          .font(LinkstrTheme.font(.body, weight: person.isCurrentUser ? .semibold : .regular))
          .foregroundStyle(person.isCurrentUser ? LinkstrTheme.accent : LinkstrTheme.textPrimary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
        if activeEmoji == nil {
          Text(person.emojis.joined(separator: " "))
            .font(LinkstrTheme.font(.title3))
            .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
        }
      }
    }
    .padding(.vertical, LinkstrTheme.listRowVerticalPadding)
    .accessibilityElement(children: .combine)
  }
}

private struct ReactionChipLabel: View {
  let emoji: String
  let count: String?

  var body: some View {
    HStack(spacing: LinkstrTheme.metaSpacing) {
      Text(emoji)
        .font(LinkstrTheme.font(.title3))
        .foregroundStyle(LinkstrTheme.textPrimary)
      if let count {
        Text(count)
          .font(LinkstrTheme.font(.caption, weight: .medium).monospacedDigit())
          .foregroundStyle(LinkstrTheme.textSecondary)
      }
    }
    .fixedSize(horizontal: true, vertical: false)
  }
}

extension View {
  func linkstrReactionChip(isSelected: Bool = false, compact: Bool, isPressed: Bool = false) -> some View {
    padding(.horizontal, compact ? LinkstrTheme.tightSpacing : 10)
      .padding(.vertical, LinkstrTheme.metaSpacing)
      .frame(
        minWidth: LinkstrTheme.minimumInteractiveDimension,
        minHeight: compact ? nil : LinkstrTheme.minimumInteractiveDimension
      )
      .background {
        if compact {
          Capsule().fill(.thinMaterial)
        } else {
          Capsule().fill(isSelected ? LinkstrTheme.panelElevated : LinkstrTheme.panel)
        }
      }
      .overlay { if isPressed { Capsule().fill(LinkstrTheme.textPrimary.opacity(compact ? 0.12 : 0.08)) } }
      .overlay {
        if isSelected || !compact {
          Capsule().strokeBorder(isSelected ? LinkstrTheme.accent : LinkstrTheme.separator, lineWidth: 1)
        }
      }
      .frame(minHeight: LinkstrTheme.minimumInteractiveDimension)
      .contentShape(Rectangle())
  }
}
