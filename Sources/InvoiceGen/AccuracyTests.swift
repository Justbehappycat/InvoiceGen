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
        status(); toolbar(); documents(); barcodes(); customers(); merging(); payments(); reports()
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

    // MARK: Merging

    private static func merging() {
        print("merging customers:")
        func named(_ name: String) -> Customer { var c = Customer(); c.name = name; return c }
        func alike(_ a: String, _ b: String) -> Bool { named(a).looksLike(named(b)) }
        check("a comma, case or full stops don't make another client", alike("Orchard Film, LLC", "orchard film L.L.C."))
        check("nor does a missing LLC", alike("Orchard Film", "Orchard Film LLC"))
        check("different names and endings do", !alike("Orchard Film LLC", "Orchard Film Inc") && !alike("Orchard", "Harbour")
              && !alike("", "") && !alike("LLC", "Inc"))

        let store = launch()
        store.data.customers = []
        var keep = named("Orchard Film LLC"), other = named("Orchard Film, LLC")
        keep.contactName = "Producer"; keep.notes = "Net 30"
        other.contactName = "Sam Example"; other.email = "sam@example.com"; other.notes = "Prefers PDF"
        other.addressLine1 = "1 Sample St"; other.city = "Burbank"; other.mergedIDs = [UUID()]
        store.data.customers = [keep, other]
        store.data.invoices[0].customerID = other.id
        var mine = invoice("12"); mine.customerID = keep.id
        var trashed = invoice("13"); trashed.customerID = other.id; trashed.deletedAt = Date()
        store.data.invoices += [mine, trashed]
        let project = store.newProject(customerID: other.id)
        store.commitHistory()
        let before = store.data
        check("the pair is pointed out, until told otherwise", store.duplicateCustomers().count == 1
              && store.duplicateCustomers(except: AppStore.pairKey(other.id, keep.id)).isEmpty)
        store.mergeCustomer(other.id, into: keep.id, fromOther: [.contact])
        let one = store.data.customers.first
        check("one customer is left, with everything that pointed at either", store.data.customers.map(\.id) == [keep.id]
              && store.data.invoices.allSatisfy { $0.customerID == keep.id }
              && store.data.projects.first { $0.id == project.id }?.customerID == keep.id)
        check("blanks are filled, choices kept, and notes joined", one?.name == "Orchard Film LLC" && one?.contactName == "Sam Example"
              && one?.email == "sam@example.com" && one?.city == "Burbank" && one?.notes == "Net 30\n\nPrefers PDF")
        check("earlier merges are remembered too", one?.mergedIDs?.count == 2)
        store.undo()
        check("one Undo brings both back as they were", store.data == before)
        store.mergeCustomer(keep.id, into: keep.id)
        check("merging someone with themselves does nothing", store.data == before)

        var draft = ContractImport.Draft()
        draft.customerName = "Orchard Film L.L.C."
        store.importProject(from: draft)
        check("a contract finds the client despite the punctuation", store.data.customers.count == 2)

        print("invoices marked Paid with nothing recorded:")
        var old = AppData(), broken = invoice("30"), part = invoice("31"), sent = invoice("32")
        broken.status = .paid
        part.status = .paid; part.amountPaid = 100
        sent.status = .sent
        old.invoices = [broken, part, sent]
        func reread(_ data: AppData, asOld: Bool) -> [Invoice] {
            var json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(data)) as! [String: Any]
            if asOld { json["paidAmountsChecked"] = nil }
            return try! JSONDecoder().decode(AppData.self, from: JSONSerialization.data(withJSONObject: json)).invoices
        }
        let fixed = reread(old, asOld: true)
        check("one from an older version is settled, with no made-up date", fixed[0].amountDue == 0 && fixed[0].paidAt == nil)
        check("a part payment and an unpaid invoice are left alone", fixed[1].amountPaid == 100 && fixed[2].amountPaid == 0)
        check("and it is done only once", reread(old, asOld: false)[0].amountPaid == 0)
    }

    // MARK: Reports

    private static func payments() {
        print("payment dates:")
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        var i = invoice("1")
        i.status = .sent
        check("nothing paid has no payment date", i.paidAt == nil)
        i.amountPaid = 100
        check("a part payment is dated", i.paidAt != nil)
        i.paidAt = old
        i.amountPaid = 120
        check("correcting the amount keeps its date", i.paidAt == old)
        i.setStatus(.paid)
        check("settling the rest dates it that day", i.paidAt.map { abs($0.timeIntervalSinceNow) < 5 } == true)
        i.paidAt = old
        i.setStatus(.paid)
        check("marking Paid twice keeps the date", i.paidAt == old)
        let back = (try? JSONEncoder().encode(i)).flatMap { try? JSONDecoder().decode(Invoice.self, from: $0) }
        check("the date is saved and read back", back?.paidAt == old && back?.amountPaid == 300)
        i.setStatus(.sent)
        check("taking Paid back clears it", i.paidAt == nil && i.amountPaid == 0)

        var before = invoice("2")
        before.setStatus(.paid)
        var json = (try? JSONEncoder().encode(before)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        json["paidAt"] = nil
        var legacy = (try? JSONSerialization.data(withJSONObject: json)).flatMap { try? JSONDecoder().decode(Invoice.self, from: $0) }
        check("an invoice paid before dates were kept stays undated", legacy != nil && legacy?.paidAt == nil && legacy?.amountPaid == 300)
        legacy?.setStatus(.paid)
        check("and isn't given today's date by marking it Paid again", legacy?.paidAt == nil)
    }

    private static func reports() {
        print("reports:")
        let calendar = Calendar.current
        func on(_ y: Int, _ m: Int, _ d: Int) -> Date { calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 15))! }
        let now = on(2026, 6, 15)
        var ana = Customer(), ben = Customer()
        ana.name = "Ana"; ben.name = "=Ben, \"B\""
        func bill(_ number: String, _ amount: Decimal, _ who: Customer?, issued: Date, paid: Date?, code: String = "USD", part: Decimal? = nil) -> Invoice {
            var i = Invoice()
            i.number = number; i.customerID = who?.id; i.currencyCode = code
            i.items = [LineItem(title: "Edit", details: "", quantity: 1, price: amount, taxable: true)]
            i.issueDate = issued; i.dueDate = issued; i.status = .sent
            if let part { i.amountPaid = part; i.paidAt = paid } else if let paid { i.setStatus(.paid); i.paidAt = paid }
            return i
        }
        var data = AppData()
        data.customers = [ana, ben]
        var draft = bill("9", 5000, ana, issued: on(2026, 2, 1), paid: nil); draft.status = .draft
        var trashed = bill("10", 5000, ana, issued: on(2026, 2, 1), paid: on(2026, 2, 2)); trashed.deletedAt = now
        var archived = bill("4", 400, ben, issued: on(2024, 3, 1), paid: on(2024, 3, 31)); archived.archivedAt = now
        var undated = bill("5", 50, nil, issued: on(2026, 5, 1), paid: on(2026, 5, 1)); undated.paidAt = nil
        var taxed = bill("6", 200, ben, issued: on(2026, 4, 1), paid: nil)
        taxed.taxRate = 10; taxed.amountPaid = 110; taxed.paidAt = on(2026, 6, 15)
        data.invoices = [
            bill("1", 1000, ana, issued: on(2025, 12, 20), paid: on(2026, 1, 9)),   // billed one year, paid the next
            bill("2", 300, ana, issued: on(2025, 3, 1), paid: on(2025, 3, 11)),
            bill("3", 700, ben, issued: on(2025, 9, 1), paid: on(2025, 9, 11)),
            archived, undated, taxed,
            bill("7", 80, ana, issued: on(2026, 3, 1), paid: on(2026, 3, 2), code: "EUR"),
            draft, trashed]

        let ytd = Report(data: data, period: .yearToDate, now: now)
        check("money counts in the year it was paid", ytd.received == 1160, "\(ytd.received)")
        check("and an invoice in the year it was sent", ytd.invoiced == 270 && ytd.invoiceCount == 2, "\(ytd.invoiced)")
        check("what is still owed", ytd.owed == 110, "\(ytd.owed)")
        check("the tax share of a part payment", ytd.tax == 10, "\(ytd.tax)")
        check("paying clients leaves out invoices with nobody on them", ytd.payingClients == 2)
        check("days to pay uses settled, dated invoices", ytd.daysToPay == 20, "\(ytd.daysToPay ?? -1)")
        check("undated payments are counted and said", ytd.undated == 1 && ReportExport.notes(ytd).contains { $0.contains("1 payment has") })
        check("compared with the same dates last year", ytd.before == 300 && ytd.change()?.hasPrefix("Up 287%") == true, ytd.change() ?? "none")
        check("clients ranked by what they paid", ytd.clients.map(\.name) == ["Ana", ben.displayName, "No customer"])

        let y2025 = Report(data: data, period: .year(2025), now: now)
        check("a past year", y2025.received == 1000 && y2025.invoiced == 2000 && y2025.buckets.count == 12, "\(y2025.received), \(y2025.invoiced)")
        check("2024 includes what was archived", Report(data: data, period: .year(2024), now: now).received == 400)
        let year = Report(data: data, period: .twelveMonths, now: now)
        check("the last 12 months are 12 bars", year.buckets.count == 12 && year.received == 1860, "\(year.buckets.count), \(year.received)")
        let three = Report(data: data, period: .threeYears, now: now), all = Report(data: data, period: .all, now: now)
        check("three years and all time", three.buckets.count == 36 && three.received == 2560 && all.received == 2560)
        for r in [ytd, y2025, year, three, all] {
            check("\(r.period.short): bars and clients add up to the totals",
                  r.buckets.reduce(0) { $0 + $1.received } == r.received && r.buckets.reduce(0) { $0 + $1.invoiced } == r.invoiced
                  && r.clients.reduce(0) { $0 + $1.received } == r.received && r.clients.reduce(0) { $0 + $1.invoiced } == r.invoiced)
        }
        check("euros are reported on their own", Report(data: data, period: .yearToDate, currency: "EUR", now: now).received == 80
              && Report.currencies(data) == ["USD", "EUR"])
        check("years on offer", Report.pastYears(data, now: now) == [2025, 2024])
        check("periods survive being saved", (ReportPeriod.rolling + [.year(2024)]).allSatisfy { ReportPeriod(rawValue: $0.rawValue) == $0 }
              && ReportPeriod(rawValue: "junk") == nil)
        let nothing = Report(data: AppData(), period: .all, now: now)
        check("no invoices is an empty report, not a crash", nothing.isEmpty && nothing.change() == nil)

        let csv = ytd.csv(customers: data.customers, projects: [])
        check("the spreadsheet has a row per invoice", csv.components(separatedBy: "\r\n").count == ytd.invoices.count + 2)
        check("names can't break it or run as a formula", csv.contains("\"'=Ben, \"\"B\"\"\""), csv)
        let rows = (0..<80).map { ReportExport.Row.line("\($0)", [1]) }
        let pages = ReportExport.pages([.heading("A", [])] + rows + [.heading("B", [])] + rows)
        check("no heading is left alone at the foot of a page", pages.allSatisfy { if case .heading = $0.last { return false } else { return true } }
              && pages.joined().filter { if case .line = $0 { return true } else { return false } }.count == 160)
        check("and every page of a table has its headings", pages.allSatisfy { if case .heading = $0.first { return true } else { return false } })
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
