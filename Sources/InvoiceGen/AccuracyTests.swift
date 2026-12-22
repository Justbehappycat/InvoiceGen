import SwiftUI
import AppKit

/// `--selftest-accuracy`: that a status and the money agree, that a genuine
/// invoice is never called tampered whatever its number looks like, and that
/// deleting a customer leaves nothing pointing at them.
@MainActor
enum AccuracyTests {
    private static var failures = 0

    private static func check(_ label: String, _ ok: Bool, _ detail: String = "") {
        print("  \(ok ? "ok  " : "FAIL") \(label)\(ok || detail.isEmpty ? "" : " — \(detail)")")
        if !ok { failures += 1 }
    }

    static func run() -> Int32 {
        status(); toolbar(); documents(); barcodes(); customers()
        print(failures == 0 ? "all accuracy checks passed" : "\(failures) FAILED")
        return failures == 0 ? 0 : 1
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func launch() -> AppStore {
        let store = AppStore()
        let deadline = Date().addingTimeInterval(10)
        while !store.secretsLoaded, Date() < deadline { spin(0.01) }
        store.data.invoices = [invoice("11")]
        store.data.invoices[0].status = .sent
        store.data.invoices[0].dueDate = Date().addingTimeInterval(-40 * 86400)
        store.commitHistory()
        return store
    }

    private static func invoice(_ number: String) -> Invoice {
        var invoice = Invoice()
        invoice.number = number
        invoice.items = [LineItem(title: "Edit", details: "", quantity: 2, price: 150)]
        return invoice
    }

    // MARK: Paid

    private static func status() {
        print("status and amounts:")
        let store = launch(), id = store.data.invoices[0].id
        var now: Invoice { store.data.invoices[0] }
        store.setStatus(.paid, on: id)
        check("Paid leaves nothing due", now.amountDue == 0 && !now.isOverdue)
        store.setStatus(.sent, on: id)
        check("back to Sent, all of it is due and overdue", now.amountDue == 300 && now.isOverdue)
        store.setStatus(.paid, on: Set([id])); store.setStatus(.draft, on: Set([id]))
        check("the same for several at once", now.amountDue == 300)

        store.data.invoices[0].amountPaid = 100
        store.setStatus(.sent, on: id)
        check("a deposit survives Draft to Sent", now.amountPaid == 100)
        store.commitHistory()
        store.setStatus(.paid, on: id)
        store.undo()
        check("Undo after Paid brings a deposit back", now.amountPaid == 100 && now.status == .sent)
        store.data.invoices[0].status = .paid
        store.setStatus(.sent, on: id)
        check("a part payment on a Paid invoice is kept", now.amountPaid == 100)
    }

    private static func toolbar() {
        let store = launch(), focus = AppFocus()
        focus.invoiceID = store.data.invoices[0].id
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 1300, height: 760),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingController(
            rootView: ContentView().environmentObject(store).environmentObject(focus))
        if #available(macOS 14, *) { host.sceneBridgingOptions = .all }
        window.contentViewController = host
        window.setContentSize(NSSize(width: 1300, height: 760))
        window.orderFront(nil)
        spin(1.5)
        func popups(_ view: NSView) -> [NSPopUpButton] {
            (view as? NSPopUpButton).map { [$0] } ?? view.subviews.flatMap(popups)
        }
        let root = window.contentView?.superview
        let menu = root.map(popups)?.first { $0.itemTitles == ["Draft", "Sent", "Paid"] }
        if let menu {
            menu.menu?.performActionForItem(at: 2)
            spin(0.3)
            check("choosing Paid in the toolbar pays it in full",
                  store.data.invoices[0].status == .paid && store.data.invoices[0].amountDue == 0,
                  "\(store.data.invoices[0].status), \(store.data.invoices[0].amountDue) due")
        } else {
            // The current macOS look draws the menu without an NSPopUpButton,
            // and opening it would wait for a click. `--selftest-ui` checks it
            // is there; the build without that look chooses from it, above.
            print("  skipped: choosing Paid in the toolbar (this look has no menu to drive)")
        }
        window.orderOut(nil)
        window.contentViewController = nil
        spin(0.5)
    }

    // MARK: Verification

    private static let salt = Data(repeating: 0x2A, count: 16)
    private static let key = Verification.cachedKey(passphrase: "sample passphrase", salt: salt)!

