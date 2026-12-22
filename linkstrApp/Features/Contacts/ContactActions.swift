import SwiftUI
import UIKit

private struct ContactAdditionModifier: ViewModifier {
  @EnvironmentObject private var session: AppSession
  @Binding var pending: ContactPresentation?
  @State private var isAdding = false

  func body(content: Content) -> some View {
    content
      .disabled(isAdding)
      .sheet(item: $pending) { person in
        LinkstrConfirmationSheet(
          title: "add contact",
          message: "add \(person.identity.displayName) to your contacts and public follow list?",
          isDestructive: false,
          onConfirm: { add(person) }
        )
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if isAdding {
          LinkstrSheetStatusFooter(message: "adding contact…")
        }
      }
  }

  private func add(_ person: ContactPresentation) {
    guard !isAdding else { return }
    isAdding = true
    Task { @MainActor in
      await session.ensureContact(pubkey: person.pubkey)
      isAdding = false
    }
  }
}

private struct ContactRemovalModifier: ViewModifier {
  @EnvironmentObject private var session: AppSession
  @Binding var pending: ContactEntity?
  var didRemove: () -> Void
  @State private var isRemoving = false

  func body(content: Content) -> some View {
    content
      .disabled(isRemoving)
      .sheet(item: $pending) { contact in
        let name = session.resolvedIdentity(for: contact).displayName
        LinkstrConfirmationSheet(
          title: "remove contact",
          message: "this removes \(name) from your contacts and public follow list. "
            + "shared sessions and posts stay available.",
          onConfirm: { remove(contact) }
        )
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if isRemoving {
          LinkstrSheetStatusFooter(message: "removing contact…")
        }
      }
  }

  private func remove(_ contact: ContactEntity) {
    guard !isRemoving else { return }
    UINotificationFeedbackGenerator().notificationOccurred(.warning)
    isRemoving = true
    Task { @MainActor in
      let didSucceed = await session.removeContact(contact)
      isRemoving = false
      if didSucceed { didRemove() }
    }
  }
}

extension View {
  func contactAddition(pending: Binding<ContactPresentation?>) -> some View {
    modifier(ContactAdditionModifier(pending: pending))
  }

  func contactRemoval(pending: Binding<ContactEntity?>, didRemove: @escaping () -> Void = {})
    -> some View
  {
    modifier(ContactRemovalModifier(pending: pending, didRemove: didRemove))
  }
}
