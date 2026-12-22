import SwiftData
import SwiftUI
import UIKit

struct LinkstrNoContactsPrompt: View {
  var message = "no contacts yet. add someone to invite them."
  let addContact: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: LinkstrTheme.compactSpacing) {
      Text(message)
        .font(LinkstrTheme.font(.footnote))
        .foregroundStyle(LinkstrTheme.textSecondary)

      Button(action: addContact) {
        LinkstrActionButtonLabel(title: "add contact", systemImage: "person.badge.plus")
      }
      .linkstrSecondaryButton()
    }
  }
}

// MARK: - NewSessionSheet Helpers

extension NewSessionSheet {
  var canCreateSession: Bool {
    !sessionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var footerStatus: LinkstrSheetFooterStatus? {
    mutationFeedback.footerStatus(
      isRunning: isCreating,
      progressMessage: "creating session…"
    )
  }

  var filteredContacts: [ContactEntity] {
    RecipientSearchLogic.filteredContacts(contacts, query: query, identity: session.resolvedIdentity)
  }

  func toggle(_ npub: String) {
    mutationFeedback.clear()
    if selectedNPubs.contains(npub) {
      selectedNPubs.remove(npub)
    } else {
      selectedNPubs.insert(npub)
    }
  }

  func createSession() {
    guard !isCreating else { return }
    guard canCreateSession else { return }
    dismissKeyboard()
    mutationFeedback.clear()
    let name = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
    let selected = Array(selectedNPubs)
    isCreating = true

    Task { @MainActor in
      let result = await session.performFormMutation {
        await session.createSessionAwaitingRelay(
          name: name,
          memberNPubs: selected, onCreated: onCreated
        )
      }
      isCreating = false
      if result.didSucceed {
        dismiss()
      } else {
        mutationFeedback.record(errorMessage: result.errorMessage)
      }
    }
  }

  func handleSessionNameSubmit() {
    if contacts.isEmpty {
      createSession()
    } else {
      focusedField = .search
    }
  }

  func dismissKeyboard() {
    focusedField = nil
  }
}

// MARK: - SessionManagementSheet Helpers

extension SessionManagementSheet {
  func managementSections(contacts: [ContactEntity]) -> some View {
    let available = contacts.filter { !draft.members.contains($0.targetPubkey) }
    return VStack(alignment: .leading, spacing: LinkstrTheme.sectionStackSpacing) {
      LinkstrInsetSection(title: "add members") {
        if contacts.isEmpty {
          LinkstrNoContactsPrompt {
            focusedField = nil
            isPresentingAddContact = true
          }
        } else if available.isEmpty {
          Text("all your contacts are already in this session.")
            .font(LinkstrTheme.font(.footnote))
            .foregroundStyle(LinkstrTheme.textSecondary)
        } else {
          contactPicker(available)
        }
      }
      archiveSection
      dangerZoneSection
    }
  }

  private func contactPicker(_ available: [ContactEntity]) -> some View {
    let matches = RecipientSearchLogic.filteredContacts(available, query: query, identity: session.resolvedIdentity)
    return DisclosureGroup {
      LinkstrSearchField(prompt: "search contacts", text: $query)
        .focused($focusedField, equals: .search)
        .padding(.top, LinkstrTheme.compactSpacing)
      if matches.isEmpty {
        Text("no contacts match.")
          .font(LinkstrTheme.font(.footnote))
          .foregroundStyle(LinkstrTheme.textSecondary)
      } else {
        VStack(spacing: 0) {
          ForEach(matches) { contact in
            managementContactRow(contact, isLast: contact.id == matches.last?.id)
          }
        }
      }
    } label: {
      Label("choose from contacts", systemImage: "person.badge.plus")
        .font(LinkstrTheme.font(.footnote, weight: .semibold))
        .frame(minHeight: LinkstrTheme.minimumInteractiveDimension)
    }
    .tint(LinkstrTheme.accent)
  }

  @ViewBuilder
  private func managementContactRow(_ contact: ContactEntity, isLast: Bool) -> some View {
    let identity = session.resolvedIdentity(for: contact)
    Button {
      pendingMemberChange = PendingMemberChange(
        member: ContactPresentation(pubkey: contact.targetPubkey, identity: identity, contact: contact),
        isRemoving: false
      )
    } label: {
      HStack(spacing: LinkstrTheme.rowSpacing) {
        LinkstrContactAvatar(name: identity.avatarName, size: LinkstrTheme.memberAvatarSize, seed: identity.npub)
        LinkstrContactIdentityView(
          identity: identity,
          primaryFont: LinkstrTheme.font(.footnote, weight: .medium)
        )

        Spacer()

        Image(systemName: "plus.circle")
          .font(LinkstrTheme.font(.title3, weight: .semibold))
          .foregroundStyle(LinkstrTheme.accent)
      }
      .padding(.vertical, LinkstrTheme.listRowVerticalPadding)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button("copy public key", systemImage: "doc.on.doc") {
        UIPasteboard.general.string = identity.npub
      }
    }
    .accessibilityAction(named: Text("copy public key")) { UIPasteboard.general.string = identity.npub }
    .accessibilityLabel("add \(identity.displayName) to session")

    if !isLast {
      LinkstrListRowDivider(leadingInset: LinkstrTheme.memberAvatarSize + LinkstrTheme.rowSpacing)
    }
  }

