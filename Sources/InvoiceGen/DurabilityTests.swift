import SwiftUI
import AppKit

/// `--selftest-durability`: that a failed save is noticed and retried, and that
/// two Macs sharing customers never lose one. "iCloud" is a throwaway folder,
/// and the second Mac is a second store with its own data file.
@MainActor
enum DurabilityTests {
    private static var failures = 0
    private static let files = FileManager.default
    private static let root = files.temporaryDirectory.appendingPathComponent("ig-durability-\(UUID().uuidString)")
    private static var sync: CustomerSync { .shared }
    private static var shared: URL { sync.fileURL! }

    private static func check(_ label: String, _ ok: Bool, _ detail: String = "") {
        print("  \(ok ? "ok  " : "FAIL") \(label)\(ok || detail.isEmpty ? "" : " — \(detail)")")
        if !ok { failures += 1 }
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    static func run() -> Int32 {
        try! files.createDirectory(at: root, withIntermediateDirectories: true)
        check("a self-test never syncs by default", !sync.isActive)
        saving(); banner(); syncing(); unreadable()
        try? files.removeItem(at: root)
        print(failures == 0 ? "all durability checks passed" : "\(failures) FAILED")
        return failures == 0 ? 0 : 1
    }

    private static func mac(_ name: String) -> AppStore {
        let folder = root.appendingPathComponent(name + "-" + UUID().uuidString)
        try! files.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = AppStore(fileURL: folder.appendingPathComponent("data.json"))
        let deadline = Date().addingTimeInterval(10)
        while !store.secretsLoaded, Date() < deadline { spin(0.01) }
        store.data.customers = []
        store.commitHistory()
        return store
    }

    // MARK: Saving

    /// A folder that can't be written stands in for a full disk.
    private static func lock(_ store: AppStore, _ locked: Bool) {
        try! files.setAttributes([.posixPermissions: locked ? 0o500 : 0o700],
                                 ofItemAtPath: store.storageURL.deletingLastPathComponent().path)
    }

    private static func onDisk(_ store: AppStore, _ text: String) -> Bool {
        (try? String(contentsOf: store.storageURL, encoding: .utf8))?.contains(text) == true
    }

    private static func saving() {
        print("a save that fails:")
        let store = mac("saving")
        store.saveRetryDelay = .milliseconds(300)
        store.saveNow()
        check("no problem while saving works", store.saveProblem == nil)
        lock(store, true)
        store.data.business.name = "Typed on a full disk"
        spin(0.6)
        check("is reported", store.saveProblem != nil && !onDisk(store, "Typed on a full disk"))
        spin(0.5)
        check("stays reported while it keeps failing", store.saveProblem != nil)
        lock(store, false)
        spin(0.6)
        check("is retried without another edit, then clears",
              store.saveProblem == nil && onDisk(store, "Typed on a full disk"))

        store.saveRetryDelay = .seconds(60)
        lock(store, true)
        store.data.business.name = "Typed before quitting"
        spin(0.6)
        lock(store, false)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        check("is tried once more on quitting", onDisk(store, "Typed before quitting"))
    }

    private static func banner() {
        let store = mac("banner"), focus = AppFocus()
        store.saveRetryDelay = .seconds(60)
        focus.invoiceID = store.data.invoices.first?.id
        func editorTop() -> CGFloat? {
            let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 1300, height: 760),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingController(rootView: ContentView().environmentObject(store).environmentObject(focus))
            host.sizingOptions = []
            window.contentViewController = host
            window.setContentSize(NSSize(width: 1300, height: 760))
            window.orderFront(nil)
            spin(1)
            func scrolls(_ view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
            }
            let tops = scrolls(host.view).map { $0.convert($0.bounds, to: nil) }
                .filter { $0.minX > 200 }.map { host.view.frame.height - $0.maxY }
            window.orderOut(nil)
            window.contentViewController = nil
            spin(0.5)
            return tops.min()
        }
        let without = editorTop()
        lock(store, true)
        store.data.business.name = "Unsaved"
        store.saveNow()
        let with = editorTop()
        lock(store, false)
        check("a banner appears above the editor and leaves it in place",
              (with ?? 0) - (without ?? 0) > 20 && (with ?? 0) - (without ?? 0) < 60, "\(without ?? -1), \(with ?? -1)")
        store.saveNow()
    }

    // MARK: Two Macs

    private static func startSync() {
        sync.selfTestFolder = root.appendingPathComponent("iCloud-" + UUID().uuidString)
    }

    private static func names(_ store: AppStore) -> [String] { store.data.customers.map(\.name).sorted() }

    private static func stopSync() {
        sync.selfTestFolder = nil
    }

