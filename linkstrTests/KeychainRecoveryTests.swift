import CryptoKit
import Security
import XCTest

@testable import linkstr

@MainActor
final class KeychainRecoveryTests: AppSessionTestCase {
  func testFailedUpdatePreservesPreviousKeychainValue() throws {
    let service = "linkstrTests.\(UUID().uuidString)"
    let keychain = KeychainStore(service: service)
    defer { try? keychain.delete("key") }
    try keychain.set("original", for: "key")

    let failing = KeychainStore(
      service: service,
      updateItem: { _, _ in errSecParam },
      addItem: { _, _ in
        XCTFail("An update failure must not fall through to an insertion.")
        return errSecSuccess
      }
    )
    XCTAssertThrowsError(try failing.set("replacement", for: "key"))
    XCTAssertEqual(try keychain.get("key"), "original")
    try keychain.set("replacement", for: "key")
    XCTAssertEqual(try keychain.get("key"), "replacement")
  }

  func testSetRetriesUpdateWhenAnotherWriterInsertsFirst() throws {
    var updates = 0
    var additions = 0
    let keychain = KeychainStore(
      service: "linkstrTests.\(UUID().uuidString)",
      updateItem: { _, attributes in
        updates += 1
        XCTAssertEqual((attributes as NSDictionary)[kSecValueData] as? Data, Data("value".utf8))
        return updates == 1 ? errSecItemNotFound : errSecSuccess
      },
      addItem: { _, _ in
        additions += 1
        return errSecDuplicateItem
      }
    )
    try keychain.set("value", for: "key")
    XCTAssertEqual(updates, 2)
    XCTAssertEqual(additions, 1)
  }

  func testMissingKeyDoesNotReplaceLegacyEncryptionAndCanRecover() throws {
    let keychain = KeychainStore(service: "linkstrTests.\(UUID().uuidString)")
    let owner = UUID().uuidString
    let keyName = "local_data_key.\(owner)"
    defer { try? keychain.delete(keyName) }
    let keyData = Data(repeating: 42, count: 32)
    let key = SymmetricKey(data: keyData)
    let encrypted = try XCTUnwrap(AES.GCM.seal(Data("original alias".utf8), using: key).combined)
      .base64EncodedString()
    let crypto = LocalDataCrypto(keychain: keychain)

    XCTAssertNil(crypto.decryptString(encrypted, ownerPubkey: owner))
    XCTAssertNil(try keychain.get(keyName))
    XCTAssertThrowsError(try crypto.encryptString("new alias", ownerPubkey: owner))
    XCTAssertThrowsError(try crypto.encryptString(nil, ownerPubkey: owner))
    XCTAssertNil(try keychain.get(keyName))

    try keychain.set(keyData.base64EncodedString(), for: keyName)
    XCTAssertEqual(crypto.decryptString(encrypted, ownerPubkey: owner), "original alias")
    let newEncrypted = try XCTUnwrap(crypto.encryptString("new alias", ownerPubkey: owner))
    let sealed = try AES.GCM.SealedBox(combined: XCTUnwrap(Data(base64Encoded: newEncrypted)))
    XCTAssertEqual(try AES.GCM.open(sealed, using: key), Data("new alias".utf8))
    XCTAssertEqual(try keychain.get(keyName), keyData.base64EncodedString())
  }

  func testFreshStorageCreatesOneReusableKey() throws {
    let keychain = KeychainStore(service: "linkstrTests.\(UUID().uuidString)")
    let owner = UUID().uuidString
    let keyName = "local_data_key.\(owner)"
    defer { try? keychain.delete(keyName) }
    let first = LocalDataCrypto(keychain: keychain)
    XCTAssertNil(first.decryptString(nil, ownerPubkey: owner))
    XCTAssertNil(try keychain.get(keyName))
    let encrypted = try first.encryptString("alias", ownerPubkey: owner)
    let originalKey = try XCTUnwrap(keychain.get(keyName))
    let reloaded = LocalDataCrypto(keychain: keychain)
    XCTAssertEqual(reloaded.decryptString(encrypted, ownerPubkey: owner), "alias")
    _ = try reloaded.encryptString("another alias", ownerPubkey: owner)
    XCTAssertEqual(try keychain.get(keyName), originalKey)
  }

  func testEncryptionReusesCompetingWritersKey() throws {
    let service = "linkstrTests.\(UUID().uuidString)"
    let keychain = KeychainStore(service: service)
    let owner = UUID().uuidString
    let keyName = "local_data_key.\(owner)"
    defer { try? keychain.delete(keyName) }
    let winningKey = Data(repeating: 7, count: 32)
    let racingKeychain = KeychainStore(
      service: service,
      addItem: { _, _ in
        do {
          try keychain.set(winningKey.base64EncodedString(), for: keyName)
        } catch {
          XCTFail("Could not seed the competing key: \(error)")
        }
        return errSecDuplicateItem
      })
    let crypto = LocalDataCrypto(keychain: racingKeychain)
    let encrypted = try XCTUnwrap(crypto.encryptString("alias", ownerPubkey: owner))
    let sealed = try AES.GCM.SealedBox(combined: XCTUnwrap(Data(base64Encoded: encrypted)))
    XCTAssertEqual(
      try AES.GCM.open(sealed, using: SymmetricKey(data: winningKey)), Data("alias".utf8))
    XCTAssertEqual(try keychain.get(keyName), winningKey.base64EncodedString())
  }

