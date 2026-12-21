import Foundation
import CryptoKit

/// Payment details are the one part of an invoice worth attacking: change a
/// routing number and the money goes elsewhere. So they never touch data.json.
/// They live in `vault.dat`, sealed with AES-GCM under a key held in the login
/// Keychain, and a fingerprint of the plaintext is kept in the Keychain too.
///
/// - Editing the ciphertext breaks the GCM tag → detected.
/// - Swapping in an older, genuine vault file → fingerprint mismatch → detected.
/// - Deleting the vault → detected (fingerprint exists, contents don't).
///
/// In every one of those cases the app refuses to put payment details on an
/// invoice and says so, rather than quietly printing someone else's account.
struct VaultContents: Codable, Equatable {
    var businessMethods: [PaymentMethod] = []
    var invoiceMethods: [String: [PaymentMethod]] = [:]
    var templateMethods: [String: [PaymentMethod]] = [:]
    var changeLog: [VaultChange] = []
    /// The verification passphrase: a secret, so it sits beside the payment
    /// details rather than in data.json.
    var verificationPassphrase: String = ""

    var isEmpty: Bool {
        businessMethods.isEmpty && invoiceMethods.isEmpty && templateMethods.isEmpty
            && verificationPassphrase.isEmpty
    }

    /// These details, with every gap filled from `other`. Whatever is already
    /// here wins, record by record.
    func filled(from other: VaultContents) -> VaultContents {
        var result = self
        if result.businessMethods.isEmpty { result.businessMethods = other.businessMethods }
        if result.verificationPassphrase.isEmpty { result.verificationPassphrase = other.verificationPassphrase }
        result.invoiceMethods.merge(other.invoiceMethods) { mine, _ in mine }
        result.templateMethods.merge(other.templateMethods) { mine, _ in mine }
        return result
    }

    /// These details minus every record `other` holds identically.
    func removing(sameAs other: VaultContents) -> VaultContents {
        var result = self
        if businessMethods == other.businessMethods { result.businessMethods = [] }
        if verificationPassphrase == other.verificationPassphrase { result.verificationPassphrase = "" }
        result.invoiceMethods = invoiceMethods.filter { other.invoiceMethods[$0.key] != $0.value }
        result.templateMethods = templateMethods.filter { other.templateMethods[$0.key] != $0.value }
        return result
    }

    /// Same payment details, whatever their audit trails say.
    func sameDetails(as other: VaultContents) -> Bool {
        businessMethods == other.businessMethods && invoiceMethods == other.invoiceMethods
            && templateMethods == other.templateMethods
            && verificationPassphrase == other.verificationPassphrase
    }

    enum CodingKeys: String, CodingKey {
        case businessMethods, invoiceMethods, templateMethods, changeLog, verificationPassphrase
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        businessMethods = try c.decodeIfPresent([PaymentMethod].self, forKey: .businessMethods) ?? []
        invoiceMethods = try c.decodeIfPresent([String: [PaymentMethod]].self, forKey: .invoiceMethods) ?? [:]
        templateMethods = try c.decodeIfPresent([String: [PaymentMethod]].self, forKey: .templateMethods) ?? [:]
        changeLog = try c.decodeIfPresent([VaultChange].self, forKey: .changeLog) ?? []
        verificationPassphrase = try c.decodeIfPresent(String.self, forKey: .verificationPassphrase) ?? ""
    }
}

struct VaultChange: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var date: Date = Date()
    var summary: String = ""
}

enum VaultStatus: Equatable {
    /// Decrypted and verified.
    case verified
    /// No vault yet — nothing has been saved.
    case empty
    /// Ciphertext or fingerprint did not check out.
    case tampered(String)
    /// The Keychain key is unavailable (denied, or a different login).
    case keyUnavailable
    /// Not opened yet, or never: a UI-check copy runs with the vault off.
    case notOpened

    var isTrouble: Bool {
        switch self {
        case .verified, .empty, .notOpened: return false
        case .tampered, .keyUnavailable: return true
        }
    }

