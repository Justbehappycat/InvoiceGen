import Foundation
import SwiftUI
import AppKit
import CryptoKit

/// A problem worth interrupting for, shown as an alert over the main window.
enum StoreNotice: Equatable {
    case unreadableData
    case vaultTrouble
    case detailsSetAside
}

struct UnreadableFile: Equatable {
    /// Where the copy went, or nil if it couldn't be made.
    var copy: URL?
    var reason: String
}

/// Everything lives in a single JSON file on disk. No network, no accounts.
final class AppStore: ObservableObject {
    @Published var data: AppData {
        didSet {
            recordHistory(previous: oldValue)
            scheduleSave()
        }
    }

    /// Undo state. Edits made in a burst (typing, dragging a stepper) collapse
    /// into one step, so ⌘Z undoes a change rather than a character.
    /// Surfaced in the UI so a failed integrity check can't pass unnoticed.
    @Published private(set) var vaultStatus: VaultStatus = .empty
    /// Audit trail of payment-detail changes, refreshed on load and on save.
    @Published private(set) var vaultChangeLog: [VaultChange] = []
    /// True when payment details could not be encrypted and are still sitting in
    /// data.json. Surfaced in Settings — never left silent.
    @Published private(set) var secretsUnprotected = false
    /// Payment details found in data.json that did not come from the vault.
    /// Never used and never sealed: shown in Settings, and left in data.json
    /// until the user discards them.
    @Published private(set) var setAsideDetails = VaultContents()
    /// Something the user has to be told, whenever it turns up.
    @Published private(set) var notice: StoreNotice?
    /// Set when data.json exists but can't be read. Nothing is saved while it
    /// is: the file on disk is worth more than anything in memory.
    @Published private(set) var unreadableFile: UnreadableFile?

    /// False until the encrypted vault has been opened. The first Keychain read
    /// in a freshly signed build costs seconds while macOS evaluates the new
    /// signature against the key's ACL, so it happens off the launch path — the
    /// window comes up on data.json alone and payment details arrive after.
    @Published private(set) var secretsLoaded = false

    /// Why the last save didn't work, until one does.
    @Published private(set) var saveProblem: String?
    private var retryTask: Task<Void, Never>?
    /// How long to wait before trying a failed save again.
    var saveRetryDelay: Duration = .seconds(10)

    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    private var undoStack: [AppData] = []
    private var redoStack: [AppData] = []
    private var pendingBaseline: AppData?
    private var historyTask: Task<Void, Never>?
    private var isApplyingHistory = false
    /// The sample's made-up payment methods, held until the vault says whether
    /// this is a first run.
    private var seededDetails: VaultContents?
    private var needsSaveAfterSecrets = false
    private let historyLimit = 60

    private let fileURL: URL
    private var saveTask: Task<Void, Never>?
    private var hasPendingSave = false
    private var terminationObserver: NSObjectProtocol?

    static let shared = AppStore()

    init(fileURL: URL? = nil) {
        let url = fileURL ?? AppStore.defaultFileURL()
        self.fileURL = url
        var loaded: AppData
        switch AppStore.load(from: url) {
        case .loaded(let existing):
            loaded = AppStore.migrate(existing)
            needsSaveAfterSecrets = loaded != existing
        case .missing:
            loaded = AppData.seeded()
            seededDetails = AppStore.secrets(in: loaded)
            needsSaveAfterSecrets = true
        case .unreadable(let reason):
            loaded = AppData()
            unreadableFile = UnreadableFile(copy: AppStore.copyAside(url), reason: reason)
            notice = .unreadableData
        }
        // Whatever data.json says about payment details waits here until the
        // vault has been opened and can be believed.
        if seededDetails == nil { setAsideDetails = AppStore.secrets(in: loaded) }
        self.data = AppStore.replacingSecrets(in: loaded, with: VaultContents())

        // Quitting inside the save delay used to drop the last edit.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.flushPendingSave() }

        if AppStore.isUICheck {
            data = AppStore.replacingSecrets(in: loaded, with: AppStore.secrets(in: loaded))
            setAsideDetails = VaultContents()
            vaultStatus = .notOpened
            secretsLoaded = true
        } else {
            openVault()
        }
    }

    deinit {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
    }

    // MARK: - Opening the vault