  func testRestoredAccountBlocksWritesBeforeReadingAndRetriesAliasDecryption() throws {
    let (session, container) = try makeSession()
    let identity = try TestKeyMaterialFactory.makeKeypair()
    let owner = identity.publicKey.hex
    let keyName = "local_data_key.\(owner)"
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    let contact = try ContactEntity(ownerPubkey: owner, targetPubkey: owner, alias: "Heather")
    container.mainContext.insert(contact)
    try container.mainContext.save()
    let ciphertext = contact.encryptedAlias
    let originalKey = try XCTUnwrap(KeychainStore.shared.get(keyName))
    try LocalDataCrypto.shared.clearKey(ownerPubkey: owner)

    session.importNsec(identity.privateKey.nsec)
    XCTAssertThrowsError(try contact.updateAlias("different alias"))
    XCTAssertThrowsError(try contact.updateAlias(nil))
    XCTAssertEqual(contact.encryptedAlias, ciphertext)
    XCTAssertNil(try KeychainStore.shared.get(keyName))
    XCTAssertNil(contact.localAlias)

    try KeychainStore.shared.set(originalKey, for: keyName)
    XCTAssertEqual(contact.localAlias, "Heather")
    XCTAssertEqual(contact.encryptedAlias, ciphertext)
  }

  func testRestoredPostsWithoutContactsRetainCiphertextAndRetryDecryption() throws {
    let (session, container) = try makeSession()
    let identity = try TestKeyMaterialFactory.makeKeypair()
    let owner = identity.publicKey.hex
    let keyName = "local_data_key.\(owner)"
    defer { try? LocalDataCrypto.shared.clearKey(ownerPubkey: owner) }
    let post = try SessionMessageEntity(
      eventID: "post", ownerPubkey: owner, conversationID: "session", rootID: "post",
      kind: .root, senderPubkey: owner, url: "https://example.com", note: "saved note",
      timestamp: .now, linkType: .generic, thumbnailURL: "https://example.com/image.jpg",
      metadataTitle: "saved title"
    )
    container.mainContext.insert(post)
    try container.mainContext.save()
    let originalTitle = post.encryptedMetadataTitle
    let originalKey = try XCTUnwrap(KeychainStore.shared.get(keyName))
    try LocalDataCrypto.shared.clearKey(ownerPubkey: owner)

    session.importNsec(identity.privateKey.nsec)
    XCTAssertThrowsError(try post.setMetadata(title: nil, thumbnailURL: nil))
    XCTAssertEqual(post.encryptedMetadataTitle, originalTitle)
    XCTAssertNil(try KeychainStore.shared.get(keyName))
    XCTAssertEqual(post.senderPubkey, "")
    XCTAssertNil(post.url)
    XCTAssertNil(post.note)
    XCTAssertNil(post.thumbnailURL)
    XCTAssertNil(post.metadataTitle)

    try KeychainStore.shared.set(originalKey, for: keyName)
    XCTAssertEqual(post.senderPubkey, owner)
    XCTAssertEqual(post.url, "https://example.com")
    XCTAssertEqual(post.note, "saved note")
    XCTAssertEqual(post.thumbnailURL, "https://example.com/image.jpg")
    XCTAssertEqual(post.metadataTitle, "saved title")
    XCTAssertEqual(post.encryptedMetadataTitle, originalTitle)
  }

