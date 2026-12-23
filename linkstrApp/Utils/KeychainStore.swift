import CryptoKit
import Foundation
import Security

enum KeychainStoreError: Error, LocalizedError {
  case saveFailed(OSStatus)
  case readFailed(OSStatus)
  case deleteFailed(OSStatus)
  case decodeFailed

  var errorDescription: String? {
    switch self {
    case .saveFailed: return "couldn't save account keys on this device."
    case .readFailed: return "couldn't load account keys from this device."
    case .deleteFailed: return "couldn't remove account keys from this device."
    case .decodeFailed: return "stored account keys are unreadable."
    }
  }
}

extension ProcessInfo {
  static let isTestHost = processInfo.environment["XCTestConfigurationFilePath"] != nil
}

final class KeychainStore {
  static let shared = KeychainStore(
    service: ProcessInfo.isTestHost ? "com.parmscript.linkstr.tests" : "com.parmscript.linkstr"
  )

  private let service: String
  private let trySynchronizable: Bool
  private let updateItem: (CFDictionary, CFDictionary) -> OSStatus
  private let addItem: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  private let copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  private let deleteItem: (CFDictionary) -> OSStatus
  private let migratoryAccessibility = kSecAttrAccessibleWhenUnlocked

  #if targetEnvironment(simulator)
    // Simulator builds can hit keychain entitlement availability issues.
    private let fallbackPrefix = "sim.keychain.fallback."
  #endif

