import Foundation
import SwiftUI

/// Keeps the customer list — and only the customer list — in iCloud Drive.
///
/// Invoices stay local, and payment details stay in the local encrypted vault.
/// That is deliberate: the vault's key lives in this Mac's Keychain and does
/// not travel, so a synced vault would be undecryptable on the other Mac, and
/// making the key travel would weaken the one thing the vault exists to do.
/// Customers carry no secrets, so they are the part that is safe to share.
///
/// This writes straight into the user's iCloud Drive rather than an app
/// container, which needs no iCloud entitlement and no provisioning profile —
/// the app is not sandboxed, so the path is simply readable.
@MainActor
final class CustomerSync: ObservableObject {
    static let shared = CustomerSync()

    @AppStorage("syncCustomersToICloud") var isEnabled = false {
        willSet { objectWillChange.send() }
    }

    @Published private(set) var lastSynced: Date?
    @Published private(set) var lastError: String?

    private var watchTask: Task<Void, Never>?
    private var lastSeenModification: Date?
    private var needsRetry = false

    /// Stands in for iCloud Drive in a self-test, which otherwise never syncs:
    /// a test's made-up customers must not reach the user's other Macs.
    var selfTestFolder: URL? { didSet { lastSeenModification = nil; needsRetry = false; testDeletions = [:] } }
    private var testDeletions: [String: Date] = [:]

    var isActive: Bool {
        if AppStore.isUICheck { return false }
        if ProcessInfo.processInfo.environment["INVOICEGEN_SELFTEST"] != nil { return selfTestFolder != nil }
        return isEnabled && Self.isAvailable
    }

    /// ~/Library/Mobile Documents/com~apple~CloudDocs — present only when the
    /// user actually has iCloud Drive turned on.
    static var iCloudDriveURL: URL? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static var isAvailable: Bool { iCloudDriveURL != nil }

    var folderURL: URL? {
        (selfTestFolder ?? Self.iCloudDriveURL)?.appendingPathComponent("InvoiceGen", isDirectory: true)
    }

    var fileURL: URL? {
        folderURL?.appendingPathComponent("customers.json")
    }

    // MARK: - The file on disk

    private struct Payload: Codable {
        var customers: [Customer] = []
        /// id -> when it was deleted. Without these a merge would resurrect
        /// every customer deleted on the other Mac, since "missing here,
        /// present there" is indistinguishable from "new there".
        var deleted: [String: Date] = [:]
        var writtenAt: Date = Date()
        var writtenBy: String = Host.current().localizedName ?? "a Mac"
    }

    private enum ReadResult {
        case missing
        case loaded(Payload)
        /// There is a file, but not one we can read now. Never written over:
        /// it may be the only copy of the other Mac's customers.
        case unreadable(String)
    }

