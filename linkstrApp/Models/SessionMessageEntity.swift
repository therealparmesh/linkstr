import Foundation
import SwiftData

enum SessionMessageKind: String {
  case root
}

@Model
final class SessionMessageEntity {
  @Attribute(.unique) var storageID: String
  #Index<SessionMessageEntity>(
    [\.ownerPubkey, \.kindRaw, \.timestamp], [\.ownerPubkey, \.conversationID], [\.senderPubkeyHash]
  )

  var eventID: String
  var ownerPubkey: String
  var conversationID: String
  var rootID: String
  var kindRaw: String
  var senderPubkeyHash: String
  var receiverPubkeyHash: String
  var encryptedSenderPubkey: String
  var encryptedReceiverPubkey: String
  var encryptedURL: String?
  var encryptedNote: String?
  var noteEditedAt: Date?
  var noteEditEventID: String?
  var timestamp: Date
  var isArchived: Bool
  var readAt: Date?
  var linkTypeRaw: String
  var encryptedThumbnailURL: String?
  var encryptedMetadataTitle: String?
  var metadataPreviewVersion: Int?
  var cachedMediaPath: String?
  var cachedMediaSourceURL: String?
  var publishedTransportEventIDsStorage: String?

  @Transient private var _senderPubkey: String?
  var senderPubkey: String {
    if let cached = _senderPubkey { return cached }
    let value =
      LocalDataCrypto.shared.decryptString(encryptedSenderPubkey, ownerPubkey: ownerPubkey)
    _senderPubkey = value
    return value ?? ""
  }

  @Transient private var _url: String??
  var url: String? {
    if let cached = _url { return cached }
    let value = LocalDataCrypto.shared.decryptString(encryptedURL, ownerPubkey: ownerPubkey)
    if value != nil || encryptedURL == nil {
      _url = .some(value)
    }
    return value
  }

  // Read mutable ciphertext before returning cached text so SwiftUI observes later edits.
  @Transient private var _note: String??
  var note: String? {
    let ciphertext = encryptedNote
    if let cached = _note { return cached }
    let value = LocalDataCrypto.shared.decryptString(ciphertext, ownerPubkey: ownerPubkey)
    if value != nil || ciphertext == nil {
      _note = .some(value)
    }
    return value
  }

  @Transient private var _thumbnailURL: String??
  var thumbnailURL: String? {
    let ciphertext = encryptedThumbnailURL
    if let cached = _thumbnailURL { return cached }
    let value = LocalDataCrypto.shared.decryptString(
      ciphertext, ownerPubkey: ownerPubkey)
    if value != nil || ciphertext == nil {
      _thumbnailURL = .some(value)
    }
    return value
  }

  @Transient private var _metadataTitle: String??
  var metadataTitle: String? {
    let ciphertext = encryptedMetadataTitle
    if let cached = _metadataTitle { return cached }
    let value = LocalDataCrypto.shared.decryptString(
      ciphertext, ownerPubkey: ownerPubkey)
    if value != nil || ciphertext == nil {
      _metadataTitle = .some(value)
    }
    return value
  }

  var publishedTransportEventIDs: [String] {
    Self.normalizedTransportEventIDs(fromStorage: publishedTransportEventIDsStorage)
  }

  var kind: SessionMessageKind? {
    SessionMessageKind(rawValue: kindRaw)
  }

  var linkType: LinkType {
    LinkType(rawValue: linkTypeRaw) ?? .generic
  }

  init(
    eventID: String,
    ownerPubkey: String,
    conversationID: String,
    rootID: String,
    kind: SessionMessageKind,
    senderPubkey: String,
    receiverPubkey: String? = nil,
    url: String?,
    note: String?,
    timestamp: Date,
    isArchived: Bool = false,
    readAt: Date? = nil,
    linkType: LinkType,
    thumbnailURL: String? = nil,
    metadataTitle: String? = nil,
    metadataPreviewVersion: Int? = nil,
    cachedMediaPath: String? = nil,
    cachedMediaSourceURL: String? = nil,
    publishedTransportEventIDs: [String] = []
  ) throws {
    let crypto = LocalDataCrypto.shared
    let normalizedSenderPubkey =
      NostrValueNormalizer.normalizedPubkeyHex(senderPubkey)
      ?? senderPubkey.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedReceiverPubkey =
      NostrValueNormalizer.normalizedPubkeyHex(receiverPubkey ?? ownerPubkey)
      ?? (receiverPubkey ?? ownerPubkey).trimmingCharacters(in: .whitespacesAndNewlines)
    self.storageID = Self.storageID(ownerPubkey: ownerPubkey, eventID: eventID)
    self.eventID = eventID
    self.ownerPubkey = ownerPubkey
    self.conversationID = conversationID
    self.rootID = rootID
    self.kindRaw = kind.rawValue
    self.senderPubkeyHash = crypto.digestHex(normalizedSenderPubkey)
    self.receiverPubkeyHash = crypto.digestHex(resolvedReceiverPubkey)
    self.encryptedSenderPubkey =
      try crypto.encryptString(normalizedSenderPubkey, ownerPubkey: ownerPubkey) ?? ""
    self.encryptedReceiverPubkey =
      try crypto.encryptString(resolvedReceiverPubkey, ownerPubkey: ownerPubkey) ?? ""
    self.encryptedURL = try crypto.encryptString(url, ownerPubkey: ownerPubkey)
    self.encryptedNote = try crypto.encryptString(note, ownerPubkey: ownerPubkey)
    self.timestamp = timestamp
    self.isArchived = isArchived
    self.readAt = readAt
    self.linkTypeRaw = linkType.rawValue
    self.encryptedThumbnailURL =
      try crypto.encryptString(thumbnailURL, ownerPubkey: ownerPubkey)
    self.encryptedMetadataTitle =
      try crypto.encryptString(metadataTitle, ownerPubkey: ownerPubkey)
    self.metadataPreviewVersion = metadataPreviewVersion
    self.cachedMediaPath = cachedMediaPath
    self.cachedMediaSourceURL = cachedMediaSourceURL
    self.publishedTransportEventIDsStorage =
      Self.transportEventIDStorageValue(from: publishedTransportEventIDs)
  }

  static func storageID(ownerPubkey: String, eventID: String) -> String {
    "\(ownerPubkey):\(eventID)"
  }

  func applyNoteRevision(ciphertext: String?, editedAt: Date?, eventID: String?) {
    encryptedNote = ciphertext
    noteEditedAt = editedAt
    noteEditEventID = eventID
    _note = nil
  }

  func setMetadata(
    title: String?,
    thumbnailURL: String?,
    previewVersion: Int? = nil
  ) throws {
    let previousEncryptedTitle = encryptedMetadataTitle
    let previousEncryptedThumbnailURL = encryptedThumbnailURL
    let previousPreviewVersion = metadataPreviewVersion
    do {
      encryptedMetadataTitle = try LocalDataCrypto.shared.encryptString(
        title, ownerPubkey: ownerPubkey)
      encryptedThumbnailURL = try LocalDataCrypto.shared.encryptString(
        thumbnailURL,
        ownerPubkey: ownerPubkey
      )
      metadataPreviewVersion = previewVersion
      _metadataTitle = nil
      _thumbnailURL = nil
    } catch {
      encryptedMetadataTitle = previousEncryptedTitle
      encryptedThumbnailURL = previousEncryptedThumbnailURL
      metadataPreviewVersion = previousPreviewVersion
      throw error
    }
  }

  func senderMatchesHash(_ precomputedHash: String) -> Bool {
    senderPubkeyHash == precomputedHash
  }

  @discardableResult
  func appendPublishedTransportEventIDs(_ eventIDs: [String]) -> Bool {
    let nextStorage = Self.transportEventIDStorageValue(from: publishedTransportEventIDs + eventIDs)
    guard nextStorage != publishedTransportEventIDsStorage else { return false }
    publishedTransportEventIDsStorage = nextStorage
    return true
  }

  private static func transportEventIDStorageValue(from eventIDs: [String]) -> String? {
    let normalized = NostrValueNormalizer.dedupedNormalizedEventIDs(eventIDs)
    return normalized.isEmpty ? nil : normalized.joined(separator: ",")
  }

  private static func normalizedTransportEventIDs(fromStorage storage: String?) -> [String] {
    guard let storage else { return [] }
    return NostrValueNormalizer.dedupedNormalizedEventIDs(storage.split(separator: ",").map(String.init))
  }
}

