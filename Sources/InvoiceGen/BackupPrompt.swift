import AppKit

/// A backup is the easiest file in the world to mail to the wrong person, so
/// payment details are left out unless you say otherwise — and saying otherwise
/// costs an authentication.
@MainActor
enum BackupPrompt {
    static func run(store: AppStore) {
        let alert = NSAlert()
        alert.messageText = "Include payment details in the backup?"
        alert.informativeText = """
        Payment details are normally kept out of backups: the backup file is \
        plain JSON, unlike the encrypted vault they live in. Everything else \
        (invoices, customers, items, templates) is included either way.
        """
        alert.addButton(withTitle: "Exclude payment details")
        alert.addButton(withTitle: "Include them")
        alert.addButton(withTitle: "Cancel")

        let choice = alert.runModal()
        if choice == .alertThirdButtonReturn { return }

        if choice == .alertSecondButtonReturn {
            // Touch ID answers later, so the rest waits for it.
            PaymentLock.shared.unlock(reason: "include payment details in a backup") {
                save(store: store, includeSecrets: true)
            }
        } else {
            save(store: store, includeSecrets: false)
        }
    }

    private static func save(store: AppStore, includeSecrets: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "InvoiceGen-Backup-\(Fmt.fileDate(Date())).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.exportBackup(to: url, includePaymentDetails: includeSecrets)
        } catch {
            RestorePrompt.report("The backup wasn't saved.", error)
        }
    }
}

/// Restoring replaces everything, so it says what is in the file and what it
/// replaces, and waits for a yes.
@MainActor
enum RestorePrompt {
    static func run(store: AppStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let backup = try AppStore.readBackup(from: url)
            guard confirmation(for: backup, store: store).runModal() == .alertFirstButtonReturn else { return }
            try store.restore(backup)
        } catch {
            report("The backup wasn't restored.", error)
        }
    }

    static func confirmation(for backup: AppData, store: AppStore) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Replace all your data with this backup?"
        let current = store.unreadableFile == nil
            ? "This Mac has \(summary(store.data)). All of it will be replaced."
            : "It replaces the data file that couldn't be read."
        alert.informativeText = """
        The backup has \(summary(backup)).

        \(current)

        A copy of the current data is kept in the same folder as your data file.
        """
        let replace = alert.addButton(withTitle: "Replace")
        replace.hasDestructiveAction = true
        replace.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        return alert
    }

    static func summary(_ data: AppData) -> String {
        func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        return [count(data.invoices.count, "invoice"), count(data.customers.count, "customer"),
                count(data.projects.count, "project")].formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    static func report(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}