    private func read() -> ReadResult {
        guard let fileURL else { return .unreadable("iCloud Drive isn't available.") }
        let manager = FileManager.default
        // Not on this Mac yet: older systems leave ".customers.json.icloud" in
        // its place, newer ones a file whose contents haven't been fetched.
        let placeholder = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).icloud")
        let status = try? fileURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            .ubiquitousItemDownloadingStatus
        if manager.fileExists(atPath: placeholder.path) || status == .notDownloaded {
            try? manager.startDownloadingUbiquitousItem(at: fileURL)
            return .unreadable("Waiting for iCloud to download the customer list.")
        }
        guard manager.fileExists(atPath: fileURL.path) else { return .missing }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return .loaded(try decoder.decode(Payload.self, from: Data(contentsOf: fileURL))) }
        catch {
            return .unreadable("The iCloud customer list can't be read, so it was left alone. "
                               + "If this doesn't clear up, move the file below somewhere else.")
        }
    }

    @discardableResult
    private func write(_ payload: Payload) -> Bool {
        guard let folderURL, let fileURL else { return false }
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(payload)
            try data.write(to: fileURL, options: .atomic)
            lastSeenModification = modificationDate()
            lastSynced = Date()
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private func modificationDate() -> Date? {
        guard let fileURL else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date
    }

    // MARK: - Merging

    /// Union by id. Where both sides know a customer, the later `changedAt`
    /// wins; where a tombstone is newer than the customer, it stays deleted.
    /// Field-level merging is deliberately not attempted — for a contact
    /// record, a half-local half-remote address is worse than either one.
    static func merge(local: [Customer], remote: [Customer], deleted: [String: Date]) -> [Customer] {
        var byID: [UUID: Customer] = [:]
        for customer in local { byID[customer.id] = customer }
        for customer in remote {
            if let mine = byID[customer.id] {
                if customer.changedAt > mine.changedAt { byID[customer.id] = customer }
            } else {
                byID[customer.id] = customer
            }
        }
        for (key, when) in deleted {
            guard let id = UUID(uuidString: key), let customer = byID[id] else { continue }
            // An edit made after the delete wins: the customer was brought back.
            // In whole seconds, as the file keeps them.
            if customer.changedAt.timeIntervalSince1970.rounded(.down) <= when.timeIntervalSince1970.rounded(.down) { byID.removeValue(forKey: id) }
        }
        return byID.values.sorted {
            let order = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            // Same names always in the same order, or each sync would look like a change.
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    // MARK: - Public operations

    /// Reads iCloud, merges, and writes the union back if that changes
    /// anything. Returns the merged list, or nil when nothing should change.
    @discardableResult
    func sync(local: [Customer]) -> [Customer]? {
        guard isActive else { return nil }
        let seen = modificationDate()
        var payload = Payload(), isNew = true
        switch read() {
        case .missing: break
        case .loaded(let remote): payload = remote; isNew = false
        case .unreadable(let reason):
            lastError = reason
            needsRetry = true
            return nil
        }
        let before = payload
        for (id, when) in pendingDeletions { payload.deleted[id] = max(when, payload.deleted[id] ?? when) }
        let merged = Self.merge(local: local, remote: payload.customers, deleted: payload.deleted)
        payload.customers = merged
        // A customer who came back is no longer deleted.
        for customer in merged { payload.deleted[customer.id.uuidString] = nil }

        lastSeenModification = seen
        needsRetry = false
        lastError = nil
        lastSynced = Date()
        // Writing what is already there would look like a change to the other
        // Mac, which would write in turn, and so on.
        if isNew || !Self.isSame(payload, before) {
            payload.writtenAt = Date()
            payload.writtenBy = Host.current().localizedName ?? "a Mac"
            guard write(payload) else { needsRetry = true; return merged }
        }
        pendingDeletions = [:]
        return merged
    }

    /// Compared as written: the file keeps whole seconds only.
    private static func isSame(_ a: Payload, _ b: Payload) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .iso8601
        func bytes(_ payload: Payload) -> [Data?] {
            [try? encoder.encode(payload.customers), try? encoder.encode(payload.deleted)]
        }
        return bytes(a) == bytes(b)
    }

    /// Records deletions so they propagate instead of being undone by the
    /// other Mac's copy on the next merge. Kept here until a sync has written
    /// them, in case iCloud can't be read just now.
    func recordDeletions(of customers: [Customer]) {
        guard isActive else { return }
        for customer in customers {
            // Never earlier than the customer's own last change, or the other
            // Mac would take that change for one made after the deletion.
            let when = max(Date(), customer.changedAt)
            pendingDeletions[customer.id.uuidString] = when
            deletedHere[customer.id] = when
        }
    }

    /// Deletions made on this Mac since launch.
    private var deletedHere: [UUID: Date] = [:]

    /// A change time that counts as later than the customer's last change and
    /// deletion. The file keeps whole seconds, so it is a full one ahead.
    func nextChange(for customer: Customer) -> Date {
        [Date(), customer.changedAt, deletedHere[customer.id]].compactMap { $0 }.max()!.addingTimeInterval(1)
    }

    private var pendingDeletions: [String: Date] {
        get {
            selfTestFolder != nil ? testDeletions
                : UserDefaults.standard.dictionary(forKey: "customerDeletionsToSync") as? [String: Date] ?? [:]
        }
        set {
            if selfTestFolder != nil { testDeletions = newValue; return }
            UserDefaults.standard.set(newValue.isEmpty ? nil : newValue, forKey: "customerDeletionsToSync")
        }
    }

    /// True when the iCloud file changed since we last looked, or the last look failed.
    func hasRemoteChanges() -> Bool {
        isActive && (needsRetry || modificationDate() != lastSeenModification)
    }

    /// Polls for remote edits. NSMetadataQuery is the canonical mechanism, but
    /// it is a lot of machinery for a file that changes when someone types a
    /// customer's address — a slow poll costs nothing and cannot get stuck.
    func startWatching(_ onChange: @escaping () -> Void) {
        watchTask?.cancel()
        watchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { continue }
                if self.hasRemoteChanges() {
                    onChange()
                }
            }
        }
    }

    func stopWatching() {
        watchTask?.cancel()
        watchTask = nil
    }
}