  init(
    service: String,
    trySynchronizable: Bool = !ProcessInfo.isTestHost,
    updateItem: @escaping (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate,
    addItem: @escaping (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd,
    copyMatching: @escaping (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching,
    deleteItem: @escaping (CFDictionary) -> OSStatus = SecItemDelete
  ) {
    self.service = service
    self.trySynchronizable = trySynchronizable
    self.updateItem = updateItem
    self.addItem = addItem
    self.copyMatching = copyMatching
    self.deleteItem = deleteItem
  }

  func set(_ value: String, for key: String) throws {
    if trySynchronizable {
      let syncStatus = save(value, for: key, synchronizable: true)
      if syncStatus == errSecSuccess {
        _ = deleteItem(query(for: key, synchronizable: kCFBooleanFalse) as CFDictionary)
        clearFallback(for: key)
        return
      }
      if !Self.isSynchronizableUnavailable(syncStatus) {
        if setFallbackIfRecoverable(syncStatus, value: value, for: key) { return }
        throw KeychainStoreError.saveFailed(syncStatus)
      }
    }

    let localStatus = save(value, for: key, synchronizable: false)
    if localStatus == errSecSuccess {
      clearFallback(for: key)
      return
    }
    if setFallbackIfRecoverable(localStatus, value: value, for: key) { return }
    throw KeychainStoreError.saveFailed(localStatus)
  }

  private func save(_ value: String, for key: String, synchronizable: Bool) -> OSStatus {
    let updateStatus = update(value, for: key, synchronizable: synchronizable)
    if updateStatus != errSecItemNotFound {
      return updateStatus
    }
    let addStatus = add(Data(value.utf8), for: key, synchronizable: synchronizable)
    if addStatus == errSecDuplicateItem {
      return update(value, for: key, synchronizable: synchronizable)
    }
    return addStatus
  }

  private func update(_ value: String, for key: String, synchronizable: Bool) -> OSStatus {
    updateItem(
      query(for: key, synchronizable: synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as CFDictionary,
      [
        kSecValueData as String: Data(value.utf8),
        kSecAttrAccessible as String: migratoryAccessibility
      ] as CFDictionary
    )
  }

  // A competing writer's key must be reused, never overwritten by a new random key.
  func insert(_ value: String, for key: String) throws -> Bool {
    let data = Data(value.utf8)

    // Prefer synchronizable storage so iCloud Keychain + device migration can carry keychain
    // identity/local-data keys across phones when iCloud Keychain is available.
    if trySynchronizable {
      let syncStatus = add(data, for: key, synchronizable: true)
      if syncStatus == errSecSuccess {
        clearFallback(for: key)
        return true
      }
      if syncStatus == errSecDuplicateItem { return false }
      if !Self.isSynchronizableUnavailable(syncStatus) {
        if setFallbackIfRecoverable(syncStatus, value: value, for: key) { return true }
        throw KeychainStoreError.saveFailed(syncStatus)
      }
    }

    // Fallback keeps sign-in available when synchronizable keychain is unavailable on device.
    let localStatus = add(data, for: key, synchronizable: false)
    if localStatus == errSecSuccess {
      clearFallback(for: key)
      return true
    }
    if localStatus == errSecDuplicateItem { return false }

    if setFallbackIfRecoverable(localStatus, value: value, for: key) {
      return true
    }

    throw KeychainStoreError.saveFailed(localStatus)
  }

  func get(_ key: String) throws -> String? {
    if trySynchronizable {
      do {
        if let value = try readValue(for: key, synchronizable: kCFBooleanTrue) { return value }
      } catch KeychainStoreError.readFailed(let status) where Self.isSynchronizableUnavailable(status) {
        // Fall through to non-synchronizable local storage when iCloud Keychain is unavailable.
      }
    }
    if let value = try readValue(for: key, synchronizable: kCFBooleanFalse) { return value }
    return fallbackValue(for: key)
  }

  func delete(_ key: String, includeSynchronizable: Bool = true) throws {
    var errors: [OSStatus] = []
    if includeSynchronizable, trySynchronizable {
      let syncStatus = deleteItem(query(for: key, synchronizable: kCFBooleanTrue) as CFDictionary)
      if syncStatus != errSecSuccess, syncStatus != errSecItemNotFound,
        !Self.isSynchronizableUnavailable(syncStatus)
      {
        errors.append(syncStatus)
      }
    }

    let localStatus = deleteItem(query(for: key, synchronizable: kCFBooleanFalse) as CFDictionary)
    if localStatus != errSecSuccess, localStatus != errSecItemNotFound {
      errors.append(localStatus)
    }

    guard let firstError = errors.first else {
      clearFallback(for: key)
      return
    }
    if deleteFallbackIfRecoverable(errors, for: key) { return }
    throw KeychainStoreError.deleteFailed(firstError)
  }

  private static func isSynchronizableUnavailable(_ status: OSStatus) -> Bool {
    status == errSecNotAvailable || status == errSecUnimplemented || status == errSecMissingEntitlement
  }

  private func add(_ data: Data, for key: String, synchronizable: Bool) -> OSStatus {
    var addQuery = query(for: key, synchronizable: synchronizable ? kCFBooleanTrue : kCFBooleanFalse)
    addQuery[kSecValueData as String] = data
    addQuery[kSecAttrAccessible as String] = migratoryAccessibility
    return addItem(addQuery as CFDictionary, nil)
  }

  private func readValue(for key: String, synchronizable: CFBoolean) throws -> String? {
    var readQuery = query(for: key, synchronizable: synchronizable)
    readQuery[kSecReturnData as String] = true
    readQuery[kSecMatchLimit as String] = kSecMatchLimitOne

    var result: AnyObject?
    let status = copyMatching(readQuery as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    if status != errSecSuccess {
      if let recovered = recoverReadStatus(status, for: key) { return recovered }
      throw KeychainStoreError.readFailed(status)
    }

    guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
      throw KeychainStoreError.decodeFailed
    }
    return value
  }

  private func query(for key: String, synchronizable: CFBoolean) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
      kSecAttrSynchronizable as String: synchronizable
    ]
  }

  #if targetEnvironment(simulator)
    private func setFallbackIfRecoverable(_ status: OSStatus, value: String, for key: String) -> Bool {
      guard isSimulatorRecoverableStatus(status) else { return false }
      UserDefaults.standard.set(value, forKey: fallbackKey(for: key))
      return true
    }

    private func recoverReadStatus(_ status: OSStatus, for key: String) -> String?? {
      isSimulatorRecoverableStatus(status) ? .some(fallbackValue(for: key)) : nil
    }

    private func fallbackValue(for key: String) -> String? {
      UserDefaults.standard.string(forKey: fallbackKey(for: key))
    }

    private func deleteFallbackIfRecoverable(_ errors: [OSStatus], for key: String) -> Bool {
      guard errors.allSatisfy(isSimulatorRecoverableStatus) else { return false }
      clearFallback(for: key)
      return true
    }

    private func clearFallback(for key: String) {
      UserDefaults.standard.removeObject(forKey: fallbackKey(for: key))
    }

    private func fallbackKey(for key: String) -> String { "\(fallbackPrefix)\(service).\(key)" }

    private func isSimulatorRecoverableStatus(_ status: OSStatus) -> Bool {
      status == errSecMissingEntitlement || status == errSecNotAvailable || status == errSecInteractionNotAllowed
    }
  #else
    private func setFallbackIfRecoverable(_ status: OSStatus, value: String, for key: String) -> Bool { false }
    private func recoverReadStatus(_ status: OSStatus, for key: String) -> String?? { nil }
    private func fallbackValue(for key: String) -> String? { nil }
    private func deleteFallbackIfRecoverable(_ errors: [OSStatus], for key: String) -> Bool { false }
    private func clearFallback(for key: String) {}
  #endif
}

enum LocalDataCryptoError: Error, LocalizedError {
  case missingKey
  case invalidKeyMaterial
  case invalidCiphertext
  case decryptionFailed

  var errorDescription: String? {
    switch self {
    case .missingKey:
      return "this account's encryption key is unavailable. restore its keychain data and try again."
    case .invalidKeyMaterial: return "stored encryption key is invalid."
    case .invalidCiphertext: return "stored encrypted data is invalid."
    case .decryptionFailed: return "couldn't decrypt local data for this account."
    }
  }
}

final class LocalDataCrypto {
  static let shared = LocalDataCrypto()

  private let keychain: KeychainStore
  private let keyPrefix = "local_data_key."
  private var symmetricKeyCache: [String: SymmetricKey] = [:]
  private var existingKeyOwners: Set<String> = []
  private let symmetricKeyCacheLock = NSLock()

  init(keychain: KeychainStore = .shared) {
    self.keychain = keychain
  }

  func preserveExistingKey(ownerPubkey: String) {
    symmetricKeyCacheLock.withLock { _ = existingKeyOwners.insert(ownerPubkey) }
  }

  func prepareFreshKeyForMissingKeyRestore(ownerPubkey: String) throws -> Bool {
    try symmetricKeyCacheLock.withLock {
      if symmetricKeyCache[ownerPubkey] != nil { return false }
      let name = keyName(for: ownerPubkey)
      if try keychain.get(name) != nil { return false }
      let key = SymmetricKey(size: .bits256)
      let encoded = key.withUnsafeBytes { Data($0) }.base64EncodedString()
      guard try keychain.insert(encoded, for: name) else { return false }
      symmetricKeyCache[ownerPubkey] = key
      existingKeyOwners.insert(ownerPubkey)
      return true
    }
  }

  func rollbackFreshKey(ownerPubkey: String, createdFreshKey: Bool) {
    symmetricKeyCacheLock.withLock {
      symmetricKeyCache.removeValue(forKey: ownerPubkey)
      if createdFreshKey {
        try? keychain.delete(keyName(for: ownerPubkey), includeSynchronizable: true)
      }
      existingKeyOwners.insert(ownerPubkey)
    }
  }

  func requireExistingKey(ownerPubkey: String) throws {
    preserveExistingKey(ownerPubkey: ownerPubkey)
    _ = try symmetricKey(for: ownerPubkey, allowCreation: false)
  }

  func encryptString(_ plaintext: String?, ownerPubkey: String) throws -> String? {
    let key = try symmetricKey(for: ownerPubkey, allowCreation: true)
    guard let plaintext else { return nil }
    guard let combined = try AES.GCM.seal(Data(plaintext.utf8), using: key).combined else {
      throw LocalDataCryptoError.invalidCiphertext
    }
    return combined.base64EncodedString()
  }

  func decryptString(_ ciphertext: String?, ownerPubkey: String) -> String? {
    try? decryptStringStrict(ciphertext, ownerPubkey: ownerPubkey)
  }

  func decryptStringStrict(_ ciphertext: String?, ownerPubkey: String) throws -> String? {
    guard let ciphertext, !ciphertext.isEmpty else { return nil }
    preserveExistingKey(ownerPubkey: ownerPubkey)
    let key = try symmetricKey(for: ownerPubkey, allowCreation: false)
    guard let combined = Data(base64Encoded: ciphertext) else { throw LocalDataCryptoError.invalidCiphertext }
    let plaintext = try AES.GCM.open(try AES.GCM.SealedBox(combined: combined), using: key)
    guard let value = String(data: plaintext, encoding: .utf8) else { throw LocalDataCryptoError.decryptionFailed }
    return value
  }

  func clearKey(ownerPubkey: String, includeSynchronizable: Bool = true) throws {
    try symmetricKeyCacheLock.withLock {
      try keychain.delete(keyName(for: ownerPubkey), includeSynchronizable: includeSynchronizable)
      symmetricKeyCache.removeValue(forKey: ownerPubkey)
      existingKeyOwners.remove(ownerPubkey)
    }
  }

  func digestHex(_ value: String) -> String {
    let digest = SHA256.hash(data: Data(value.utf8))
    let hexChars: [UInt8] = Array("0123456789abcdef".utf8)
    var bytes = [UInt8]()
    bytes.reserveCapacity(64)
    for byte in digest {
      bytes.append(hexChars[Int(byte >> 4)])
      bytes.append(hexChars[Int(byte & 0x0F)])
    }
    return String(bytes: bytes, encoding: .ascii)!
  }

  private func symmetricKey(for ownerPubkey: String, allowCreation: Bool) throws -> SymmetricKey {
    try symmetricKeyCacheLock.withLock {
      if let cached = symmetricKeyCache[ownerPubkey] { return cached }

      let keyName = keyName(for: ownerPubkey)
      var encodedKey = try keychain.get(keyName)
      if encodedKey == nil {
        guard allowCreation, !existingKeyOwners.contains(ownerPubkey) else {
          throw LocalDataCryptoError.missingKey
        }
        let key = SymmetricKey(size: .bits256)
        let newValue = key.withUnsafeBytes { Data($0) }.base64EncodedString()
        encodedKey = try keychain.insert(newValue, for: keyName) ? newValue : try keychain.get(keyName)
      }
      guard let encodedKey else { throw LocalDataCryptoError.missingKey }
      guard let data = Data(base64Encoded: encodedKey), data.count == 32 else {
        throw LocalDataCryptoError.invalidKeyMaterial
      }
      let key = SymmetricKey(data: data)
      symmetricKeyCache[ownerPubkey] = key
      existingKeyOwners.insert(ownerPubkey)
      return key
    }
  }

  private func keyName(for ownerPubkey: String) -> String { "\(keyPrefix)\(ownerPubkey)" }
}
