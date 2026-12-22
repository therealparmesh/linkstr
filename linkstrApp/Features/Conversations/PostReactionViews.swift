import SwiftUI
import UIKit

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
    return
      Dictionary(grouping: reactions, by: \.emoji)
      .map { emoji, groupedReactions -> ReactionSummary in
        ReactionSummary(
          emoji: emoji,
          count: groupedReactions.count,
          includesCurrentUser: myPubkeyHash.map { hash in
            groupedReactions.contains { $0.senderMatchesHash(hash) }
          } ?? false
        )
      }
      .sorted { $0.count == $1.count ? $0.emoji < $1.emoji : $0.count > $1.count }
  }
}

struct ReactionParticipantBreakdown: Identifiable {
  let id: String
  let displayName: String
  let emojis: [String]
}

struct LinkstrReactionRow: View {
  enum Mode { case interactive, readOnly, watch }

  let summaries: [ReactionSummary]
  var mode: Mode = .interactive
  let onToggleEmoji: ((String) -> Void)?
  var showsSuggestions = true
  @Environment(\.reactionParticipants) private var reactionParticipants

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

  private func announceReactionPeople(_ emoji: String) {
    let names = reactionParticipants.filter { $0.emojis.contains(emoji) }.map(\.displayName)
    guard !names.isEmpty else { return }
    AccessibilityNotification.Announcement(names.formatted(.list(type: .and))).post()
  }

  private func summaryChip(_ summary: ReactionSummary) -> some View {
    Button {
      if let onToggleEmoji { onToggleEmoji(summary.emoji) } else { announceReactionPeople(summary.emoji) }
    } label: {
      ReactionChipLabel(emoji: summary.emoji, count: String(summary.count))
    }
    .buttonStyle(ReactionButtonStyle(summary: summary, compact: mode == .watch))
    .accessibilityLabel("\(summary.emoji), \(summary.count) reaction\(summary.count == 1 ? "" : "s")")
    .accessibilityValue(summary.includesCurrentUser ? "you reacted" : "")
    .accessibilityHint(onToggleEmoji == nil ? "hear who reacted" : "add or remove your reaction")
    .accessibilityActions {
      if onToggleEmoji != nil {
        Button("hear who reacted with \(summary.emoji)") { announceReactionPeople(summary.emoji) }
      }
    }
  }

  private func quickEmojiButton(_ emoji: String) -> some View {
    Button {
      onToggleEmoji?(emoji)
    } label: {
      ReactionChipLabel(emoji: emoji, count: nil)
        .linkstrReactionChip(compact: mode == .watch)
    }
    .buttonStyle(ReactionPressButtonStyle())
    .accessibilityLabel("react with \(emoji)")
  }
}

extension EnvironmentValues {
  @Entry fileprivate var reactionParticipants: [ReactionParticipantBreakdown] = []
}

struct ReactionPressButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
  }
}

private struct ReactionButtonStyle: PrimitiveButtonStyle {
  private struct PressState {
    var isPressed = false
    var hold: ReactionHold?
  }

  let summary: ReactionSummary
  let compact: Bool
  @GestureState private var pressState = PressState()

  func makeBody(configuration: Configuration) -> some View {
    // Track the touch past recognition so release and cancellation both clear the preview.
    let press = LongPressGesture()
      .sequenced(before: DragGesture(minimumDistance: 0))
      .updating($pressState) { phase, state, _ in
        switch phase {
        case .first(true):
          state.isPressed = true
        case .second(true, let drag):
          if !state.isPressed { state.isPressed = true }
          if state.hold == nil { state.hold = ReactionHold(emoji: summary.emoji) }
          if let drag { state.hold?.move(to: drag.translation.height) }
        default:
          state = PressState()
        }
      }

    configuration.label
      .linkstrReactionChip(isSelected: summary.includesCurrentUser, compact: compact, hold: pressState.hold)
      .opacity(pressState.isPressed ? 0.8 : 1)
      .gesture(
        TapGesture().exclusively(before: press)
          .onEnded { if case .first = $0 { configuration.trigger() } }
      )
      .onChange(of: pressState.hold != nil) { _, isHeld in
        if isHeld { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
      }
  }
}

// Only the list tracks finger movement. Resolving participant names stays off the drag path.
@Observable
final class ReactionHold {
  let emoji: String
  private(set) var speed: CGFloat = 0
  private var neutral: CGFloat = 0

  init(emoji: String) { self.emoji = emoji }

  func move(to translation: CGFloat) {
    // Let the neutral point follow long drags so reversing never requires going past the screen edge.
    let deadZone: CGFloat = 8
    let distance = min(72, max(-72, neutral - translation))
    neutral = translation + distance
    speed = (distance < 0 ? -1 : 1) * max(0, abs(distance) - deadZone) * 8
  }
}

private struct HeldReaction: PreferenceKey {
  let gesture: ReactionHold
  let bounds: Anchor<CGRect>

