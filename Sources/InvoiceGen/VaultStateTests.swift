import SwiftUI
import AppKit

/// `--selftest-vault-states`: every state the payment vault can open in, what
/// each does with details found in data.json, and what is on disk afterwards.
/// A "launch" is a new `AppStore`, which opens the vault the way the app does.
/// All of it on a throwaway folder and throwaway Keychain items.
@MainActor
enum VaultStateTests {
    private static var failures = 0
    private static var vault: PaymentVault { .shared }
    private static var dataURL: URL { AppStore.defaultFileURL() }
    private static let files = FileManager.default

    private static func check(_ label: String, _ ok: Bool) {
        print("  \(ok ? "ok  " : "FAIL") \(label)")
        if !ok { failures += 1 }
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func launch() -> AppStore {
        let store = AppStore()
        let deadline = Date().addingTimeInterval(10)
        while !store.secretsLoaded, Date() < deadline { spin(0.01) }
        return store
    }

    private static func method(_ account: String) -> PaymentMethod {
        var method = PaymentMethod.make(.bank)
        method.set("Account number", account)
        return method
    }

    private static func accounts(_ methods: [PaymentMethod]) -> [String] {
        methods.flatMap(\.fields).filter { $0.label == "Account number" }.map(\.value)
    }

    /// What the vault on disk holds, read without disturbing the running state.
    private static func sealed() -> VaultContents { PaymentVault().load() }
    private static func onDisk(_ text: String) -> Bool {
        (try? String(contentsOf: dataURL, encoding: .utf8))?.contains(text) == true
    }

    /// An empty folder and Keychain, then one saved business with REAL-111 on
    /// file for it and for its one invoice.
    private static func fresh() -> AppStore {
        Keychain.selfTestFault = .init()
        let folder = dataURL.deletingLastPathComponent()
        for file in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            try? files.removeItem(at: file)
        }
        Keychain.clearSelfTestItems()
        let store = launch()
        let real = method("REAL-111")
        store.data.business.name = "Test Business"
        store.data.business.paymentMethods = [real]
        for index in store.data.invoices.indices { store.data.invoices[index].paymentMethods = [real] }
        store.commitHistory()
        store.saveNow()
        return store
    }