  func testSynchronizableKeychainPrefersSyncedUpgradesLocalAndScopesDeletion() throws {
    let harness = InMemoryKeychainHarness()
    let keychain = harness.makeStore()
    let local = InMemoryKeychainHarness.EntryKey(account: "k", synchronizable: false)
    let synced = InMemoryKeychainHarness.EntryKey(account: "k", synchronizable: true)

    // Dual-entry reads deterministically prefer the synchronizable copy.
    harness.entries[local] = Data("local".utf8)
    harness.entries[synced] = Data("synced".utf8)
    XCTAssertEqual(try keychain.get("k"), "synced")

    // Local-only delete preserves the iCloud-synced copy while removing the local duplicate.
    try keychain.delete("k", includeSynchronizable: false)
    XCTAssertNil(harness.entries[local])
    XCTAssertEqual(try keychain.get("k"), "synced")

    // Writing over a local-only key upgrades it to synchronizable and removes the local copy.
    harness.entries = [local: Data("old-local".utf8)]
    try keychain.set("upgraded", for: "k")
    XCTAssertNil(harness.entries[local])
    XCTAssertEqual(harness.entries[synced], Data("upgraded".utf8))

    // Full delete surfaces a synced-delete failure even if local delete succeeds.
    harness.entries[local] = Data("shadow".utf8)
    harness.failSyncedDeleteWith = errSecParam
    XCTAssertThrowsError(try keychain.delete("k", includeSynchronizable: true))
    XCTAssertEqual(harness.entries[synced], Data("upgraded".utf8))

    // LocalDataCrypto.clearKey(..., includeSynchronizable: false) keeps the synced encryption key.
    harness.failSyncedDeleteWith = nil
    let owner = UUID().uuidString
    let syncedKey = InMemoryKeychainHarness.EntryKey(
      account: "local_data_key.\(owner)", synchronizable: true
    )
    let crypto = LocalDataCrypto(keychain: keychain)
    _ = try crypto.encryptString("secret", ownerPubkey: owner)
    XCTAssertNotNil(harness.entries[syncedKey])
    try crypto.clearKey(ownerPubkey: owner, includeSynchronizable: false)
    XCTAssertNotNil(harness.entries[syncedKey])
    try crypto.clearKey(ownerPubkey: owner, includeSynchronizable: true)
    XCTAssertNil(harness.entries[syncedKey])
  }

  func testMissingKeyRestoreRollbackPreservesExistingSyncedKeyAndEvictsFreshKey() throws {
    let harness = InMemoryKeychainHarness()
    let keychain = harness.makeStore()
    let crypto = LocalDataCrypto(keychain: keychain)
    let existingOwner = UUID().uuidString
    let existingKey = InMemoryKeychainHarness.EntryKey(
      account: "local_data_key.\(existingOwner)", synchronizable: true
    )
    let rawKey = Data(repeating: 9, count: 32).base64EncodedString()
    harness.entries[existingKey] = Data(rawKey.utf8)

    XCTAssertFalse(try crypto.prepareFreshKeyForMissingKeyRestore(ownerPubkey: existingOwner))
    crypto.rollbackFreshKey(ownerPubkey: existingOwner, createdFreshKey: false)
    XCTAssertEqual(harness.entries[existingKey], Data(rawKey.utf8))

    let freshOwner = UUID().uuidString
    let freshKey = InMemoryKeychainHarness.EntryKey(
      account: "local_data_key.\(freshOwner)", synchronizable: true
    )
    XCTAssertTrue(try crypto.prepareFreshKeyForMissingKeyRestore(ownerPubkey: freshOwner))
    XCTAssertNotNil(harness.entries[freshKey])
    crypto.rollbackFreshKey(ownerPubkey: freshOwner, createdFreshKey: true)
    XCTAssertNil(harness.entries[freshKey])
    XCTAssertThrowsError(try crypto.encryptString("blocked", ownerPubkey: freshOwner))

    #if targetEnvironment(simulator)
      let unentitled = KeychainStore(
        service: "linkstrTests.\(UUID().uuidString)",
        trySynchronizable: false,
        copyMatching: { _, _ in errSecMissingEntitlement }
      )
      XCTAssertNil(try unentitled.get("missing"))
    #endif
  }
}

private final class InMemoryKeychainHarness {
  struct EntryKey: Hashable {
    let account: String
    let synchronizable: Bool
  }

  var entries: [EntryKey: Data] = [:]
  var failSyncedDeleteWith: OSStatus?

  private func entryKey(from query: CFDictionary) -> EntryKey {
    let dict = query as NSDictionary
    return EntryKey(
      account: dict[kSecAttrAccount] as? String ?? "",
      synchronizable: (dict[kSecAttrSynchronizable] as? Bool) == true
    )
  }

  func makeStore() -> KeychainStore {
    KeychainStore(
      service: "linkstrTests.\(UUID().uuidString)",
      trySynchronizable: true,
      updateItem: { [self] query, attributes in
        let key = entryKey(from: query)
        guard entries[key] != nil else { return errSecItemNotFound }
        entries[key] = (attributes as NSDictionary)[kSecValueData] as? Data
        return errSecSuccess
      },
      addItem: { [self] query, _ in
        let key = entryKey(from: query)
        if entries[key] != nil { return errSecDuplicateItem }
        entries[key] = (query as NSDictionary)[kSecValueData] as? Data
        return errSecSuccess
      },
      copyMatching: { [self] query, result in
        guard let data = entries[entryKey(from: query)] else { return errSecItemNotFound }
        result?.pointee = data as CFData
        return errSecSuccess
      },
      deleteItem: { [self] query in
        let key = entryKey(from: query)
        if key.synchronizable, let status = failSyncedDeleteWith { return status }
        return entries.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess
      }
    )
  }
}