  static let defaultValue: HeldReaction? = nil

  static func reduce(value: inout HeldReaction?, nextValue: () -> HeldReaction?) { value = value ?? nextValue() }
}

struct ReactionPeoplePresenter: ViewModifier {
  var insets = EdgeInsets()
  let participants: () -> [ReactionParticipantBreakdown]

  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content
      .environment(\.reactionParticipants, voiceOverEnabled ? participants() : [])
      .overlayPreferenceValue(HeldReaction.self) { held in
        let people = held.map { held in participants().filter { $0.emojis.contains(held.gesture.emoji) } } ?? []
        let isShowing = held != nil && !people.isEmpty
        ZStack {
          Color.clear
          if let held, !people.isEmpty {
            ReactionPeopleDialog(held: held, insets: insets, people: people)
              .transition(.opacity)
          }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isShowing)
      }
  }
}

private struct ReactionPeopleDialog: View {
  let held: HeldReaction
  let insets: EdgeInsets
  let people: [ReactionParticipantBreakdown]
  @State private var namesHeight: CGFloat = .infinity
  @State private var viewportHeight: CGFloat = 0
  @State private var offset: CGFloat = 0

  private var limit: CGFloat {
    // Ignore fractional layout rounding when the last line already fits.
    let overflow = namesHeight - viewportHeight
    return overflow.isFinite && overflow > 1 ? overflow : 0
  }

  var body: some View {
    ZStack {
      GeometryReader { proxy in
        Path { path in
          path.addRect(CGRect(origin: .zero, size: proxy.size))
          path.addPath(Capsule().path(in: proxy[held.bounds]))
        }
        .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
      }
      .ignoresSafeArea()

      GeometryReader { proxy in
        let chip = proxy[held.bounds]
        let center = proxy.size.height / 2
        let above = chip.midY >= center
        let room = above ? chip.minY : proxy.size.height - chip.maxY
        // Stay centered unless the card would cover the held reaction.
        card
          .padding(LinkstrTheme.screenHorizontalPadding)
          .visualEffect { content, geometry in
            let overlap = max(0, center + geometry.size.height / 2 - room)
            return content.offset(y: above ? -overlap : overlap)
          }
          .frame(maxHeight: max(0, room))
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .padding(insets)
    }
  }

  private var card: some View {
    VStack(alignment: .leading, spacing: LinkstrTheme.compactSpacing) {
      HStack {
        Text("\(held.gesture.emoji)  \(people.count)")
          .font(LinkstrTheme.font(.headline, weight: .semibold))
          .lineLimit(1)
          .layoutPriority(1)
        if limit > 0 {
          Spacer()
          ViewThatFits(in: .horizontal) {
            Text("slide to scroll").fixedSize()
            Image(systemName: "arrow.up.and.down")
          }
          .font(LinkstrTheme.font(.caption))
          .foregroundStyle(LinkstrTheme.textSecondary)
        }
      }
      names
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          namesHeight = $0
        }
        .offset(y: -offset)
        .frame(minHeight: 0, maxHeight: min(namesHeight, 320), alignment: .top)
        .clipped()
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          viewportHeight = $0
        }
        .onChange(of: limit) { _, limit in offset = min(offset, limit) }
        .background { autoScroll }
    }
    .foregroundStyle(LinkstrTheme.textPrimary)
    .padding(LinkstrTheme.panelPadding)
    .frame(maxWidth: 300)
    .linkstrCardSurface()
  }

  @ViewBuilder private var autoScroll: some View {
    let speed = held.gesture.speed
    if (speed > 0 && offset < limit) || (speed < 0 && offset > 0) {
      TimelineView(.animation) { frame in
        Color.clear.onChange(of: frame.date) { previous, now in
          offset = min(limit, max(0, offset + speed * now.timeIntervalSince(previous)))
        }
      }
    }
  }

  private var names: some View {
    VStack(alignment: .leading, spacing: LinkstrTheme.buttonRowSpacing) {
      ForEach(people) { Text($0.displayName).font(LinkstrTheme.font(.body)) }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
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
  func linkstrReactionChip(isSelected: Bool = false, compact: Bool, hold: ReactionHold? = nil) -> some View {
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
      .overlay {
        if isSelected || !compact {
          Capsule().strokeBorder(isSelected ? LinkstrTheme.accent : LinkstrTheme.separator, lineWidth: 1)
        }
      }
      .anchorPreference(key: HeldReaction.self, value: .bounds) { bounds in
        hold.map { HeldReaction(gesture: $0, bounds: bounds) }
      }
      .frame(minHeight: LinkstrTheme.minimumInteractiveDimension)
      .contentShape(Rectangle())
  }
}