    /// Opens the vault away from the main thread, then folds what it holds into
    /// the data already on screen.
    private func openVault() {
        DispatchQueue.global(qos: .userInitiated).async {
            let contents = PaymentVault.shared.load()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.settle(vault: contents)
                if self.needsSaveAfterSecrets { self.saveNow() }
                self.needsSaveAfterSecrets = false
            }
        }
    }

    /// Applies `VaultResolution` to the data on screen. Anything already in
    /// memory was typed in the moments before the vault opened, so it wins for
    /// its own record and nothing else.
    private func settle(vault contents: VaultContents) {
        let status = PaymentVault.shared.status
        var plaintext = setAsideDetails
        if let seededDetails, status == .empty { plaintext = seededDetails }
        seededDetails = nil
        let resolution = VaultResolution.resolve(status: status, vault: contents, plaintext: plaintext)
        var use = resolution.use
        if resolution.adopt { use = AppStore.spreadingBusinessMethods(use, over: data) }

        isApplyingHistory = true   // arriving secrets are not an edit
        data = AppStore.fillingSecrets(in: data, from: use)
        isApplyingHistory = false
        // The undo steps from before the vault opened have no details in them.
        // Without this, ⌘Z back to one would save an emptied vault.
        undoStack = undoStack.map { AppStore.fillingSecrets(in: $0, from: use) }
        redoStack = redoStack.map { AppStore.fillingSecrets(in: $0, from: use) }
        pendingBaseline = pendingBaseline.map { AppStore.fillingSecrets(in: $0, from: use) }

        setAsideDetails = resolution.setAside
        secretsUnprotected = status.isTrouble && !use.isEmpty
        vaultStatus = status
        vaultChangeLog = PaymentVault.shared.currentChangeLog
        secretsLoaded = true
        if resolution.adopt { needsSaveAfterSecrets = true }

        if status.isTrouble { raise(.vaultTrouble) }
        else if !setAsideDetails.isEmpty { raise(.detailsSetAside) }
    }

    /// Details on screen that no vault vouches for.
    var showsUnverifiedDetails: Bool {
        vaultStatus.isTrouble && !secretsFromCurrentData().isEmpty
    }

    private func raise(_ new: StoreNotice) {
        // An unreadable data file outranks anything about the vault.
        if notice != .unreadableData { notice = new }
    }

    func dismissNotice() { notice = nil }

    // MARK: - Payment details, in and out of the data

    private static func secrets(in data: AppData) -> VaultContents {
        var contents = VaultContents()
        contents.businessMethods = data.business.paymentMethods
        contents.verificationPassphrase = data.business.verificationPassphrase
        for invoice in data.invoices where !invoice.paymentMethods.isEmpty {
            contents.invoiceMethods[invoice.id.uuidString] = invoice.paymentMethods
        }
        for template in data.templates where !template.paymentMethods.isEmpty {
            contents.templateMethods[template.id.uuidString] = template.paymentMethods
        }
        return contents
    }

    private static func replacingSecrets(in data: AppData, with secrets: VaultContents) -> AppData {
        var data = data
        data.business.paymentMethods = secrets.businessMethods
        data.business.verificationPassphrase = secrets.verificationPassphrase
        for index in data.invoices.indices {
            data.invoices[index].paymentMethods = secrets.invoiceMethods[data.invoices[index].id.uuidString] ?? []
        }
        for index in data.templates.indices {
            data.templates[index].paymentMethods = secrets.templateMethods[data.templates[index].id.uuidString] ?? []
        }
        return data
    }

    private static func fillingSecrets(in data: AppData, from secrets: VaultContents) -> AppData {
        replacingSecrets(in: data, with: AppStore.secrets(in: data).filled(from: secrets))
    }

    /// Files from before per-invoice methods kept one set for the business.
    /// Only for details being moved into a new vault: anywhere else it would
    /// put one account on invoices that were sent with another.
    private static func spreadingBusinessMethods(_ secrets: VaultContents, over data: AppData) -> VaultContents {
        guard !secrets.businessMethods.isEmpty else { return secrets }
        var secrets = secrets
        for invoice in data.invoices where secrets.invoiceMethods[invoice.id.uuidString] == nil {
            secrets.invoiceMethods[invoice.id.uuidString] = secrets.businessMethods
        }
        return secrets
    }

    // MARK: - Storage

    static func defaultFileURL() -> URL {
        let environment = ProcessInfo.processInfo.environment
        let url = environment["INVOICEGEN_DATA"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? realDataURL()
        // A tripwire, not a convenience: a self-test that reaches the real
        // folder stops here, before it can read, write or delete anything.
        if environment["INVOICEGEN_SELFTEST"] != nil,
           url.standardizedFileURL.deletingLastPathComponent().path
            == realDataURL().standardizedFileURL.deletingLastPathComponent().path {
            fatalError("a self-test reached the real data folder")
        }
        return url
    }

    /// Where the user's own data lives, whatever INVOICEGEN_DATA says.
    static func realDataURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let dir = base.appendingPathComponent("InvoiceGen", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("data.json")
    }

    /// UI-check mode: the app runs on a fixture with the vault and the Keychain
    /// switched off entirely, so checking the interface never asks for a
    /// password -- an ad-hoc-signed test copy is not on the vault key's access
    /// list, and every launch would otherwise prompt.
    ///
    /// Three guards keep this from weakening anything real:
    /// - it needs INVOICEGEN_UI_CHECK=1 *and* an explicit INVOICEGEN_DATA file,
    ///   and is refused outright if that file is the real data file;
    /// - it never saves, so nothing -- payment details least of all -- can be
    ///   written in the clear;
    /// - it shows "UI" on the Dock icon, so the copy can't be mistaken.
    static let isUICheck: Bool = uiCheckAllowed(
        environment: ProcessInfo.processInfo.environment,
        realData: realDataURL()
    )

    /// The decision on its own, so the refusals can be tested without ever
    /// pointing a running copy at the real data file.
    static func uiCheckAllowed(environment env: [String: String], realData: URL) -> Bool {
        guard env["INVOICEGEN_UI_CHECK"] == "1",
              let data = env["INVOICEGEN_DATA"], !data.isEmpty else { return false }
        let fixture = URL(fileURLWithPath: data).resolvingSymlinksInPath().standardizedFileURL
        let real = realData.resolvingSymlinksInPath().standardizedFileURL
        return fixture.path != real.path
    }

    var storageURL: URL { fileURL }

    /// Payment details used to live in the free-text notes field. Where a file
    /// still carries that exact block, turn it into structured methods.
    private static func migrate(_ data: AppData) -> AppData {
        var data = data

        // One-time correction of a bad default. When the mark-style setting
        // was introduced, a file that predated it was mapped through the old
        // "contained" flag, whose default was true — so every existing file
        // was silently pinned to the in-letter mark rather than taking the
        // current default. This puts those files right, once, and records that
        // it ran so a later deliberate choice of the in-letter mark sticks.
        if !data.business.markStyleMigrated {
            if data.business.verificationMarkStyle == .letters {
                data.business.verificationMarkStyle = .banner
            }
            data.business.markStyleMigrated = true
        }

        // The banner tone shipped at 10%, which bands visibly across a grey
        // header while buying nothing: the app's own reader matches 100% at
        // every tone from 30% down to 2%, so 4% verifies exactly as well and
        // stops the stripes dominating the page. A tone already moved off the
        // old default was chosen deliberately, so it is left alone.
        if !data.business.barToneMigrated {
            if data.business.verificationBarTone == 0.10 {
                data.business.verificationBarTone = 0.04
            }
            data.business.barToneMigrated = true
        }
        let legacyNotes = """
        Methods of Payment:
        1. Zelle
        Zelle ID: billing@example.com
        Name: FINECUT STUDIO LLC

        2. Bank Details:
        Account number: 000123456789
        Routing number: 123456789
        US Bank Checking
        """
        let isLegacy = { (notes: String) in
            notes.trimmingCharacters(in: .whitespacesAndNewlines)
                == legacyNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if data.business.paymentMethods.isEmpty, isLegacy(data.business.defaultNotes) {
            data.business.paymentMethods = AppData.seededPaymentMethods()
            data.business.defaultNotes = ""
        }
        for index in data.invoices.indices where data.invoices[index].paymentMethods.isEmpty {
            if isLegacy(data.invoices[index].notes) {
                data.invoices[index].paymentMethods = AppData.seededPaymentMethods()
                data.invoices[index].notes = ""
            }
        }
        return data
    }

    private enum LoadResult {
        case missing
        case loaded(AppData)
        case unreadable(String)
    }

    /// "No file" and "a file that won't open" are different things: only the
    /// first is a new install.
    private static func load(from url: URL) -> LoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return .loaded(try decoder.decode(AppData.self, from: Data(contentsOf: url))) }
        catch { return .unreadable(error.localizedDescription) }
    }

    /// "data.json" -> "data.unreadable-20261221-101500.json", never one that exists.
    static func asideURL(for url: URL, label: String) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = url.deletingPathExtension().lastPathComponent + ".\(label)-" + formatter.string(from: Date())
        let folder = url.deletingLastPathComponent()
        var candidate = folder.appendingPathComponent(base).appendingPathExtension(url.pathExtension)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base)-\(n)").appendingPathExtension(url.pathExtension)
            n += 1
        }
        return candidate
    }

    /// Copies a file that won't open, once: relaunching doesn't pile up copies.
    private static func copyAside(_ url: URL) -> URL? {
        let folder = url.deletingLastPathComponent()
        let prefix = url.deletingPathExtension().lastPathComponent + ".unreadable-"
        let earlier = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        if let same = earlier.first(where: {
            $0.lastPathComponent.hasPrefix(prefix)
                && FileManager.default.contentsEqual(atPath: $0.path, andPath: url.path)
        }) { return same }
        let copy = asideURL(for: url, label: "unreadable")
        return (try? FileManager.default.copyItem(at: url, to: copy)) != nil ? copy : nil
    }

    // MARK: - Undo / redo

    private func recordHistory(previous: AppData) {
        guard !isApplyingHistory, previous != data else { return }
        if pendingBaseline == nil { pendingBaseline = previous }

        // A cancellable Task *is* the debounce: reassigning cancels the last
        // one, and the sleep throws on cancellation, so the burst collapses
        // into a single step without a work item to juggle.
        historyTask?.cancel()
        historyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.commitHistory()
        }
    }

    /// Ends the current burst of edits so the next change starts a new step.
    func commitHistory() {
        historyTask?.cancel()
        historyTask = nil
        guard let baseline = pendingBaseline else { return }
        pendingBaseline = nil
        guard baseline != data else { return }

        undoStack.append(baseline)
        if undoStack.count > historyLimit { undoStack.removeFirst() }
        redoStack.removeAll()
        refreshHistoryFlags()
    }

    @MainActor
    func undo() {
        commitHistory()
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(data)
        apply(previous)
    }

    @MainActor
    func redo() {
        commitHistory()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(data)
        apply(next)
    }

    @MainActor
    private func apply(_ snapshot: AppData) {
        let customers = data.customers
        isApplyingHistory = true
        data = snapshot
        isApplyingHistory = false
        if CustomerSync.shared.isActive, customers != data.customers {
            markCustomersChanged(since: customers)
            let left = Set(data.customers.map(\.id))
            CustomerSync.shared.recordDeletions(of: customers.filter { !left.contains($0.id) })
        }
        pendingBaseline = nil
        refreshHistoryFlags()
        saveNow()
    }

    private func refreshHistoryFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    /// Writes an edit still waiting out the save delay.
    func flushPendingSave() {
        if hasPendingSave { saveNow() }
    }

    private func scheduleSave() {
        hasPendingSave = true
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        // A UI check is a look, not a session: nothing it does is kept.
        guard !AppStore.isUICheck else { return }
        // The file on disk couldn't be read. Writing now would replace it.
        guard unreadableFile == nil else { return }
        saveTask?.cancel()
        hasPendingSave = false
        // Until the vault has been opened there is nothing of its own to write,
        // and touching it here would race the background open.
        guard secretsLoaded else {
            noteSave(writeDiskCopy(diskCopy(sealed: true)))
            return
        }

        // Secrets to the encrypted vault, everything else to data.json. "No
        // secrets" is saved too once there is a vault, or details the user
        // deleted would come back at the next launch.
        let secrets = secretsFromCurrentData()
        let nothingToSeal = secrets.isEmpty && PaymentVault.shared.status == .empty
        let vaultSaved = nothingToSeal || PaymentVault.shared.save(secrets)
        vaultStatus = PaymentVault.shared.status
        vaultChangeLog = PaymentVault.shared.currentChangeLog
        secretsUnprotected = !vaultSaved && !secrets.isEmpty

        // If the vault could not be written, keeping the details in data.json is
        // the lesser evil: dropping them would lose the user's data outright.
        // The UI says so loudly rather than pretending they are encrypted.
        var problem = writeDiskCopy(diskCopy(sealed: vaultSaved))
        // A vault that may not be written has its own warning; this one should
        // have been.
        if problem == nil, !vaultSaved, !vaultStatus.isTrouble {
            problem = "Your payment details couldn't be encrypted."
        }
        noteSave(problem)

        pushCustomersIfChanged()
    }

    /// Customers last handed to iCloud, so an invoice edit does not cause a
    /// pointless write of an unchanged customer list.
    private var lastPushedCustomers: [Customer]?

    /// saveNow runs in a handful of non-isolated contexts, and iCloud touches
    /// @AppStorage and @Published, so the hop to the main actor happens here
    /// rather than forcing isolation up through every caller of saveNow.
    private func pushCustomersIfChanged() {
        Task { @MainActor [weak self] in
            guard let self, CustomerSync.shared.isActive else { return }
            guard self.data.customers != self.lastPushedCustomers else { return }
            self.lastPushedCustomers = self.data.customers
            self.syncCustomers()
            // syncCustomers may have merged in remote edits; record what we
            // actually ended up with so the next save compares against that.
            self.lastPushedCustomers = self.data.customers
        }
    }

    /// Remembers a failed save and tries again, without waiting for another edit.
    private func noteSave(_ problem: String?) {
        if saveProblem != problem { saveProblem = problem }
        retryTask?.cancel()
        guard problem != nil else { return }
        hasPendingSave = true   // so quitting tries once more
        let delay = saveRetryDelay
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Returns what went wrong, or nil.
    private func writeDiskCopy(_ snapshot: AppData) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do { try encoder.encode(snapshot).write(to: fileURL, options: .atomic) } catch { return error.localizedDescription }
        return nil
    }

    /// What data.json should hold: no payment details, except ones that
    /// couldn't be sealed and ones set aside for the user to look at.
    private func diskCopy(sealed: Bool) -> AppData {
        let kept = sealed ? VaultContents() : secretsFromCurrentData()
        return AppStore.replacingSecrets(in: data, with: kept.filled(from: setAsideDetails))
    }

    // MARK: - Vault recovery
    //
    // Every one of these is behind a button, and the two that start a new vault
    // are behind a confirmation and the payment lock as well.

    /// Opens the vault again, for when the key has come back.
    func retryVault() { reopen { PaymentVault.shared.load() } }

    /// Accepts a vault whose fingerprint doesn't match, and opens it.
    func trustVaultFile() { reopen { PaymentVault.shared.acceptCurrentFile() } }

    private func reopen(_ load: () -> VaultContents) {
        // Nothing in memory came from the vault, so it goes back to waiting
        // rather than counting as an edit: an opened vault wins over it.
        setAsideDetails = secretsFromCurrentData().filled(from: setAsideDetails)
        let bare = { AppStore.replacingSecrets(in: $0, with: VaultContents()) }
        isApplyingHistory = true
        data = bare(data)
        isApplyingHistory = false
        undoStack = undoStack.map(bare)
        redoStack = redoStack.map(bare)
        pendingBaseline = pendingBaseline.map(bare)
        settle(vault: load())
        saveNow()
    }

    /// Renames the current vault and starts a new one from what is on screen.
    /// `newKey` also replaces the encryption key, for when it can't be read.
    /// The new vault is written even when empty: with no vault at all, details
    /// set aside in data.json would be adopted at the next launch.
    @discardableResult
    func startNewVault(newKey: Bool = false) -> Bool {
        guard unreadableFile == nil, PaymentVault.shared.reset() else { return false }
        if newKey { Keychain.deleteKey() }
        let sealed = PaymentVault.shared.save(secretsFromCurrentData())
        saveNow()
        return sealed
    }

    /// Deletes the details that were found outside the vault.
    func discardSetAsideDetails() {
        setAsideDetails = VaultContents()
        saveNow()
    }

    private func secretsFromCurrentData() -> VaultContents { AppStore.secrets(in: data) }

    /// The data minus every payment detail, for backups.
    func scrubbedForDisk() -> AppData {
        // The salt stays; the passphrase doesn't.
        AppStore.replacingSecrets(in: data, with: VaultContents())
    }

    // MARK: - Invoices

    @discardableResult
    func newInvoice(customerID: UUID? = nil) -> Invoice {
        var invoice = Invoice()
        invoice.number = String(data.nextInvoiceNumber)
        invoice.customerID = customerID
        invoice.currencyCode = data.business.currencyCode
        invoice.notes = data.business.defaultNotes
        invoice.footerMessage = data.business.defaultFooterMessage
        invoice.columns = data.business.defaultColumns
        invoice.paymentMethods = data.business.paymentMethods.map { method in
            var copy = method
            copy.id = UUID()
            return copy
        }
        invoice.issueDate = Date()
        invoice.dueDate = Calendar.current.date(
            byAdding: .day, value: data.business.defaultPaymentTermDays, to: Date()
        ) ?? Date()
        invoice.items = [LineItem()]
        data.nextInvoiceNumber += 1
        data.invoices.insert(invoice, at: 0)
        return invoice
    }

    @discardableResult
    func newInvoice(from template: InvoiceTemplate, customerID: UUID? = nil) -> Invoice {
        var invoice = newInvoice(customerID: customerID)
        invoice.title = template.title
        invoice.items = template.items.isEmpty
            ? [LineItem()]
            : template.items.map { item in
                var copy = item
                copy.id = UUID()
                return copy
            }
        invoice.discountIsPercent = template.discountIsPercent
        invoice.discountValue = template.discountValue
        invoice.taxLabel = template.taxLabel
        invoice.taxRate = template.taxRate
        invoice.notes = template.notes
        invoice.footerMessage = template.footerMessage
        invoice.currencyCode = template.currencyCode
        invoice.columns = template.columns
        invoice.dueDate = Calendar.current.date(
            byAdding: .day, value: template.paymentTermDays, to: invoice.issueDate
        ) ?? invoice.dueDate
        if !template.paymentMethods.isEmpty {
            invoice.paymentMethods = template.paymentMethods.map { method in
                var copy = method
                copy.id = UUID()
                return copy
            }
        }
        if let index = data.invoices.firstIndex(where: { $0.id == invoice.id }) {
            data.invoices[index] = invoice
        }
        return invoice
    }

    @discardableResult
    func saveAsTemplate(_ invoice: Invoice, name: String) -> InvoiceTemplate {
        let template = InvoiceTemplate(from: invoice, name: name)
        data.templates.append(template)
        return template
    }

    func binding(templateID: UUID) -> Binding<InvoiceTemplate>? {
        guard data.templates.contains(where: { $0.id == templateID }) else { return nil }
        return Binding(
            get: { [weak self] in
                self?.data.templates.first { $0.id == templateID } ?? InvoiceTemplate()
            },
            set: { [weak self] newValue in
                guard let self,
                      let idx = self.data.templates.firstIndex(where: { $0.id == templateID }) else { return }
                self.data.templates[idx] = newValue
            }
        )
    }

    @discardableResult
    func duplicate(_ invoice: Invoice) -> Invoice {
        var copy = invoice
        copy.id = UUID()
        copy.number = String(data.nextInvoiceNumber)
        copy.status = .draft
        copy.amountPaid = 0
        copy.createdAt = Date()
        copy.issueDate = Date()
        copy.dueDate = Calendar.current.date(
            byAdding: .day, value: data.business.defaultPaymentTermDays, to: Date()
        ) ?? Date()
        copy.items = copy.items.map { item in
            var new = item
            new.id = UUID()
            return new
        }
        data.nextInvoiceNumber += 1
        data.invoices.insert(copy, at: 0)
        return copy
    }

    /// Marking an invoice paid settles it in full — the whole point of the
    /// gesture. ⌘Z puts back both the status and the amount.
    func setStatus(_ status: InvoiceStatus, on id: UUID) {
        guard let index = data.invoices.firstIndex(where: { $0.id == id }) else { return }
        commitHistory()
        data.invoices[index].setStatus(status)
        commitHistory()
    }

    // MARK: - Verification

    /// Derived once per passphrase change — PBKDF2 at 200k iterations is slow
    /// by design, and the printed sheet re-derives nothing.
    private var cachedVerificationKey: (passphrase: String, salt: Data, key: SymmetricKey)?

    var hasVerificationPassphrase: Bool { !data.business.verificationPassphrase.isEmpty }

    var verificationKey: SymmetricKey? {
        let passphrase = data.business.verificationPassphrase
        let salt = data.business.verificationSalt
        guard !passphrase.isEmpty, !salt.isEmpty else { return nil }
        if let cached = cachedVerificationKey,
           cached.passphrase == passphrase, cached.salt == salt {
            return cached.key
        }
        guard let key = Verification.deriveKey(passphrase: passphrase, salt: salt) else { return nil }
        cachedVerificationKey = (passphrase, salt, key)
        return key
    }

    /// The salt is generated once and then never changes: rotating it would
    /// invalidate the code on every invoice already sent.
    func setVerificationPassphrase(_ passphrase: String) {
        commitHistory()
        if data.business.verificationSalt.isEmpty {
            data.business.verificationSalt = Verification.newSalt()
        }
        data.business.verificationPassphrase = passphrase
        cachedVerificationKey = nil
        commitHistory()
        saveNow()
    }

    func verificationCode(for invoice: Invoice) -> String? {
        guard let key = verificationKey else { return nil }
        return Verification.code(for: invoice, key: key)
    }

    func verify(_ scanned: String) -> Verification.Result {
        Verification.verify(scanned, in: data, key: verificationKey)
    }

    /// Whether an address *and* a token are both present.
    var publishingIsConfigured: Bool { PublishService.target(for: data.business) != nil }

    // MARK: - Archive and trash

    /// Everything that is live work: not archived, not in the trash.
    var activeInvoices: [Invoice] {
        data.invoices.filter { !$0.isArchived && !$0.isTrashed }
    }

    var archivedInvoices: [Invoice] {
        data.invoices.filter { $0.isArchived && !$0.isTrashed }
    }

    var trashedInvoices: [Invoice] {
        data.invoices.filter { $0.isTrashed }
    }

    func setArchived(_ archived: Bool, on id: UUID) {
        guard let index = data.invoices.firstIndex(where: { $0.id == id }) else { return }
        commitHistory()
        data.invoices[index].archivedAt = archived ? Date() : nil
        commitHistory()
    }

    /// Deleting is a move to the trash, never a destruction. `emptyTrash` and
    /// `permanentlyDelete` are the only things that actually remove an invoice.
    func deleteInvoice(id: UUID) {
        guard let index = data.invoices.firstIndex(where: { $0.id == id }) else { return }
        commitHistory()
        data.invoices[index].deletedAt = Date()
        commitHistory()
    }

    func restoreFromTrash(id: UUID) {
        guard let index = data.invoices.firstIndex(where: { $0.id == id }) else { return }
        commitHistory()
        data.invoices[index].deletedAt = nil
        commitHistory()
    }

    func permanentlyDelete(id: UUID) {
        commitHistory()
        data.invoices.removeAll { $0.id == id }
        unlinkMilestones(fromInvoices: [id])
        commitHistory()
    }

    func emptyTrash() {
        commitHistory()
        let gone = Set(data.invoices.filter { $0.isTrashed }.map(\.id))
        data.invoices.removeAll { $0.isTrashed }
        unlinkMilestones(fromInvoices: gone)
        commitHistory()
    }

    // MARK: - Projects
    //
    // A project is the job; invoices are what it bills. Everything here keeps
    // the two in step, because a schedule that lies about what has been
    // invoiced is worse than no schedule at all.

    /// Invoiced / paid against a job. Trashed invoices are excluded — they are
    /// not bills any more — while archived ones still count, because the work
    /// happened and was billed.
    struct ProjectTotals: Equatable {
        var invoiced: Decimal = 0
        var paid: Decimal = 0
        /// Sent and not paid, as on Home. A draft counts as invoiced, but
        /// nobody owes it yet.
        var outstanding: Decimal = 0
        var invoiceCount: Int = 0

        /// What is left of the contract to bill. Nil when no contract total was
        /// given, rather than a misleading zero.
        func remainingToBill(contractTotal: Decimal) -> Decimal? {
            guard contractTotal > 0 else { return nil }
            return (contractTotal - invoiced).rounded(2)
        }
    }

    /// The invoice a milestone was billed with, but only while that invoice is
    /// alive. A trashed invoice is not a bill any more — the totals already
    /// leave it out — so the schedule must stop calling the milestone done and
    /// offer to bill it again. Otherwise the two halves of this screen
    /// contradict each other: "Invoice #12" beside "$0.00 invoiced".
    func billedInvoice(for milestone: Milestone) -> Invoice? {
        guard let id = milestone.invoiceID,
              let invoice = invoice(id: id),
              !invoice.isTrashed
        else { return nil }
        return invoice
    }

    func needsInvoicing(_ milestone: Milestone) -> Bool {
        billedInvoice(for: milestone) == nil
    }

    func project(id: UUID?) -> Project? {
        guard let id else { return nil }
        return data.projects.first { $0.id == id }
    }

    func binding(projectID: UUID) -> Binding<Project>? {
        guard data.projects.contains(where: { $0.id == projectID }) else { return nil }
        return Binding(
            get: { [weak self] in
                self?.data.projects.first { $0.id == projectID } ?? Project()
            },
            set: { [weak self] newValue in
                guard let self,
                      let idx = self.data.projects.firstIndex(where: { $0.id == projectID })
                else { return }
                self.data.projects[idx] = newValue
            }
        )
    }

    /// Live invoices for a job, newest first. Trashed ones are left out.
    func invoices(inProject projectID: UUID) -> [Invoice] {
        data.invoices.filter { $0.projectID == projectID && !$0.isTrashed }
    }

    func totals(forProject projectID: UUID) -> ProjectTotals {
        var totals = ProjectTotals()
        for invoice in invoices(inProject: projectID) {
            totals.invoiced += invoice.total
            totals.paid += invoice.amountPaid
            if invoice.status == .sent { totals.outstanding += invoice.amountDue }
            totals.invoiceCount += 1
        }
        totals.invoiced = totals.invoiced.rounded(2)
        totals.paid = totals.paid.rounded(2)
        totals.outstanding = totals.outstanding.rounded(2)
        return totals
    }

    @discardableResult
    func newProject(customerID: UUID? = nil) -> Project {
        commitHistory()
        var project = Project()
        project.customerID = customerID
        data.projects.insert(project, at: 0)
        commitHistory()
        return project
    }

    /// Removes the job but never its invoices: they are real bills that were
    /// really sent. They just stop belonging to anything.
    func deleteProject(id: UUID) {
        commitHistory()
        data.projects.removeAll { $0.id == id }
        for index in data.invoices.indices where data.invoices[index].projectID == id {
            data.invoices[index].projectID = nil
        }
        commitHistory()
    }

    func setArchived(_ archived: Bool, onProject id: UUID) {
        guard let index = data.projects.firstIndex(where: { $0.id == id }) else { return }
        commitHistory()
        data.projects[index].archivedAt = archived ? Date() : nil
        commitHistory()
    }

    /// Turns one scheduled payment into a draft invoice and links the two.
    ///
    /// A draft, deliberately: the schedule says when something is *due*, not
    /// that it is ready to send. Returns nil if the milestone has already been
    /// invoiced, so pressing the button twice cannot bill a client twice.
    @discardableResult
    func createInvoice(forMilestone milestoneID: UUID, inProject projectID: UUID) -> Invoice? {
        commitHistory()
        let made = makeInvoice(forMilestone: milestoneID, inProject: projectID)
        commitHistory()
        return made
    }

    /// The mutation with no history of its own, so a batch can run it many
    /// times inside a single step.
    @discardableResult
    private func makeInvoice(forMilestone milestoneID: UUID, inProject projectID: UUID) -> Invoice? {
        guard let projectIndex = data.projects.firstIndex(where: { $0.id == projectID }),
              let milestoneIndex = data.projects[projectIndex].milestones
                  .firstIndex(where: { $0.id == milestoneID }),
              needsInvoicing(data.projects[projectIndex].milestones[milestoneIndex])
        else { return nil }

        let project = data.projects[projectIndex]
        let milestone = project.milestones[milestoneIndex]

        var invoice = newInvoice(customerID: project.customerID)
        invoice.projectID = projectID
        invoice.dueDate = milestone.dueDate
        invoice.items = [LineItem(
            title: milestone.deliverable,
            details: "",
            quantity: 1,
            price: milestone.amount,
            taxable: false
        )]
        // newInvoice already inserted a copy; replace it with the filled one.
        if let index = data.invoices.firstIndex(where: { $0.id == invoice.id }) {
            data.invoices[index] = invoice
        }
        data.projects[projectIndex].milestones[milestoneIndex].invoiceID = invoice.id
        return invoice
    }

    /// Bills every milestone that has not been billed yet, oldest due date
    /// first so the invoice numbers run in the order the money is owed. One
    /// history step for the batch, like the other bulk edits.
    @discardableResult
    func createInvoicesForUnbilled(inProject projectID: UUID) -> [Invoice] {
        guard let projectIndex = data.projects.firstIndex(where: { $0.id == projectID })
        else { return [] }
        let pending = data.projects[projectIndex].milestones
            .filter { needsInvoicing($0) }
            .sorted { $0.dueDate < $1.dueDate }
        guard !pending.isEmpty else { return [] }

        commitHistory()
        var made: [Invoice] = []
        for milestone in pending {
            if let invoice = makeInvoice(forMilestone: milestone.id, inProject: projectID) {
                made.append(invoice)
            }
        }
        commitHistory()
        return made
    }

    /// Bills every unbilled milestone on ONE invoice, a line each, for a
    /// client who wants a single bill for the job. Every milestone is marked
    /// billed by it, so trashing or destroying the invoice frees them all
    /// again. Due on the latest of their dates: nothing is asked for before
    /// the contract says it is owed. One history step.
    @discardableResult
    func createCombinedInvoiceForUnbilled(inProject projectID: UUID) -> Invoice? {
        guard let projectIndex = data.projects.firstIndex(where: { $0.id == projectID })
        else { return nil }
        let pending = data.projects[projectIndex].milestones
            .filter { needsInvoicing($0) }
            .sorted { $0.dueDate < $1.dueDate }
        guard let latest = pending.last else { return nil }

        commitHistory()
        var invoice = newInvoice(customerID: data.projects[projectIndex].customerID)
        invoice.projectID = projectID
        invoice.dueDate = latest.dueDate
        invoice.items = pending.map {
            LineItem(title: $0.deliverable, details: "", quantity: 1, price: $0.amount, taxable: false)
        }
        if let index = data.invoices.firstIndex(where: { $0.id == invoice.id }) {
            data.invoices[index] = invoice
        }
        let billed = Set(pending.map(\.id))
        for m in data.projects[projectIndex].milestones.indices
        where billed.contains(data.projects[projectIndex].milestones[m].id) {
            data.projects[projectIndex].milestones[m].invoiceID = invoice.id
        }
        commitHistory()
        return invoice
    }

    /// Creates the job a contract describes: the client if they are new, the
    /// project, and its schedule. One history step, so a misread contract is
    /// one ⌘Z away from never having happened.
    ///
    /// An existing client with the same name is reused rather than duplicated
    /// -- importing the second contract from a regular client should not leave
    /// two of them in the list.
    @discardableResult
    func importProject(from draft: ContractImport.Draft) -> Project {
        commitHistory()

        var customerID: UUID?
        let wanted = draft.customerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !wanted.isEmpty {
            if let index = data.customers.firstIndex(named: wanted) {
                // A returning client keeps what is on file. The contract only
                // fills in what was blank -- it never overwrites a contact or
                // an email someone typed in by hand.
                var existing = data.customers[index]
                if existing.contactName.isEmpty, !draft.customerContact.isEmpty {
                    existing.contactName = draft.customerContact
                }
                if existing.email.isEmpty, !draft.customerEmail.isEmpty {
                    existing.email = draft.customerEmail
                }
                if existing.phone.isEmpty, !draft.customerPhone.isEmpty {
                    existing.phone = draft.customerPhone
                }
                // An address is one thing: filled in whole or not at all, so a
                // street from the contract never sits above a city from before.
                let onFile = [existing.addressLine1, existing.addressLine2, existing.city,
                              existing.region, existing.postalCode]
                if onFile.allSatisfy(\.isEmpty) { existing.apply(draft.customerAddress) }
                if existing != data.customers[index] {
                    existing.updatedAt = Date()
                    data.customers[index] = existing
                }
                customerID = existing.id
            } else {
                var customer = Customer()
                customer.name = wanted
                customer.contactName = draft.customerContact
                customer.email = draft.customerEmail
                customer.phone = draft.customerPhone
                customer.apply(draft.customerAddress)
                customer.updatedAt = Date()
                data.customers.append(customer)
                customerID = customer.id
            }
        }

        var project = Project()
        project.name = draft.projectTitle
        project.customerID = customerID
        project.contractTotal = draft.contractTotal
        project.milestones = draft.milestones
        var notes: [String] = []
        let terms = draft.paymentTerms.trimmingCharacters(in: .whitespacesAndNewlines)
        if !terms.isEmpty { notes.append("Payment terms in the contract: \(terms)") }
        if !draft.rates.isEmpty {
            let code = data.business.currencyCode
            notes.append("Rates from the contract, billed for time worked:\n"
                + draft.rates.map { "• " + ContractImport.describe($0, currency: code) }
                    .joined(separator: "\n"))
        }
        project.notes = notes.joined(separator: "\n\n")
        data.projects.insert(project, at: 0)

        commitHistory()
        return project
    }

    /// Called when invoices are destroyed for good: a milestone must never
    /// point at an invoice that is gone, or the schedule shows work as billed
    /// that has no bill behind it.
    private func unlinkMilestones(fromInvoices ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for p in data.projects.indices {
            for m in data.projects[p].milestones.indices
            where data.projects[p].milestones[m].invoiceID.map(ids.contains) == true {
                data.projects[p].milestones[m].invoiceID = nil
            }
        }
    }

    // MARK: - Bulk edits
    //
    // Each of these wraps the whole batch in ONE history step. Looping the
    // single-invoice calls would work, but it would also push one undo step
    // per invoice -- so undoing a 20-invoice change would take 20 presses of
    // ⌘Z, which is not what anyone means by "undo that".

    func setStatus(_ status: InvoiceStatus, on ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        commitHistory()
        for index in data.invoices.indices where ids.contains(data.invoices[index].id) {
            data.invoices[index].setStatus(status)
        }
        commitHistory()
    }

    func setArchived(_ archived: Bool, on ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        commitHistory()
        let now = Date()
        for index in data.invoices.indices where ids.contains(data.invoices[index].id) {
            data.invoices[index].archivedAt = archived ? now : nil
        }
        commitHistory()
    }

    func deleteInvoices(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        commitHistory()
        let now = Date()
        for index in data.invoices.indices where ids.contains(data.invoices[index].id) {
            data.invoices[index].deletedAt = now
        }
        commitHistory()
    }

    func restoreFromTrash(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        commitHistory()
        for index in data.invoices.indices where ids.contains(data.invoices[index].id) {
            data.invoices[index].deletedAt = nil
        }
        commitHistory()
    }

    func permanentlyDelete(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        commitHistory()
        data.invoices.removeAll { ids.contains($0.id) }
        unlinkMilestones(fromInvoices: ids)
        commitHistory()
    }

    @discardableResult
    func duplicate(ids: Set<UUID>) -> [Invoice] {
        guard !ids.isEmpty else { return [] }
        commitHistory()
        // Oldest first, so the copies end up in the same order as the originals.
        let originals = data.invoices.filter { ids.contains($0.id) }.reversed()
        var copies: [Invoice] = []
        for invoice in originals {
            copies.append(duplicate(invoice))
        }
        commitHistory()
        return copies
    }

    /// Every invoice in `ids`, in the order they appear in the data.
    func invoices(with ids: Set<UUID>) -> [Invoice] {
        data.invoices.filter { ids.contains($0.id) }
    }

    func invoice(id: UUID) -> Invoice? {
        data.invoices.first { $0.id == id }
    }

    func binding(invoiceID: UUID) -> Binding<Invoice>? {
        guard let index = data.invoices.firstIndex(where: { $0.id == invoiceID }) else { return nil }
        return Binding(
            get: { [weak self] in
                guard let self else { return Invoice() }
                guard self.data.invoices.indices.contains(index),
                      self.data.invoices[index].id == invoiceID else {
                    return self.data.invoices.first { $0.id == invoiceID } ?? Invoice()
                }
                return self.data.invoices[index]
            },
            set: { [weak self] newValue in
                guard let self,
                      let idx = self.data.invoices.firstIndex(where: { $0.id == invoiceID }) else { return }
                self.data.invoices[idx] = newValue
            }
        )
    }

    // MARK: - Customers

    @discardableResult
    func newCustomer(name: String = "") -> Customer {
        let customer = Customer(name: name)
        data.customers.append(customer)
        sortCustomers()
        return customer
    }

    @MainActor
    func deleteCustomer(id: UUID) {
        commitHistory()
        defer { commitHistory() }
        let deleted = data.customers.filter { $0.id == id }
        data.customers.removeAll { $0.id == id }
        for index in data.projects.indices where data.projects[index].customerID == id {
            data.projects[index].customerID = nil
        }
        for index in data.invoices.indices where data.invoices[index].customerID == id {
            data.invoices[index].customerID = nil
        }
        // A tombstone, not just an absence: "missing here, present there" is
        // otherwise indistinguishable from "new there", and the next merge
        // would bring the customer straight back.
        CustomerSync.shared.recordDeletions(of: deleted)
        syncCustomers()
    }

    /// What deleting a customer takes away, for the question asked first.
    func customerDeletionWarning(id: UUID) -> String {
        func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        let billed = data.invoices.filter { $0.customerID == id && !$0.isTrashed }
        let issued = billed.filter { $0.status != .draft }.count
        let projects = data.projects.filter { $0.customerID == id }.count
        var parts: [String] = []
        if !billed.isEmpty {
            parts.append("\(count(billed.count, "invoice")) will have an empty Bill To"
                         + (issued > 0 ? ", including \(issued) already sent or paid." : "."))
        }
        if projects > 0 { parts.append("\(count(projects, "project")) will have no client.") }
        return parts.isEmpty ? "No invoices or projects use this customer." : parts.joined(separator: " ")
    }

    // MARK: - Customer sync

    /// Merges the iCloud copy into ours and writes the union back. Safe to
    /// call often: it is a no-op unless syncing is on and iCloud Drive exists.
    @MainActor
    func syncCustomers() {
        guard let merged = CustomerSync.shared.sync(local: data.customers) else { return }
        var next = data
        next.customers = merged
        next.followMerges()
        guard next != data else { return }
        // Not an edit the user made, so it isn't an undo step. The steps there
        // already get the same change, or undoing an unrelated edit would throw out
        // a customer who has just arrived from the other Mac.
        commitHistory()
        let old = Dictionary(data.customers.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let kept = Set(merged.map(\.id))
        let removed = Set(old.keys).subtracting(kept)
        let added = merged.filter { old[$0.id] == nil }
        let changed = Dictionary(merged.filter { old[$0.id] != nil && old[$0.id] != $0 }.map { ($0.id, $0) },
                                 uniquingKeysWith: { $1 })
        func synced(_ snapshot: AppData) -> AppData {
            var snapshot = snapshot
            snapshot.customers.removeAll { removed.contains($0.id) }
            snapshot.customers = snapshot.customers.map { changed[$0.id] ?? $0 }
            let present = Set(snapshot.customers.map(\.id))
            snapshot.customers += added.filter { !present.contains($0.id) }
            snapshot.followMerges()
            return snapshot
        }
        undoStack = undoStack.map(synced)
        redoStack = redoStack.map(synced)
        isApplyingHistory = true
        data = next
        isApplyingHistory = false
    }

    /// Undo, redo and restore swap in customers with their old edit times, and
    /// a sync would take iCloud's newer copy or deletion over them. Marks what
    /// they changed as changed now.
    @MainActor
    private func markCustomersChanged(since before: [Customer]) {
        let old = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        isApplyingHistory = true
        defer { isApplyingHistory = false }
        for index in data.customers.indices {
            var now = data.customers[index]
            let was = old[now.id]
            now.updatedAt = was?.updatedAt
            if now != was {
                data.customers[index].updatedAt = CustomerSync.shared.nextChange(for: was ?? data.customers[index])
            }
        }
    }

    /// Picks up edits made on another Mac while this one was open.
    @MainActor
    func startWatchingCustomerSync() {
        CustomerSync.shared.startWatching { [weak self] in
            self?.syncCustomers()
        }
    }

    func customer(id: UUID?) -> Customer? {
        guard let id else { return nil }
        return data.customers.first { $0.id == id }
    }

    func binding(customerID: UUID) -> Binding<Customer>? {
        guard data.customers.contains(where: { $0.id == customerID }) else { return nil }
        return Binding(
            get: { [weak self] in
                self?.data.customers.first { $0.id == customerID } ?? Customer()
            },
            set: { [weak self] newValue in
                guard let self,
                      let idx = self.data.customers.firstIndex(where: { $0.id == customerID }) else { return }
                guard self.data.customers[idx] != newValue else { return }
                var stamped = newValue
                stamped.updatedAt = Date()   // so iCloud can tell which copy is newer
                self.data.customers[idx] = stamped
            }
        )
    }

    func sortCustomers() {
        data.customers.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func invoices(for customerID: UUID) -> [Invoice] {
        data.invoices.filter { $0.customerID == customerID && !$0.isTrashed }
    }

    // MARK: - Catalog

    @discardableResult
    func newCatalogItem() -> CatalogItem {
        let item = CatalogItem(title: "New item")
        data.catalog.append(item)
        return item
    }

    func binding(catalogItemID: UUID) -> Binding<CatalogItem>? {
        guard data.catalog.contains(where: { $0.id == catalogItemID }) else { return nil }
        return Binding(
            get: { [weak self] in
                self?.data.catalog.first { $0.id == catalogItemID } ?? CatalogItem()
            },
            set: { [weak self] newValue in
                guard let self,
                      let idx = self.data.catalog.firstIndex(where: { $0.id == catalogItemID }) else { return }
                self.data.catalog[idx] = newValue
            }
        )
    }

    // MARK: - Backup

    /// Backups leave payment details out by default: a backup file is the
    /// easiest thing in the world to email to the wrong person.
    func exportBackup(to url: URL, includePaymentDetails: Bool = false) throws {
        saveNow()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(includePaymentDetails ? data : scrubbedForDisk())
            .write(to: url, options: .atomic)
    }

    /// Reads a backup without touching anything. `AppData` fills in whatever is
    /// missing, so without the check any JSON file at all would "restore" as an
    /// empty app. Every backup ever written has these two.
    static func readBackup(from url: URL) throws -> AppData {
        let raw = try Data(contentsOf: url)
        guard let json = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              json["business"] is [String: Any], json["invoices"] is [Any]
        else { throw BackupError.notABackup }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return try decoder.decode(AppData.self, from: raw) } catch { throw BackupError.damaged }
    }

    /// Keeps what a restore is about to replace: data.json as it would be saved
    /// now, and the vault still encrypted. If it can't be kept, nothing is replaced.
    private func keepCopyBeforeRestore() throws {
        guard !AppStore.isUICheck else { return }
        // An unreadable data.json was already copied at launch, and what is in
        // memory then isn't the user's data.
        if let unreadableFile {
            guard unreadableFile.copy == nil else { return }
            try FileManager.default.copyItem(at: fileURL, to: AppStore.asideURL(for: fileURL, label: "before-restore"))
            return
        }
        saveNow()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(diskCopy(sealed: !secretsUnprotected))
                .write(to: AppStore.asideURL(for: fileURL, label: "before-restore"), options: .atomic)
            let vault = PaymentVault.shared.vaultURL
            if FileManager.default.fileExists(atPath: vault.path) {
                try FileManager.default.copyItem(at: vault, to: AppStore.asideURL(for: vault, label: "before-restore"))
            }
        } catch { throw BackupError.noSafetyCopy(error.localizedDescription) }
    }

    @MainActor
    func importBackup(from url: URL) throws { try restore(AppStore.readBackup(from: url)) }

    /// Replaces everything with a backup, as one undo step.
    @MainActor
    func restore(_ restored: AppData) throws {
        try keepCopyBeforeRestore()
        commitHistory()
        let hadNothingToUndoTo = unreadableFile != nil
        // A restore is an explicit user action, long after launch: the vault is
        // already open and the Keychain read is warm.
        let contents = PaymentVault.shared.load()
        let status = PaymentVault.shared.status
        let backedUp = AppStore.secrets(in: restored)
        // Restoring is the user's own choice of file, so where the vault has
        // nothing for a record the backup's details are used. Where the vault
        // can't be trusted, `resolve` decides, as at launch.
        let resolution = status == .verified
            ? VaultResolution(use: contents.filled(from: backedUp))
            : VaultResolution.resolve(status: status, vault: contents, plaintext: backedUp)
        unreadableFile = nil   // replaced on purpose; a copy was kept
        setAsideDetails = resolution.setAside
        let customers = data.customers
        data = AppStore.replacingSecrets(in: restored, with: resolution.use)
        markCustomersChanged(since: customers)
        vaultStatus = status
        secretsLoaded = true
        if notice == .unreadableData { notice = nil }
        if !setAsideDetails.isEmpty { raise(.vaultTrouble) }
        commitHistory()
        if hadNothingToUndoTo {
            // Undo would swap the backup for the blank app shown until now.
            undoStack.removeAll()
            redoStack.removeAll()
            refreshHistoryFlags()
        }
        saveNow()
    }
}

enum BackupError: LocalizedError, Equatable {
    case notABackup, damaged, noSafetyCopy(String)

    var errorDescription: String? {
        switch self {
        case .notABackup: "This file isn't an InvoiceGen backup."
        case .damaged: "This backup is damaged and can't be read."
        case .noSafetyCopy(let reason): "Your current data couldn't be copied first, so nothing was replaced. \(reason)"
        }
    }
}

private extension Customer {
    mutating func apply(_ address: ContractImport.Address) {
        addressLine1 = address.line1
        addressLine2 = address.line2
        city = address.city
        region = address.region
        postalCode = address.postalCode
    }
}