    var message: String {
        switch self {
        case .verified: return "Payment details are encrypted and verified."
        case .empty: return "No payment details saved yet."
        case .tampered(let detail): return detail
        case .keyUnavailable:
            return "The encryption key in your Keychain isn't available, so payment details can't be read."
        case .notOpened:
            return "UI check: the vault and Keychain are switched off, and nothing is saved."
        }
    }
}

/// What to do with payment details once the vault has been opened. The whole
/// policy is here, in one pure function, so every state can be tested.
///
/// | status         | used on invoices | details found in data.json          |
/// |----------------|------------------|-------------------------------------|
/// | verified       | the vault's      | set aside, never used, never sealed |
/// | empty          | data.json's      | sealed into a new vault             |
/// | keyUnavailable | data.json's      | used, shown as unverified           |
/// | tampered       | none             | set aside                           |
struct VaultResolution: Equatable {
    var use = VaultContents()
    var setAside = VaultContents()
    /// data.json's details have to be moved into a new vault.
    var adopt = false

    static func resolve(status: VaultStatus, vault: VaultContents,
                        plaintext: VaultContents) -> VaultResolution {
        switch status {
        case .verified:
            return VaultResolution(use: vault, setAside: plaintext.removing(sameAs: vault))
        case .empty:
            return VaultResolution(use: plaintext, adopt: !plaintext.isEmpty)
        case .keyUnavailable, .notOpened:
            return VaultResolution(use: plaintext)
        case .tampered:
            return VaultResolution(setAside: plaintext)
        }
    }
}

final class PaymentVault {
    static let shared = PaymentVault()

    /// Starts, and goes back to while opening, as the one state that is neither
    /// trouble nor saveable: nothing may be written over a vault mid-read.
    private(set) var status: VaultStatus = .notOpened
    private var lastSaved: VaultContents?
    /// Held from a successful open, so a Keychain that stops answering halfway
    /// through a session can't turn a verified vault into an unsaveable one.
    private var key: SymmetricKey?

    private var fileURL: URL {
        AppStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("vault.dat")
    }

    // MARK: - Load

