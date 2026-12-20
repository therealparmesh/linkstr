import Foundation

extension Array where Element == ContactEntity {
  var byPubkey: [String: ContactEntity] {
    Dictionary(lazy.map { ($0.targetPubkey, $0) }, uniquingKeysWith: { first, _ in first })
  }
}

struct ContactPresentation: Identifiable {
  let pubkey: String
  let identity: LinkstrResolvedIdentity
  let contact: ContactEntity?
  var id: String { pubkey }

  static func ordered(_ lhs: Self, _ rhs: Self) -> Bool {
    let order = lhs.identity.displayName.localizedCaseInsensitiveCompare(rhs.identity.displayName)
    return order == .orderedSame ? lhs.pubkey < rhs.pubkey : order == .orderedAscending
  }

  static func filtered(_ rows: [Self], query: String) -> [Self] {
    RecipientSearchLogic.filteredContacts(rows, query: query, identity: \.identity)
  }
}