    private static func documents() {
        print("PDFs with unusual invoice numbers:")
        var business = BusinessProfile()
        business.name = "Northwind Studio LLC"
        business.verificationSalt = salt
        business.verificationPassphrase = "sample passphrase"
        var customer = Customer()
        customer.name = "Harbour Coffee Roasters"
        customer.addressLine1 = "12 Example Street"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ig-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        func check(_ invoice: Invoice, signedAs original: Invoice? = nil, records: [Invoice],
                   bars: Bool = false) -> PDFVerificationReport {
            let code = original.map { Verification.code(for: $0, key: key) }
            try? PDFExporter.makePDFData(invoice: invoice, customer: customer, business: business,
                                         verificationCodeOverride: code)?.write(to: url)
            return PDFVerifier.verify(url: url, key: key, invoices: records, readsBars: bars)
        }

        for number in ["11", "INV 11", "2026/11", "INV_11", "INV  11", "Größe #7", "A-1-2", "INV-2026-0011",
                       "2026/HARBOUR/COMMERCIAL-EDIT 0011"] {
            for po in ["", "PO 9"] {
                var real = invoice(number)
                real.poNumber = po
                let held = check(real, records: [real])
                // Without our copy, two spaces can't be told from one.
                let alone = check(real, records: [])
                AccuracyTests.check("\"\(number)\"\(po.isEmpty ? "" : " with a P.O.") is genuine",
                                    held.verdict == .genuine && held.recordFound
                                        && (alone.verdict == .genuine || number.contains("  ")),
                                    "\(held.verdict), \(alone.verdict) without our copy")
            }
        }
        let whole = invoice("INV_11 B")
        AccuracyTests.check("and with the bars read as well",
                            check(whole, records: [whole], bars: true).verdict == .genuine)
        let long = invoice("PROJECT 2026 HARBOUR 11")
        AccuracyTests.check("a long one that wraps is genuine",
                            check(long, records: [long]).verdict == .genuine)
        customer.city = "Testville"
        customer.email = "a@example.com"
        AccuracyTests.check("one the page cuts short can't be checked, rather than tampered",
                            check(long, records: [long]).verdict == .unreadable)

        for (from, to) in [("11", "12"), ("11", "112"), ("INV 11", "INV 12"), ("INV 11", "INV 11 B"),
                           ("2026/11", "2026/12"), ("INV_11", "INV_12")] {
            let real = invoice(from)
            var forged = real
            forged.number = to
            let verdict = check(forged, signedAs: real, records: [real]).verdict
            AccuracyTests.check("\(from) changed to \(to) is never genuine",
                                verdict == .tampered || (from == "INV_11" && verdict == .unreadable), "\(verdict)")
        }
        let real = invoice("INV 11")
        var dearer = real
        dearer.items[0].price = 950
        AccuracyTests.check("INV 11 with a raised total is tampered",
                            check(dearer, signedAs: real, records: [real]).verdict == .tampered)
        var twin = real
        twin.id = UUID(); twin.items[0].price = 20
        AccuracyTests.check("two invoices with one number: the right one is compared",
                            check(real, records: [twin, real]).verdict == .genuine)
        AccuracyTests.check("the result says payment details aren't covered",
                            Verification.notCovered.contains("Payment details"))
    }

    private static func barcodes() {
        print("scanned barcodes:")
        var data = AppData()
        data.invoices = [invoice("10"), invoice("INV 2026-0011"), invoice("DRAFT")]
        for item in data.invoices {
            let code = Verification.code(for: item, key: key)
            let scan = Verification.barcodePayload(for: code)
            let expected = Verification.Result.valid(invoiceID: item.id, number: item.number)
            check("\(item.number): the bars and the code both find it",
                  Verification.verify(scan + "\r", in: data, key: key) == expected
                    && Verification.verify(code.lowercased(), in: data, key: key) == expected)
        }
        let scan = Verification.barcodePayload(for: Verification.code(for: data.invoices[0], key: key))
        data.invoices[0].items[0].price = 151
        check("an invoice changed since is a mismatch", Verification.verify(scan, in: data, key: key) == .mismatch(number: "10"))
        check("a number we don't have is unknown",
              Verification.verify("0077" + scan.suffix(8), in: data, key: key) == .unknownInvoice(number: "77"))
        check("too few digits isn't a code", Verification.verify("12345678", in: data, key: key) == .malformed)
    }

    // MARK: Customers

    private static func customers() {
        print("deleting a customer:")
        let store = launch()
        let customer = store.newCustomer(name: "Harbour")
        store.data.invoices[0].customerID = customer.id
        var draft = invoice("12"); draft.customerID = customer.id
        var trashed = invoice("13"); trashed.customerID = customer.id; trashed.deletedAt = Date()
        store.data.invoices += [draft, trashed]
        let project = store.newProject(customerID: customer.id)
        store.commitHistory()
        let before = store.data
        let warning = store.customerDeletionWarning(id: customer.id)
        check("the question counts what loses them", warning == "2 invoices will have an empty Bill To, "
              + "including 1 already sent or paid. 1 project will have no client.", warning)
        store.deleteCustomer(id: customer.id)
        check("nothing still points at them", store.data.projects.first { $0.id == project.id }?.customerID == nil
              && store.data.invoices.allSatisfy { $0.customerID == nil })
        store.undo()
        check("one Undo brings back the customer and every link", store.data == before)
    }
}