    /// `trusting` accepts a file whose fingerprint doesn't match. Only ever
    /// passed from an explicit user action after a warning, and the file still
    /// has to decrypt.
    func load(trusting: Bool = false) -> VaultContents {
        status = .notOpened
        lastSaved = nil
        key = nil
        let sealed = try? Data(contentsOf: fileURL)
        let fileExists = sealed != nil || FileManager.default.fileExists(atPath: fileURL.path)
        let key = Keychain.vaultKey()
        let storedFingerprint = Keychain.readFingerprint()

        guard fileExists else {
            // No key and no file is a Mac that has never saved any details, not
            // a key gone missing.
            status = storedFingerprint == nil
                ? .empty
                : .tampered("The encrypted payment file is missing, but this Mac has a record of it.")
            return VaultContents()
        }
        guard let key else {
            status = .keyUnavailable
            return VaultContents()
        }
        guard let sealed, let box = try? AES.GCM.SealedBox(combined: sealed),
              let plaintext = try? AES.GCM.open(box, using: key) else {
            status = .tampered("The encrypted payment file failed its integrity check — it was modified or corrupted.")
            return VaultContents()
        }

        let fingerprint = Data(SHA256.hash(data: plaintext))
        if !trusting, let storedFingerprint, storedFingerprint != fingerprint {
            status = .tampered("The payment file doesn't match this Mac's record — an older or substituted copy was put in its place.")
            return VaultContents()
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let contents = try? decoder.decode(VaultContents.self, from: plaintext) else {
            status = .tampered("The payment file could not be read.")
            return VaultContents()
        }

        if storedFingerprint != fingerprint { Keychain.writeFingerprint(fingerprint) }
        self.key = key
        status = .verified
        lastSaved = contents
        return contents
    }

    // MARK: - Save

    /// Writes only over a vault this session has opened and verified, or where
    /// there is no vault at all. A vault that was never read -- tampered, or
    /// its key unavailable at launch -- is refused for the whole session, even
    /// if the key comes back: what is in memory then never came from it.
    @discardableResult
    func save(_ contents: VaultContents) -> Bool {
        let previousFile = try? Data(contentsOf: fileURL)
        let fileExists = previousFile != nil || FileManager.default.fileExists(atPath: fileURL.path)

        switch status {
        case .tampered, .keyUnavailable, .notOpened:
            return false
        case .verified:
            // Nothing changed: leave the file and its fingerprint alone, rather
            // than reopening the window in which a crash could part them.
            if fileExists, let lastSaved, contents.sameDetails(as: lastSaved) { return true }
        case .empty:
            guard !fileExists else {
                status = .tampered("A payment file appeared that this app didn't write, so it was left alone.")
                return false
            }
        }

        // A key is only ever created here, with no vault for it to orphan.
        guard let key = self.key ?? Keychain.vaultKey()
                ?? (fileExists ? nil : Keychain.createVaultKey()) else { return false }

        var contents = contents
        contents.changeLog = updatedChangeLog(for: contents)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let plaintext = try? encoder.encode(contents),
              let sealed = try? AES.GCM.seal(plaintext, using: key).combined else { return false }

        guard writeFile(sealed) else { return false }
        guard Keychain.writeFingerprint(Data(SHA256.hash(data: plaintext))) else {
            // File and fingerprint must match, or the next launch reports
            // tampering that never happened. Put the old file back.
            if let previousFile { _ = writeFile(previousFile) } else {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return false
        }
        self.key = key
        lastSaved = contents
        status = .verified
        return true
    }

    private func writeFile(_ bytes: Data) -> Bool {
        guard (try? bytes.write(to: fileURL, options: [.atomic, .completeFileProtection])) != nil
        else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        return true
    }

    /// Appends an audit entry when the payment details actually changed, so an
    /// unexpected edit is visible in Settings after the fact.
    private func updatedChangeLog(for contents: VaultContents) -> [VaultChange] {
        var log = lastSaved?.changeLog ?? contents.changeLog
        let previous = lastSaved
        let changed = previous == nil
            || previous!.businessMethods != contents.businessMethods
            || previous!.invoiceMethods != contents.invoiceMethods
            || previous!.templateMethods != contents.templateMethods
        guard changed else { return log }

        let summary = previous == nil
            ? "Payment details first stored"
            : describeChange(from: previous!, to: contents)

        // Collapse a burst of edits into the entry already at the top.
        if let last = log.last, last.summary == summary, Date().timeIntervalSince(last.date) < 120 {
            log[log.count - 1].date = Date()
        } else {
            log.append(VaultChange(summary: summary))
        }
        if log.count > 50 { log.removeFirst(log.count - 50) }
        return log
    }

    private func describeChange(from old: VaultContents, to new: VaultContents) -> String {
        if old.businessMethods != new.businessMethods {
            let oldNames = old.businessMethods.map(\.displayTitle)
            let newNames = new.businessMethods.map(\.displayTitle)
            if oldNames != newNames {
                return "Default payment methods changed: \(newNames.joined(separator: ", "))"
            }
            return "Default payment details edited"
        }
        if old.invoiceMethods != new.invoiceMethods { return "Payment details on an invoice edited" }
        return "Payment templates edited"
    }

    // MARK: - Recovery

    /// Accepts the on-disk vault as the new truth and opens it. Only ever
    /// called from an explicit user action after a tamper warning. A file that
    /// doesn't decrypt stays untrusted.
    @discardableResult
    func acceptCurrentFile() -> VaultContents { load(trusting: true) }

    /// Starts over, for when the warning is real. The old file is renamed, not
    /// deleted. False, with nothing changed, if it couldn't be moved.
    @discardableResult
    func reset() -> Bool {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let aside = AppStore.asideURL(for: fileURL, label: "set-aside")
            guard (try? FileManager.default.moveItem(at: fileURL, to: aside)) != nil else { return false }
        }
        Keychain.deleteFingerprint()
        status = .empty
        lastSaved = nil
        key = nil
        return true
    }

    var vaultURL: URL { fileURL }

    /// The audit trail as of the last load or save — no decryption needed.
    var currentChangeLog: [VaultChange] { lastSaved?.changeLog ?? [] }
}
