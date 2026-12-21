import Foundation
import Security
import CryptoKit

/// Keychain-backed secrets. The vault key never leaves the login keychain, and
/// the integrity fingerprint lives there too — a process that can write your
/// files still cannot rewrite the Keychain without your login.
enum Keychain {
    /// Self-tests get their own items, so a test that resets the vault can
    /// never reach the real key or fingerprint -- and their own per run: an
    /// item made by an earlier build can't be read or deleted by this one,
    /// because Keychain access follows the code signature.
    private static var service: String {
        guard let run = ProcessInfo.processInfo.environment["INVOICEGEN_SELFTEST"], !run.isEmpty
        else { return "com.finecut.invoicegen" }
        return "com.finecut.invoicegen.selftest-" + run
    }

    /// Lets a self-test play out a Keychain that refuses or stalls. Ignored
    /// outside a self-test, so it can never affect the real items.
    struct SelfTestFault {
        var keyUnreadable = false
        var readDelay: TimeInterval = 0
        var fingerprintWriteFails = false
    }
    static var selfTestFault = SelfTestFault()
    private static var fault: SelfTestFault {
        service.contains(".selftest-") ? selfTestFault : SelfTestFault()
    }

    enum Item: String {
        case vaultKey = "payment-vault-key"
        case vaultFingerprint = "payment-vault-fingerprint"
        case publishToken = "publish-token"
    }

    /// The bearer token for the publishing endpoint. Not part of the payment
    /// vault: it protects a web endpoint, not the payment details, and mixing
    /// the two would mean a vault problem took publishing down with it.
    static func publishToken() -> String? {
        guard let data = read(.publishToken), let token = String(data: data, encoding: .utf8),
              !token.isEmpty else { return nil }
        return token
    }

    @discardableResult
    static func setPublishToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { delete(.publishToken); return true }
        delete(.publishToken)          // replace, don't merge
        return write(.publishToken, Data(trimmed.utf8))
    }

    static func read(_ item: Item) -> Data? {
        // UI check: the Keychain is never touched, so nothing prompts.
        guard !AppStore.isUICheck else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult
    static func write(_ item: Item, _ value: Data) -> Bool {
        // UI check: the Keychain is never touched, so nothing prompts.
        guard !AppStore.isUICheck else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        // Deliberately add-if-absent for the key: an update would overwrite
        // whatever is already there, and the thing already there may be the
        // only copy of the key that opens an existing vault. Replacing a key
        // is `deleteKey()` followed by a write, which only the explicit repair
        // path does.
        if item == .vaultKey, read(.vaultKey) != nil { return false }

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = value
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    static func delete(_ item: Item) {
        // UI check: the Keychain is never touched, so nothing prompts.
        guard !AppStore.isUICheck else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Removes this self-test run's own items when it exits, so test keys
    /// don't pile up in the login Keychain. Does nothing outside a self-test,
    /// so it can never reach the real items.
    static func clearSelfTestItems() {
        guard service.contains(".selftest-") else { return }
        for item in [Item.vaultKey, .vaultFingerprint, .publishToken] { delete(item) }
    }

    /// Where the vault key actually ended up.
    enum KeySource: Equatable {
        case keychain
        /// The login Keychain refused us — happens when the app is re-signed,
        /// since Keychain ACLs are tied to the signing identity. A 0600 key file
        /// beside the data keeps the vault working; it is weaker (anything
        /// running as you can read it) and the UI says so.
        case protectedFile
    }

    private(set) static var keySource: KeySource = .keychain

    private static var fallbackDirectory: URL {
        AppStore.defaultFileURL().deletingLastPathComponent()
    }

    private static func fallbackURL(_ item: Item) -> URL {
        fallbackDirectory.appendingPathComponent(".\(item.rawValue)")
    }

    private static func readFallback(_ item: Item) -> Data? {
        // UI check: the Keychain is never touched, so nothing prompts.
        guard !AppStore.isUICheck else { return nil }
        return try? Data(contentsOf: fallbackURL(item))
    }

    @discardableResult
    private static func writeFallback(_ item: Item, _ value: Data) -> Bool {
        // UI check: the Keychain is never touched, so nothing prompts.
        guard !AppStore.isUICheck else { return false }
        let url = fallbackURL(item)
        guard (try? value.write(to: url, options: .atomic)) != nil else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    /// The key that seals the payment vault. Read only — this never mints one.
    ///
    /// It used to: if the Keychain read failed, it generated a fresh key and
    /// stored it. That is the most destructive thing this file could do. A
    /// read can fail for reasons that have nothing to do with the key being
    /// absent — most often a rebuilt binary whose signature no longer matches
    /// the item's ACL — and minting a replacement in that moment orphans a
    /// vault that was perfectly fine, permanently. Returning nil instead
    /// yields "key unavailable", which is recoverable: nothing is destroyed
    /// and the next run under the right identity opens the vault again.
    static func vaultKey() -> SymmetricKey? {
        if fault.readDelay > 0 { Thread.sleep(forTimeInterval: fault.readDelay) }
        if fault.keyUnreadable { return nil }
        if let existing = read(.vaultKey), existing.count == 32 {
            keySource = .keychain
            return SymmetricKey(data: existing)
        }
        if let existing = readFallback(.vaultKey), existing.count == 32 {
            keySource = .protectedFile
            return SymmetricKey(data: existing)
        }
        return nil
    }

    /// Whether this Mac already holds a vault key at all — the question
    /// `vaultKey()` used to answer by creating one.
    static func hasVaultKey() -> Bool { vaultKey() != nil }

    /// Creates the key, and only for a Mac that doesn't have one. Callers must
    /// establish that there is no vault to orphan before asking.
    static func createVaultKey() -> SymmetricKey? {
        if let existing = vaultKey() { return existing }
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        if write(.vaultKey, raw) {
            keySource = .keychain
            return key
        }
        guard writeFallback(.vaultKey, raw) else { return nil }
        keySource = .protectedFile
        return key
    }

    /// Fingerprint storage follows wherever the key lives.
    static func readFingerprint() -> Data? {
        keySource == .keychain ? read(.vaultFingerprint) : readFallback(.vaultFingerprint)
    }

    @discardableResult
    static func writeFingerprint(_ value: Data) -> Bool {
        if fault.fingerprintWriteFails { return false }
        return keySource == .keychain
            ? write(.vaultFingerprint, value)
            : writeFallback(.vaultFingerprint, value)
    }

    static func deleteFingerprint() {
        delete(.vaultFingerprint)
        try? FileManager.default.removeItem(at: fallbackURL(.vaultFingerprint))
    }

    static func deleteKey() {
        delete(.vaultKey)
        try? FileManager.default.removeItem(at: fallbackURL(.vaultKey))
    }
}