    /// Edits data.json the way anything else on the Mac could.
    private static func inject(_ account: String) {
        guard var json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dataURL))) as? [String: Any],
              var business = json["business"] as? [String: Any],
              let raw = try? JSONEncoder().encode([method(account)]),
              let methods = try? JSONSerialization.jsonObject(with: raw) else { return check("inject", false) }
        business["paymentMethods"] = methods
        json["business"] = business
        try? JSONSerialization.data(withJSONObject: json).write(to: dataURL)
    }

    private static func corruptVault() {
        guard var bytes = try? Data(contentsOf: vault.vaultURL) else { return check("corrupt", false) }
        bytes[bytes.count / 2] ^= 1
        try? bytes.write(to: vault.vaultURL)
    }

    static func run() -> Int32 {
        // Belt and braces over the tripwire in defaultFileURL().
        guard dataURL.deletingLastPathComponent().path
                != AppStore.realDataURL().deletingLastPathComponent().path else { return 1 }
        policy(); verified(); opening(); empty(); keyUnavailable(); tampered()
        fingerprintFailure(); unreadableFile(); restoring(); quitting(); alerts(); banner()
        print(failures == 0 ? "all vault-state checks passed" : "\(failures) FAILED")
        return failures == 0 ? 0 : 1
    }

    private static func policy() {
        print("the policy on its own:")
        var held = VaultContents(), found = VaultContents()
        held.businessMethods = [method("REAL-111")]
        found.businessMethods = [method("OTHER-666")]
        typealias R = VaultResolution
        check("verified: vault used, the rest set aside",
              R.resolve(status: .verified, vault: held, plaintext: found) == R(use: held, setAside: found))
        check("verified: an identical copy isn't a warning",
              R.resolve(status: .verified, vault: held, plaintext: held) == R(use: held))
        check("empty: moved into a new vault",
              R.resolve(status: .empty, vault: .init(), plaintext: found) == R(use: found, adopt: true))
        check("key unavailable: used, not adopted",
              R.resolve(status: .keyUnavailable, vault: .init(), plaintext: found) == R(use: found))
        check("tampered: nothing used",
              R.resolve(status: .tampered(""), vault: .init(), plaintext: found) == R(setAside: found))
    }

    private static func verified() {
        print("verified:")
        var store = fresh()
        inject("OTHER-666")
        store = launch()
        check("the vault's details are used",
              accounts(store.data.business.paymentMethods) == ["REAL-111"]
                && accounts(store.data.invoices[0].paymentMethods) == ["REAL-111"])
        check("the injected ones are set aside", accounts(store.setAsideDetails.businessMethods) == ["OTHER-666"])
        check("and the user is told", store.notice == .detailsSetAside)
        store.data.business.name = "Edited"; store.saveNow()
        check("a save doesn't seal them", accounts(sealed().businessMethods) == ["REAL-111"])
        store = launch()
        check("the warning is back at the next launch", store.notice == .detailsSetAside)
        store.discardSetAsideDetails()
        check("discarding clears data.json", !onDisk("OTHER-666"))
        store = launch()
        check("and ends the warning", store.notice == nil && store.setAsideDetails.isEmpty)

        let before = try? Data(contentsOf: vault.vaultURL)
        store.data.business.name = "Edited again"; store.saveNow()
        check("a save with the same details leaves the vault file alone",
              before == (try? Data(contentsOf: vault.vaultURL)))

        Keychain.selfTestFault.keyUnreadable = true
        store.data.business.paymentMethods = [method("REAL-222")]; store.saveNow()
        check("a Keychain that drops out mid-session doesn't spill details", !onDisk("REAL-222"))
        Keychain.selfTestFault = .init()
        check("and the edit is sealed", accounts(sealed().businessMethods) == ["REAL-222"])

        // Deleting everything has to stick.
        store = fresh()
        store.data.business.paymentMethods = []
        for index in store.data.invoices.indices { store.data.invoices[index].paymentMethods = [] }
        store.saveNow()
        store = launch()
        check("deleted details stay deleted",
              store.vaultStatus == .verified && store.data.business.paymentMethods.isEmpty
                && store.data.invoices.allSatisfy { $0.paymentMethods.isEmpty })
        inject("OTHER-666")
        store = launch()
        check("an emptied vault still doesn't adopt injected details",
              store.data.business.paymentMethods.isEmpty && store.notice == .detailsSetAside)

        // An edit made before the vault opens leaves an undo step with no
        // details in it.
        _ = fresh()
        Keychain.selfTestFault.readDelay = 0.3
        store = AppStore()
        store.data.business.name = "Typed early"; store.commitHistory()
        while !store.secretsLoaded { spin(0.01) }
        Keychain.selfTestFault = .init()
        store.undo()
        check("undo past the vault opening keeps the details",
              store.data.business.name == "Test Business"
                && accounts(sealed().businessMethods) == ["REAL-111"]
                && accounts(store.data.invoices[0].paymentMethods) == ["REAL-111"])
    }

    private static func opening() {
        print("while the vault is opening:")
        let store = fresh()
        corruptVault()
        let damaged = try? Data(contentsOf: vault.vaultURL)
        Keychain.selfTestFault.readDelay = 0.4
        let opening = AppStore()
        spin(0.1)
        store.data.business.paymentMethods = [method("REAL-999")]; store.saveNow()
        check("nothing can be saved over it", damaged == (try? Data(contentsOf: vault.vaultURL)))
        while !opening.secretsLoaded { spin(0.01) }
        check("so the damage is still found", opening.vaultStatus.isTrouble)
    }

    private static func empty() {
        print("empty:")
        _ = fresh()
        inject("LEGACY-333")
        _ = vault.reset()
        var store = launch()
        check("an older file's details move into a new vault",
              store.vaultStatus == .verified && accounts(sealed().businessMethods) == ["LEGACY-333"])
        check("and out of data.json", !onDisk("LEGACY-333"))
        check("invoices without their own get them",
              accounts(store.data.invoices[0].paymentMethods) == ["LEGACY-333"])

        store = fresh()
        let someVault = try! Data(contentsOf: vault.vaultURL)
        _ = vault.reset()
        try! someVault.write(to: vault.vaultURL)
        check("a vault file that appears later is not overwritten",
              !vault.save(VaultContents()) && someVault == (try? Data(contentsOf: vault.vaultURL)))
        _ = store
    }

    private static func keyUnavailable() {
        print("key unavailable:")
        _ = fresh()
        let original = try? Data(contentsOf: vault.vaultURL)
        Keychain.selfTestFault.keyUnreadable = true
        var store = launch()
        check("reported", store.vaultStatus == .keyUnavailable && store.notice == .vaultTrouble)
        check("nothing unverified to show yet", !store.showsUnverifiedDetails)
        store.data.business.paymentMethods = [method("TYPED-444")]; store.saveNow()
        check("details entered now show as unverified", store.showsUnverifiedDetails && store.secretsUnprotected)
        store = launch()
        check("still unverified after a relaunch",
              accounts(store.data.business.paymentMethods) == ["TYPED-444"] && store.showsUnverifiedDetails)

        Keychain.selfTestFault.keyUnreadable = false
        store.data.business.name = "Key is back"; store.saveNow()
        check("the key returning mid-session doesn't let a save through",
              original == (try? Data(contentsOf: vault.vaultURL)) && store.vaultStatus == .keyUnavailable)

        store = launch()
        check("relaunch: the vault's details win",
              store.vaultStatus == .verified && accounts(store.data.business.paymentMethods) == ["REAL-111"])
        check("the fallback ones are set aside", accounts(store.setAsideDetails.businessMethods) == ["TYPED-444"])
        store.data.business.name = "Saved again"; store.saveNow()
        let held = sealed()
        check("and never reach the vault",
              accounts(held.businessMethods + held.invoiceMethods.values.flatMap { $0 })
                .allSatisfy { $0 == "REAL-111" })

        Keychain.selfTestFault.keyUnreadable = true
        store = launch()
        store.data.business.paymentMethods = [method("TYPED-555")]; store.commitHistory()
        Keychain.selfTestFault.keyUnreadable = false
        store.retryVault()
        check("Try Again: same outcome without a relaunch",
              store.vaultStatus == .verified && accounts(store.data.business.paymentMethods) == ["REAL-111"]
                && accounts(sealed().businessMethods) == ["REAL-111"]
                && accounts(store.setAsideDetails.businessMethods) == ["TYPED-555"])
        store.undo()
        check("and undo can't bring them in", accounts(sealed().businessMethods) == ["REAL-111"])

        Keychain.selfTestFault.keyUnreadable = true
        store = launch()
        Keychain.selfTestFault.keyUnreadable = false
        check("starting a new vault works and keeps the old file",
              store.startNewVault(newKey: true) && store.vaultStatus == .verified && setAsideVaults() == 1)
    }

    private static func setAsideVaults() -> Int {
        ((try? files.contentsOfDirectory(atPath: dataURL.deletingLastPathComponent().path)) ?? [])
            .filter { $0.hasPrefix("vault.set-aside-") }.count
    }

    private static func tampered() {
        print("tampered:")
        _ = fresh()
        corruptVault(); inject("OTHER-666")
        let damaged = try? Data(contentsOf: vault.vaultURL)
        var store = launch()
        check("no details are used, not even data.json's",
              store.vaultStatus.isTrouble && store.data.business.paymentMethods.isEmpty
                && accounts(store.setAsideDetails.businessMethods) == ["OTHER-666"])
        store.data.business.name = "Edited"; store.saveNow()
        check("the damaged file is left as evidence", damaged == (try? Data(contentsOf: vault.vaultURL)))
        store.trustVaultFile()
        check("a file that doesn't decrypt can't be trusted", store.vaultStatus.isTrouble)
        check("a new vault can be started", store.startNewVault() && setAsideVaults() == 1)
        store = launch()
        check("and doesn't adopt what was set aside",
              store.vaultStatus == .verified && store.data.business.paymentMethods.isEmpty
                && store.notice == .detailsSetAside)

        store = fresh()
        let older = try! Data(contentsOf: vault.vaultURL)
        store.data.business.paymentMethods = [method("NEWER-777")]; store.saveNow()
        try! older.write(to: vault.vaultURL)
        store = launch()
        check("an older vault is refused", store.vaultStatus.isTrouble && store.data.business.paymentMethods.isEmpty)
        store.trustVaultFile()
        check("trusting it loads it at once",
              store.vaultStatus == .verified && accounts(store.data.business.paymentMethods) == ["REAL-111"])
        store.data.business.name = "Edited"; store.saveNow()
        check("and the next edit keeps it", accounts(sealed().businessMethods) == ["REAL-111"])
    }

    private static func fingerprintFailure() {
        print("fingerprint can't be written:")
        var store = fresh()
        Keychain.selfTestFault.fingerprintWriteFails = true
        store.data.business.paymentMethods = [method("REAL-888")]; store.saveNow()
        check("the save is reported as unprotected", store.secretsUnprotected)
        Keychain.selfTestFault = .init()
        store = launch()
        check("the next launch isn't a false alarm of tampering", store.vaultStatus == .verified)
        check("and the unsealed edit isn't lost", accounts(store.setAsideDetails.businessMethods) == ["REAL-888"])
    }

    private static func unreadableFile() {
        print("data.json can't be read:")
        for (name, bytes) in [("cut short", Data("{ \"invoices\": [ tru".utf8)),
                              ("an unknown status", Data("{\"invoices\":[{\"status\":\"void\"}]}".utf8))] {
            var store = fresh()
            let backup = dataURL.deletingLastPathComponent().appendingPathComponent("backup.json")
            try! store.exportBackup(to: backup)
            try! bytes.write(to: dataURL)
            let sealedBefore = try? Data(contentsOf: vault.vaultURL)
            store = launch()
            check("\(name): told, and no sample data",
                  store.notice == .unreadableData && store.data.invoices.isEmpty
                    && store.data.business.name != "Finecut Studio LLC")
            store.data.business.name = "Overwrite"
            spin(0.6); store.saveNow(); store.flushPendingSave()
            check("\(name): neither file is written",
                  bytes == (try? Data(contentsOf: dataURL)) && sealedBefore == (try? Data(contentsOf: vault.vaultURL)))
            store = launch()
            let copies = ((try? files.contentsOfDirectory(atPath: dataURL.deletingLastPathComponent().path)) ?? [])
                .filter { $0.hasPrefix("data.unreadable-") }
            check("\(name): one copy, however many launches", copies.count == 1)
            try? store.importBackup(from: backup)
            store = launch()
            check("\(name): restoring a backup gets going again",
                  store.data.business.name == "Test Business" && store.notice == nil
                    && accounts(store.data.invoices[0].paymentMethods) == ["REAL-111"])
        }
    }

    private static func restoring() {
        print("restoring a backup:")
        var store = fresh()
        let folder = dataURL.deletingLastPathComponent()
        func kept(_ prefix: String) -> [URL] {
            ((try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix(prefix + ".before-restore-") }
        }
        let outside = files.temporaryDirectory.appendingPathComponent("ig-restore-\(UUID().uuidString)")
        try! files.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: outside) }
        let backup = outside.appendingPathComponent("backup.json")
        try! store.exportBackup(to: backup)

        let before = store.data
        for (name, text) in [("an empty object", "{}"), ("another app's JSON", #"{"name":"x","invoices":3}"#),
                             ("a list", "[]"), ("half a file", String(try! String(contentsOf: backup, encoding: .utf8).prefix(400))),
                             ("a damaged invoice", #"{"business":{},"invoices":[7]}"#)] {
            let file = outside.appendingPathComponent("bad.json")
            try! Data(text.utf8).write(to: file)
            var refused = false
            do { try store.importBackup(from: file) } catch { refused = error is BackupError }
            check("\(name) is refused and changes nothing", refused && store.data == before && kept("data").isEmpty)
        }

        // Work done since the backup, with details only the vault holds.
        var extra = store.data.invoices[0]
        extra.id = UUID(); extra.number = "SINCE-BACKUP"; extra.paymentMethods = [method("LATER-222")]
        store.data.invoices.append(extra)
        let current = store.data
        let alert = RestorePrompt.confirmation(for: try! AppStore.readBackup(from: backup), store: store)
        check("the question says what is replaced, and Return cancels",
              alert.informativeText.contains("The backup has 1 invoice,") && alert.informativeText.contains("This Mac has 2 invoices,")
                && alert.buttons.map(\.title) == ["Replace", "Cancel"] && alert.buttons[1].keyEquivalent == "\r"
                && alert.buttons[0].keyEquivalent.isEmpty)

        try? store.importBackup(from: backup)
        check("the backup replaces the data", store.data.invoices.count == 1 && !onDisk("SINCE-BACKUP"))
        let copy = kept("data").first
        let copied = copy.flatMap { try? AppStore.readBackup(from: $0) }
        check("the replaced data is kept, unsaved edits included",
              kept("data").count == 1 && copied?.invoices.map(\.number).contains("SINCE-BACKUP") == true)
        check("without payment details in plain text",
              copy.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.contains("LATER-222") == false)
        check("and the vault is kept, encrypted", kept("vault").count == 1)
        store.undo()
        check("one undo brings everything back, payment details too", store.data == current)
        store = launch()
        check("and it is still there after a relaunch",
              store.data.invoices.count == 2 && accounts(store.data.invoices[1].paymentMethods) == ["LATER-222"])

        try! files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        let untouched = store.data
        var refused = false
        do { try store.importBackup(from: backup) } catch BackupError.noSafetyCopy { refused = true } catch {}
        try! files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        check("no room for a copy: nothing is replaced", refused && store.data == untouched)

        try! Data("{ broken".utf8).write(to: dataURL)
        store = launch()
        try? store.importBackup(from: backup)
        check("after an unreadable file, undo can't bring back a blank app",
              store.data.business.name == "Test Business" && !store.canUndo)
    }

    private static func quitting() {
        print("quitting:")
        let store = fresh()
        store.data.business.name = "Typed just before quitting"
        check("the edit is still waiting", !onDisk("Typed just before quitting"))
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        check("quit writes it", onDisk("Typed just before quitting"))
        let stamp = { (try? files.attributesOfItem(atPath: dataURL.path)[.modificationDate]) as? Date }
        let before = stamp()
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        check("with nothing waiting it writes nothing", before == stamp())
    }

    /// The real window, because the bug was in when it asked: a vault that
    /// opened after the window appeared never raised the alert.
    private static func alerts() {
        print("the alert, in a real window:")
        for delay in [0.0, 0.3, 1.0] {
            _ = fresh()
            corruptVault()
            Keychain.selfTestFault.readDelay = delay
            check("vault opens \(delay)s late: shown", alertShows())
        }
        _ = fresh()
        check("nothing wrong: not shown", !alertShows())
    }

    /// The banner once pushed the whole editor off the top of the window.
    private static func banner() {
        print("the unverified banner:")
        _ = fresh()
        Keychain.selfTestFault.keyUnreadable = true
        let store = launch()
        func editorTop() -> CGFloat? {
            let focus = AppFocus()
            focus.invoiceID = store.data.invoices[0].id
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
            // Distance from the window's top to the highest scroll area right of
            // the sidebar: the editor and the preview.
            let tops = scrolls(host.view).map { $0.convert($0.bounds, to: nil) }
                .filter { $0.minX > 200 }.map { host.view.frame.height - $0.maxY }
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
            window.contentViewController = nil
            spin(0.5)
            return tops.min()
        }
        let without = editorTop()
        store.data.business.paymentMethods = [method("TYPED-444")]
        let with = editorTop()
        guard let without, let with else { return check("editor found", false) }
        print("       (editor top: \(Int(without)) without, \(Int(with)) with)")
        check("moves the editor down by its own height, no more", with > without && with - without < 60)
    }

    private static func alertShows() -> Bool {
        let store = AppStore()
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 1120, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(
            rootView: ContentView().environmentObject(store).environmentObject(AppFocus()))
        window.orderFront(nil)
        while !store.secretsLoaded { spin(0.02) }
        let deadline = Date().addingTimeInterval(1.5)
        while window.attachedSheet == nil, Date() < deadline { spin(0.05) }
        let shown = window.attachedSheet != nil
        if !shown { print("       (vault status: \(store.vaultStatus))") }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.orderOut(nil)
        window.contentViewController = nil
        spin(0.5)   // this store's own delayed save, before the next case's files exist
        return shown
    }
}
