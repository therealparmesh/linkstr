import SwiftUI
import UIKit

struct NewPostSheet: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var session: AppSession

  let sessionEntity: SessionEntity
  let memberAvatars: [SessionMemberAvatar]

  @State private var link = ""
  @State private var note = ""

  var body: some View {
    LinkstrShareForm(
      target: sessionEntity, recipients: memberAvatars,
      isReadOnly: !session.isCurrentUserActiveMember(of: sessionEntity),
      link: $link, note: $note,
      cancel: { dismiss() },
      onSent: { _, _ in
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss()
      },
      destination: { _ in ShareSelectedSessionRow(session: sessionEntity, memberAvatars: memberAvatars) }
    )
  }
}

struct LinkstrShareForm<Destination: View>: View {
  @EnvironmentObject private var session: AppSession
  let target: SessionEntity?
  let recipients: [SessionMemberAvatar]
  var isReadOnly = false
  @Binding var link: String
  @Binding var note: String
  let cancel: () -> Void
  let onSent: (String, String) -> Void
  @ViewBuilder let destination: (@escaping () -> Void) -> Destination

  @State private var isSending = false
  @State private var mutationFeedback = LinkstrSheetMutationFeedback()
  @FocusState private var focusedField: LinkstrShareDraftFields.Field?

  var body: some View {
    NavigationStack {
      ZStack {
        LinkstrBackgroundView()
        ScrollView {
          VStack(alignment: .leading, spacing: LinkstrTheme.sectionStackSpacing) {
            LinkstrInsetSection(title: "to") {
              destination { focusedField = nil }.disabled(isSending)
            }

            if isReadOnly {
              LinkstrReadOnlyBanner()
            }

            LinkstrShareDraftFields(
              link: $link, note: $note, normalizedURL: normalizedURL,
              isSending: isSending, focusedField: $focusedField
            )
          }
          .linkstrPageContentLayout()
        }
        .modifier(LinkstrFocusedFieldScrolling(focusedField: focusedField))
      }
      .linkstrBarChrome()
      .navigationBarTitleDisplayMode(.inline)
      .linkstrSheetHeader(title: "share a link") {
        LinkstrHeaderButton(title: "cancel", icon: "xmark", action: cancel)
          .disabled(isSending)
      } actions: {
        EmptyView()
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        LinkstrShareFooter(
          status: footerStatus, canSend: canSend, isSending: isSending,
          editingDestination: focusedField == nil ? nil : target?.name ?? "choose a session",
          endEditing: { focusedField = nil }, send: sendPost
        )
      }
      .scrollDismissesKeyboard(.immediately)
      .onChange(of: link) { _, _ in mutationFeedback.clear() }
      .onChange(of: note) { _, _ in mutationFeedback.clear() }
      .onChange(of: target?.sessionID) { _, _ in mutationFeedback.clear() }
    }
    .interactiveDismissDisabled(isSending)
  }

  private var normalizedURL: String? {
    LinkstrDeepLinkCodec.webURL(fromInput: link)
  }

  private var canSend: Bool {
    !isSending && target != nil && !isReadOnly && normalizedURL != nil
  }

  private var validationMessage: String? {
    if isReadOnly { return "you're no longer a member of this session." }
    if normalizedURL == nil && !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return "enter a valid link."
    }
    return nil
  }

  private var footerStatus: LinkstrSheetFooterStatus? {
    mutationFeedback.footerStatus(
      isRunning: isSending,
      progressMessage: "connecting to share your link",
      validationMessage: validationMessage,
      validationColor: LinkstrTheme.destructive.opacity(0.9)
    )
  }

  private func sendPost() {
    guard canSend, let target, let normalizedURL else { return }
    let id = target.sessionID
    let name = target.name
    link = normalizedURL
    focusedField = nil
    mutationFeedback.clear()

    let reviewedPeerPubkeys = Set(recipients.map(\.pubkey))
    let submittedNote = note
    isSending = true

    Task { @MainActor in
      let result = await session.performFormMutation {
        await session.createSessionPostAwaitingRelay(
          url: normalizedURL, note: submittedNote, session: target, reviewedPeerPubkeys: reviewedPeerPubkeys
        )
      }
      isSending = false
      if result.didSucceed {
        onSent(id, name)
      } else {
        mutationFeedback.record(errorMessage: result.errorMessage)
      }
    }
  }
}