  private var dangerZoneSection: some View {
    LinkstrInsetSection(title: "delete session", footer: deleteFooterText) {
      Button(role: .destructive) {
        guard !isSaving, !isDeletingSession else { return }
        focusedField = nil
        mutationFeedback.clear()
        isPresentingDeleteConfirmation = true
      } label: {
        LinkstrActionButtonLabel(title: "delete session", systemImage: "trash")
      }
      .linkstrDestructiveButton()
    }
  }

  @ViewBuilder
  var readOnlySections: some View {
    VStack(alignment: .leading, spacing: LinkstrTheme.sectionStackSpacing) {
      archiveSection
      LinkstrInsetSection(title: "permissions") {
        Text("only the session creator can rename, delete, or change membership.")
          .font(LinkstrTheme.font(.footnote))
          .foregroundStyle(LinkstrTheme.textSecondary)
      }
    }
  }

  @ViewBuilder
  var archiveSection: some View {
    LinkstrInsetSection(
      title: "session visibility",
      footer: archiveFooterText
    ) {
      Button {
        toggleArchived()
      } label: {
        LinkstrActionButtonLabel(
          title: sessionEntity.isArchived ? "unarchive session" : "archive session",
          systemImage: sessionEntity.isArchived ? "tray.and.arrow.up" : "archivebox"
        )
      }
      .linkstrSecondaryButton()
      .disabled(draft.hasChanges)
    }
  }

  var sortedContacts: [ContactEntity] {
    contacts
      .map { contact in
        (contact: contact, displayName: session.resolvedIdentity(for: contact).displayName)
      }
      .sorted {
        $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
      }
      .map(\.contact)
  }

  var canManageSession: Bool {
    session.canManageSession(for: sessionEntity)
  }

  var canSave: Bool {
    !draft.trimmedName.isEmpty && draft.hasChanges && !draft.needsReview
  }

  var footerStatus: LinkstrSheetFooterStatus? {
    mutationFeedback.footerStatus(
      isRunning: isSaving || isDeletingSession,
      progressMessage: isDeletingSession ? "deleting session…" : "saving session…",
      validationMessage: canManageSession && !isDeletingSession && draft.trimmedName.isEmpty
        ? "session name required." : nil
    )
  }

  var archiveFooterText: String {
    if draft.hasChanges { return "save your changes before changing visibility." }
    return sessionEntity.isArchived
      ? "return this session to your list and resume notifications after sync."
      : "move this session to archived and pause notifications after sync."
  }

  var deleteFooterText: String {
    "deleting removes this session from the app and sends delete notices to known members."
  }

  func visibleCurrentMembers(contacts index: [String: ContactEntity]) -> [ContactPresentation] {
    return draft.members.filter { $0 != session.identityService.pubkeyHex }.map { key in
      ContactPresentation(
        pubkey: key,
        identity: session.resolvedIdentity(for: key, contacts: index),
        contact: index[key]
      )
    }.sorted(by: ContactPresentation.ordered)
  }

  func saveSession() {
    guard canManageSession else {
      session.composeError = "only the session creator can manage this session."
      return
    }
    guard !isSaving, !isDeletingSession, canSave, let original = draft.original else { return }
    focusedField = nil
    mutationFeedback.clear()
    isSaving = true

    let memberKeys = draft.members.sorted()
    let nameToSend = draft.trimmedName

    Task { @MainActor in
      let result = await session.performFormMutation {
        await session.updateSessionMembersAwaitingRelay(
          session: sessionEntity, basedOn: original,
          memberNPubs: memberKeys,
          sessionName: nameToSend
        )
      }
      isSaving = false
      if result.didSucceed {
        dismiss()
        LinkstrToast.showSuccess("session changes saved")
      } else {
        mutationFeedback.record(errorMessage: result.errorMessage ?? "couldn’t save session changes.")
      }
    }
  }

  func creatorLabel(contacts: [String: ContactEntity]) -> String {
    let key = sessionEntity.createdByPubkey
    let creator = canManageSession ? "you" : session.resolvedIdentity(for: key, contacts: contacts).displayName
    return "created by \(creator)"
  }

  func pendingChanges(contacts: [String: ContactEntity]) -> String? {
    guard let original = draft.original else { return nil }
    func names(_ keys: Set<String>) -> String {
      keys.map { session.resolvedIdentity(for: $0, contacts: contacts).displayName }.sorted().joined(separator: ", ")
    }
    let added = draft.members.subtracting(original.members)
    let removed = original.members.subtracting(draft.members)
    var changes = [String]()
    if !added.isEmpty { changes.append("add \(names(added))") }
    if !removed.isEmpty { changes.append("remove \(names(removed))") }
    return changes.isEmpty ? nil : changes.joined(separator: "\n")
  }

  func toggleArchived() {
    guard !isSaving, !isDeletingSession, !draft.hasChanges else { return }
    focusedField = nil
    mutationFeedback.clear()
    let archived = !sessionEntity.isArchived
    guard session.setSessionArchived(sessionID: sessionEntity.sessionID, archived: archived) else {
      mutationFeedback.record(errorMessage: session.takeComposeError() ?? "couldn’t update the session archive.")
      return
    }
    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    dismiss()
    LinkstrToast.showSuccess(archived ? "session archived" : "session unarchived")
  }
}