@Model
final class SessionEntity {
  @Attribute(.unique) var storageID: String
  #Index<SessionEntity>([\.ownerPubkey, \.updatedAt])

  var ownerPubkey: String
  var sessionID: String
  var encryptedName: String
  var createdByPubkeyHash: String
  var encryptedCreatedByPubkey: String
  var createdAt: Date
  var updatedAt: Date
  var isArchived: Bool
  var membershipStateUpdatedAt: Date?
  var membershipStateEventID: String?

  @Transient private var _name: String?
  var name: String {
    let ciphertext = encryptedName
    if let cached = _name { return cached }
    let value = LocalDataCrypto.shared.decryptString(ciphertext, ownerPubkey: ownerPubkey)
    _name = value
    return value ?? ""
  }

  @Transient private var _createdByPubkey: String?
  var createdByPubkey: String {
    if let cached = _createdByPubkey { return cached }
    let value =
      LocalDataCrypto.shared.decryptString(encryptedCreatedByPubkey, ownerPubkey: ownerPubkey)
    _createdByPubkey = value
    return value ?? ""
  }

  init(
    ownerPubkey: String,
    sessionID: String,
    name: String,
    createdByPubkey: String,
    createdAt: Date = .now,
    updatedAt: Date = .now,
    isArchived: Bool = false,
    membershipStateUpdatedAt: Date? = nil,
    membershipStateEventID: String? = nil
  ) throws {
    self.storageID = Self.storageID(ownerPubkey: ownerPubkey, sessionID: sessionID)
    self.ownerPubkey = ownerPubkey
    self.sessionID = sessionID
    self.encryptedName =
      try LocalDataCrypto.shared.encryptString(name, ownerPubkey: ownerPubkey) ?? ""
    self.createdByPubkeyHash = LocalDataCrypto.shared.digestHex(createdByPubkey)
    self.encryptedCreatedByPubkey =
      try LocalDataCrypto.shared.encryptString(createdByPubkey, ownerPubkey: ownerPubkey) ?? ""
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.isArchived = isArchived
    self.membershipStateUpdatedAt = membershipStateUpdatedAt
    self.membershipStateEventID = membershipStateEventID
  }

  static func storageID(ownerPubkey: String, sessionID: String) -> String {
    "\(ownerPubkey):\(sessionID)"
  }

  func updateName(_ name: String, updatedAt: Date) throws {
    let previousEncryptedName = encryptedName
    do {
      encryptedName = try LocalDataCrypto.shared.encryptString(name, ownerPubkey: ownerPubkey) ?? ""
      _name = nil
      self.updatedAt = updatedAt
    } catch {
      encryptedName = previousEncryptedName
      throw error
    }
  }
}