    private static func syncing() {
        print("two Macs:")
        let a = mac("a"), b = mac("b")
        spin(0.6)   // the sample customer's own saves, before there is a folder to share it in
        startSync(); defer { stopSync() }
        let harbour = a.newCustomer(name: "Harbour")
        a.commitHistory(); a.syncCustomers(); b.syncCustomers()
        check("a customer added on one reaches the other", names(b) == ["Harbour"])

        // An atomic write makes a new file, even with the same bytes in it.
        func fileNumber() -> Int? {
            (try? files.attributesOfItem(atPath: shared.path))?[.systemFileNumber] as? Int
        }
        let written = fileNumber()
        a.syncCustomers(); b.syncCustomers(); a.syncCustomers()
        check("syncing with nothing new writes nothing",
              written != nil && written == fileNumber() && !sync.hasRemoteChanges())

        a.deleteCustomer(id: harbour.id)
        b.syncCustomers()
        check("a deletion reaches the other", names(b).isEmpty)
        a.undo()
        a.syncCustomers(); b.syncCustomers(); a.syncCustomers()
        check("undoing it sticks on both", names(a) == ["Harbour"] && names(b) == ["Harbour"],
              "\(names(a)) \(names(b))")
        a.redo()
        a.syncCustomers(); b.syncCustomers(); a.syncCustomers()
        check("and so does redoing it", names(a).isEmpty && names(b).isEmpty)
        a.undo(); a.syncCustomers(); b.syncCustomers()

        // B has its own invoice for a customer A merges away.
        let twin = a.newCustomer(name: "Harbour, LLC")
        a.commitHistory(); a.syncCustomers(); b.syncCustomers()
        var billed = Invoice(); billed.number = "77"; billed.customerID = twin.id
        b.data.invoices.append(billed)
        b.commitHistory()
        a.mergeCustomer(twin.id, into: harbour.id)
        b.syncCustomers(); a.syncCustomers()
        check("a merge reaches the other, and its invoices follow", names(a) == ["Harbour"] && names(b) == ["Harbour"]
              && b.data.invoices.first { $0.number == "77" }?.customerID == harbour.id, "\(names(a)) \(names(b))")
        a.undo()
        a.syncCustomers(); b.syncCustomers(); a.syncCustomers()
        check("undoing a merge brings the customer back on both", names(a).count == 2 && names(b).count == 2)
        a.deleteCustomer(id: twin.id)
        a.syncCustomers(); b.syncCustomers()
        b.data.invoices.removeAll { $0.number == "77" }
        b.commitHistory()

        a.binding(customerID: harbour.id)?.wrappedValue.city = "Typo"
        a.commitHistory(); a.syncCustomers()
        a.undo(); a.syncCustomers(); b.syncCustomers(); a.syncCustomers()
        check("undoing an edit sticks on both",
              a.data.customers.first?.city == "" && b.data.customers.first?.city == "")

        a.data.business.name = "Something else"
        a.commitHistory()
        b.newCustomer(name: "Orchard")
        b.commitHistory(); b.syncCustomers(); a.syncCustomers()
        check("a customer arriving isn't an undo step", names(a) == ["Harbour", "Orchard"])
        a.undo(); a.syncCustomers(); b.syncCustomers()
        check("undoing an earlier edit keeps them, on both",
              a.data.business.name != "Something else" && names(a) == ["Harbour", "Orchard"]
                && names(b) == ["Harbour", "Orchard"], "\(names(a)) \(names(b))")

        let backup = root.appendingPathComponent("backup.json")
        try! a.exportBackup(to: backup)
        a.deleteCustomer(id: harbour.id)
        a.syncCustomers(); b.syncCustomers()
        try! a.importBackup(from: backup)
        a.syncCustomers(); b.syncCustomers(); a.syncCustomers()
        check("a restored customer stays after syncing",
              names(a) == ["Harbour", "Orchard"] && names(b) == ["Harbour", "Orchard"], "\(names(a)) \(names(b))")
        spin(0.6)
    }

    private static func unreadable() {
        print("an iCloud file that can't be read:")
        let store = mac("unreadable"), other = mac("other")
        spin(0.6)
        startSync(); defer { stopSync() }
        let harbour = store.newCustomer(name: "Harbour")
        store.newCustomer(name: "Orchard")
        store.commitHistory(); store.syncCustomers()
        let good = try! Data(contentsOf: shared)
        let damaged = Data("{ half a fi".utf8)
        try! damaged.write(to: shared)
        store.syncCustomers()
        store.newCustomer(name: "Later")
        store.deleteCustomer(id: harbour.id)
        spin(0.6)
        check("is never written over", (try? Data(contentsOf: shared)) == damaged)
        check("is reported, and local customers stay", sync.lastError != nil && names(store) == ["Later", "Orchard"])
        check("is looked at again", sync.hasRemoteChanges())
        try! good.write(to: shared)
        store.syncCustomers()
        other.syncCustomers()
        check("once readable, a deletion made meanwhile still counts",
              names(store) == ["Later", "Orchard"] && names(other) == ["Later", "Orchard"] && sync.lastError == nil,
              "\(names(store)) \(names(other))")

        try! files.removeItem(at: shared)
        let placeholder = shared.deletingLastPathComponent().appendingPathComponent(".customers.json.icloud")
        try! Data().write(to: placeholder)
        store.syncCustomers()
        check("one still in iCloud isn't taken for missing",
              !files.fileExists(atPath: shared.path) && sync.lastError != nil)
        try! files.removeItem(at: placeholder)
        store.syncCustomers()
        check("a missing one is created", files.fileExists(atPath: shared.path))
        spin(0.6)
    }
}
