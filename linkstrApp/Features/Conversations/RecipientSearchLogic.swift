import Foundation

enum RecipientSearchLogic {
  static func filteredContacts<Contact>(
    _ contacts: [Contact], query: String, identity: (Contact) -> LinkstrResolvedIdentity
  ) -> [Contact] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !term.isEmpty else { return contacts }
    return contacts.filter {
      let person = identity($0)
      return person.displayName.lowercased().contains(term)
        || person.chosenName?.lowercased().contains(term) == true
        || person.npub.lowercased().contains(term)
    }
  }
}
