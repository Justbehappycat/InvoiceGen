import SwiftUI
import AppKit

/// `--selftest-ui`: the interface's regression suite.
///
/// Two kinds of check. Pure ones need no window: badge contrast measured
/// against this Mac's real selection colours, and the preview's zoom maths.
/// Window ones host the real ContentView offscreen in each major
/// configuration and inspect it through the accessibility tree -- the same
/// tree VoiceOver reads -- rather than by pixels, because pixels from an
/// offscreen window lie about materials and selection, while the tree's
/// names, help text and frames don't.
///
/// It runs in UI-check mode on an in-memory fixture: the Keychain is never
/// touched, nothing is saved, and the user's window-state preferences are
/// put back afterwards.
///
/// `--selftest-ui <dir>` also writes a PNG of each configuration to <dir>,
/// for looking at layout by eye.
enum UIRegression {
    private static var failures = 0
    private static var snapshotDirectory: String?

    private static func check(_ label: String, _ ok: Bool, _ detail: String = "") {
        print("  \(ok ? "ok  " : "FAIL") \(label)\(ok || detail.isEmpty ? "" : " — \(detail)")")
        if !ok { failures += 1 }
    }

    @MainActor
    static func run(snapshotDirectory: String?) -> Int32 {
        Self.snapshotDirectory = snapshotDirectory
        print("status badge contrast (WCAG AA, 4.5:1):")
        badgeContrast()
        print("preview zoom:")
        zoomMaths()

        let restore = UIShot.preservingWindowState()
        defer { restore() }
        installFixture()
        print("home:")
        homeSums()

        for config in configurations {
            print("\(config):")
            let (window, _) = UIShot.host(config)
            if let dir = snapshotDirectory {
                let name = config.name.replacingOccurrences(of: " ", with: "-")
                UIShot.writePNG(of: window, to: "\(dir)/\(name).png")
            }
            audit(window, config)
            window.orderOut(nil)
        }

        print("lines that go away mid-edit:")
        linesCanVanish(shots: snapshotDirectory)

        print(failures == 0 ? "all UI checks passed" : "\(failures) UI checks FAILED")
        return failures == 0 ? 0 : 1
    }

    /// What Home counts and in what order, worked out for a fixed day.
    private static func homeSums() {
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 13))!
        func day(_ n: Int) -> Date { calendar.date(byAdding: .day, value: n, to: now)! }
        func invoice(_ number: String, _ amount: Decimal, due: Int, _ status: InvoiceStatus, code: String = "USD") -> Invoice {
            var i = Invoice()
            i.number = number; i.items = [LineItem(title: "Work", quantity: 1, price: amount)]
            i.dueDate = day(due); i.status = status; i.currencyCode = code
            return i
        }
        var data = AppData()
        var part = invoice("2", 500, due: 3, .sent); part.amountPaid = 200
        var archived = invoice("7", 999, due: -5, .sent); archived.archivedAt = now
        var trashed = invoice("8", 999, due: -5, .sent); trashed.deletedAt = now
        let billed = invoice("9", 50, due: 60, .sent)
        data.invoices = [invoice("4", 70, due: -3, .draft), part, invoice("1", 100, due: -1, .sent),
                         invoice("3", 40, due: 20, .sent, code: "EUR"), invoice("5", 80, due: -9, .paid),
                         invoice("6", 25, due: 0, .sent), archived, trashed, billed]
        var project = Project()
        project.name = "Job"
        project.milestones = [Milestone(deliverable: "Soon", amount: 10, dueDate: day(14)),
                              Milestone(deliverable: "Far", amount: 10, dueDate: day(15)),
                              Milestone(deliverable: "Billed", amount: 10, dueDate: day(1)),
                              Milestone(deliverable: "Trashed bill", amount: 10, dueDate: day(2))]
        project.milestones[2].invoiceID = billed.id
        project.milestones[3].invoiceID = trashed.id
        data.projects = [project]
        let home = HomeSummary(data: data, now: now)
        check("owed is sent and unpaid, by currency",
              home.owed == [.init(code: "USD", amount: 475), .init(code: "EUR", amount: 40)], "\(home.owed)")
        check("due today is not overdue", home.overdue == [.init(code: "USD", amount: 100)], "\(home.overdue)")
        let steps = home.steps.map { step -> String in
            switch step {
            case .overdue(let i, let d): return "late\(i.number)/\(d)"
            case .bill(let m, _): return "bill \(m.deliverable)"
            case .dueSoon(let i, let d): return "soon\(i.number)/\(d)"
            case .draft(let i): return "draft\(i.number)"
            }
        }
        check("next up: late, then coming up by date, then drafts",
              steps == ["late1/1", "soon6/0", "bill Trashed bill", "soon2/3", "bill Soon", "draft4"], "\(steps)")
        check("the timeline leaves out what is past its end", home.marks.count == 7 && home.laterCount == 1,
              "\(home.marks.count), \(home.laterCount)")
        check("blocks never cover each other", HomeSummary.lanes(starts: [0, 10, 20, 30, 100], width: 92, count: 3) == [0, 1, 2, nil, 0])
        var customer = Customer()
        customer.contactName = "Dana Whitfield"
        let mail = InvoiceMail.body(.reminder, invoice: part, customer: customer, business: data.business)
        check("a reminder asks for what is left, not the total",
              mail.hasPrefix("Hi Dana,") && mail.contains("$300.00") && !mail.contains("$500.00"), mail)
    }

    /// A line row outlives its line for a moment: SwiftUI runs its
    /// disappearing work after the array has already shrunk. Reading the line
    /// by its old position then traps -- the crash 0.17.3 shipped with, on
    /// moving from a long invoice to a short one. If this regresses the suite
    /// does not fail politely: the process dies here.
    @MainActor
    private static func linesCanVanish(shots: String?) {
        let store = AppStore.shared
        let live = store.data.invoices.filter { !$0.isTrashed }
        guard let long = live.max(by: { $0.items.count < $1.items.count }),
              let short = live.first(where: { $0.items.count < long.items.count }) else {
            check("the fixture has a long and a short invoice", false); return
        }
        let focus = AppFocus()
        focus.invoiceID = long.id
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1340, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: ContentView(initialSection: .invoices)
            .environmentObject(store).environmentObject(focus))
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.6)) }
        settle()

        focus.invoiceID = short.id
        settle()
        check("moving from a \(long.items.count)-line invoice to a \(short.items.count)-line one", true)

        focus.invoiceID = long.id
        settle()
        if let i = store.data.invoices.firstIndex(where: { $0.id == long.id }) {
            store.data.invoices[i].items.removeLast(long.items.count - 1)
        }
        settle()
        check("removing lines from the open invoice", true)
        store.data.invoices = store.data.invoices.map { $0.id == long.id ? long : $0 }
        settle()

        // The other editable lists, each losing rows while it is on screen.
        func show(_ view: some View) {
            window.contentView = NSHostingView(rootView: view.environmentObject(store).environmentObject(focus))
            settle()
        }
        let saved = (store.data.catalog, store.data.templates)
        store.data.catalog = (1...4).map { n in var i = CatalogItem(); i.title = "Saved \(n)"; return i }
        store.data.templates = (1...4).map { n in var t = InvoiceTemplate(); t.name = "Template \(n)"; return t }
        show(CatalogView())
        store.data.catalog.removeFirst(3)
        store.data.templates.removeFirst(3)
        settle()
        check("removing saved items and templates", true)
        (store.data.catalog, store.data.templates) = saved

        store.data.projects[0].milestones = [Milestone(deliverable: "Part 1", amount: 100, dueDate: Date())]
        focus.projectID = store.data.projects[0].id
        show(ContentView(initialSection: .projects))
        func pickers(_ view: NSView) -> [NSDatePicker] {
            (view as? NSDatePicker).map { [$0] } ?? view.subviews.flatMap(pickers)
        }
        let target = Calendar.current.date(byAdding: .day, value: 40, to: Date())!
        if let picker = window.contentView.map(pickers)?.first {
            picker.dateValue = target
            picker.sendAction(picker.action, to: picker.target)
            settle()
        }
        check("changing a date in its field changes the payment", store.data.projects[0].milestones[0].dueDate == target)
        store.data.projects[0].milestones[0].dueDate = Date(timeIntervalSince1970: 0)
        settle()
        check("and the field follows the payment",
              window.contentView.map(pickers)?.first?.dateValue == Date(timeIntervalSince1970: 0))
        if let directory = shots { UIShot.writePNG(of: window, to: directory + "/schedule.png") }
        store.data.projects[0].milestones = []

        focus.invoiceID = long.id
        let app = AXUIElementCreateApplication(getpid())
        func taxable() -> Bool { find(in: app, { role, name, _ in role == "AXCheckBox" && name == "Taxable" }) != nil }
        let index = store.data.invoices.firstIndex { $0.id == long.id }!
        store.data.invoices[index].taxRate = 0
        show(ContentView(initialSection: .invoices))
        let without = taxable()
        store.data.invoices[index].taxRate = 8
        settle()
        check("Taxable is offered only on an invoice that charges tax", !without && taxable())
        if let directory = shots { UIShot.writePNG(of: window, to: directory + "/tax.png") }
        store.data.invoices[index].taxRate = 0

        store.data.invoices[index].issueDate = Date(timeIntervalSince1970: 1_790_000_000)
        store.data.invoices[index].dueDate = store.data.invoices[index].issueDate.addingTimeInterval(30 * 86_400)
        settle()
        if let dates = find(in: app, { role, name, _ in role == "AXButton" && name.hasPrefix("Dates:") && name.hasSuffix("Net 30") }) {
            check("the invoice editor has no date fields until Dates is opened", window.contentView.map(pickers)?.isEmpty == true)
            AXUIElementPerformAction(dates, kAXPressAction as CFString)
            settle()
            let popover = NSApp.windows.first { $0 !== window && $0.contentView.map(pickers)?.count == 2 }
            check("Dates opens both dates", popover != nil)
            if let popover, let directory = shots { UIShot.writePNG(of: popover, to: directory + "/dates.png") }
            if let due = popover?.contentView.map(pickers)?.last {
                due.dateValue = store.data.invoices[index].issueDate.addingTimeInterval(-86_400)
                due.sendAction(due.action, to: due.target)
                settle()
            }
            check("and a due date before the invoice date is said on the closed line",
                  find(in: app, { _, name, _ in name.hasPrefix("Dates:") && name.contains("before the invoice date") }) != nil)
            popover?.close()
            settle()
        } else { check("the Dates line was found", false) }

        // Home, with enough going on to see it work.
        let before = store.data
        func press(_ name: String) -> Bool {
            guard let button = find(in: app, { role, n, _ in role == "AXButton" && n.hasPrefix(name) }) else { return false }
            AXUIElementPerformAction(button, kAXPressAction as CFString)
            settle()
            return true
        }
        let names = ["Harbour Coffee", "Pine Street Films", "Juniper Audio"].map { name -> Customer in
            var c = Customer(); c.name = name; return c
        }
        store.data.customers += names
        func extra(_ number: String, _ who: Int, _ amount: Decimal, _ due: Int, _ status: InvoiceStatus) -> Invoice {
            var i = Invoice()
            i.number = number; i.customerID = names[who].id; i.status = status
            i.dueDate = Calendar.current.date(byAdding: .day, value: due, to: Date())!
            i.items = [LineItem(title: "Edit", details: "", quantity: 1, price: amount, taxable: false)]
            return i
        }
        store.data.invoices += [extra("16", 0, 1075, 7, .sent), extra("17", 1, 2400, 20, .sent),
                                extra("18", 2, 640, 22, .sent), extra("19", 1, 900, -11, .sent)]
        store.data.projects[0].milestones = [
            Milestone(deliverable: "Part 2", amount: 2000, dueDate: Calendar.current.date(byAdding: .day, value: 10, to: Date())!)]
        for look in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: look)
            show(ContentView(initialSection: .home))
            if let directory = shots {
                UIShot.writePNG(of: window, to: directory + (look == .aqua ? "/home-light.png" : "/home.png"))
            }
        }
        check("Home names what it is owed", readAccessibilityTree().contains { $0.name.contains("Due in 30 days") || $0.value.contains("Due in 30 days") })

        // The sidebar's own controls stay put whichever section is open.
        let fixed = ["Home", "Invoices", "Projects", "Customers", "Reports", "New Invoice", "Import Contract", "Settings"]
        func places() -> [String: NSRect] {
            var found: [String: NSRect] = [:]
            for node in readAccessibilityTree() where node.role == "AXButton" && fixed.contains(node.name) && found[node.name] == nil {
                found[node.name] = node.frame
            }
            return found
        }
        let atHome = places()
        check("the sidebar's controls were found (\(atHome.count) of \(fixed.count))", atHome.count == fixed.count)
        for name in ["Invoices", "Projects", "Customers", "Reports", "Home"] {
            guard press(name) else { check("\(name) can be pressed", false); continue }
            let now = places()
            let moved = fixed.filter { now[$0] != atHome[$0] }
            check("nothing in the sidebar moves on opening \(name)" + (moved.isEmpty ? "" : ": \(moved.map { "\($0) \(atHome[$0] ?? .zero) -> \(now[$0] ?? .zero)" })"), moved.isEmpty)
        }
        // Reports, over a few years of made-up work.
        let beforeReports = store.data
        let clients = store.data.customers
        for n in 0..<46 {
            var i = extra("\(200 + n)", 0, Decimal(600 + (n * 737) % 3400), -20 * n - 3, .sent)
            i.customerID = clients[(n * n + n / 3) % clients.count].id
            i.issueDate = Calendar.current.date(byAdding: .day, value: -20, to: i.dueDate)!
            i.projectID = n % 3 == 0 ? store.data.projects[0].id : nil
            if n > 1 { i.setStatus(.paid); i.paidAt = Calendar.current.date(byAdding: .day, value: 4 + n % 9, to: i.issueDate) }
            store.data.invoices.append(i)
        }
        var twin = Customer()
        twin.name = clients[0].name + ", LLC"
        twin.email = "billing@example.com"; twin.contactName = "Sam Example"; twin.addressLine1 = "1 Sample St"; twin.city = "Burbank"
        store.data.customers.append(twin)
        focus.customerID = twin.id
        check("a duplicate customer is pointed out", press("Customers") && find(in: app, { _, n, _ in n.hasPrefix("Possible duplicate") }) != nil)
        if let directory = shots { UIShot.writePNG(of: window, to: directory + "/duplicate.png") }
        check("and can be merged from there", press("Merge…") && find(in: app, { r, n, _ in r == "AXButton" && n == "Merge" }) != nil)
        if let directory = shots, let sheet = window.attachedSheet { UIShot.writePNG(of: sheet, to: directory + "/merge.png") }
        // By its whole name: "Merge…" is still there on the page behind.
        if let merge = find(in: app, { r, n, _ in r == "AXButton" && n == "Merge" }) {
            AXUIElementPerformAction(merge, kAXPressAction as CFString)
            settle()
        }
        check("one is left, still open, and the notice is gone", store.data.customers.count == clients.count && focus.customerID == twin.id
              && window.attachedSheet == nil && find(in: app, { _, n, _ in n.hasPrefix("Possible duplicate") }) == nil)
        check("Reports opens", press("Reports") && find(in: app, { _, n, _ in n.hasPrefix("Received") }) != nil)
        if let directory = shots { UIShot.writePNG(of: window, to: directory + "/report.png") }
        check("a period can be picked", press("Last 3 years"))
        if let directory = shots {
            UIShot.writePNG(of: window, to: directory + "/report-3y.png")
            let report = Report(data: store.data, period: .twelveMonths)
            try? ReportExport.pdf(report, business: store.data.business)?.write(to: URL(fileURLWithPath: directory + "/report.pdf"))
        }
        check("and put back", press("\(Calendar.current.component(.year, from: Date())) so far") && press("Home"))
        store.data = beforeReports
        settle()
        let count = store.data.invoices.count
        check("Bill it makes a draft and opens it", press("Bill it") && store.data.invoices.count == count + 1
              && store.data.invoices.contains { $0.id == focus.invoiceID && $0.status == .draft && $0.total == 2000 })
        check("an invoice opened from Home shows its next step", find(in: app, { r, n, _ in r == "AXButton" && n == "Send invoice" }) != nil)
        if let directory = shots { UIShot.writePNG(of: window, to: directory + "/draft.png") }
        let made = store.data.invoices.firstIndex { $0.id == focus.invoiceID }!
        store.data.invoices[made].notes = ""
        check("Discount waits to be asked for", find(in: app, { _, n, _ in n == "Discount type" }) == nil)
        store.data.invoices[made].discountValue = 10
        settle()
        store.data.invoices[made].discountValue = 0
        settle()
        check("and its box stays when the figure is cleared", find(in: app, { _, n, _ in n == "Add tax" }) != nil
              && find(in: app, { _, n, _ in n == "Add discount" }) == nil)
        store.data.invoices[made].setStatus(.sent)
        settle()
        check("Mark paid settles a sent invoice", press("Mark paid") && store.data.invoices[made].status == .paid
              && store.data.invoices[made].amountDue == 0)
        store.data = before
        window.appearance = nil
        settle()

        final class Box: ObservableObject { @Published var methods = [PaymentMethod.make(.bank), .make(.wire), .make(.bank)] }
        struct Host: View {
            @ObservedObject var box: Box
            var body: some View { PaymentMethodsEditor(methods: $box.methods).editor }
        }
        let box = Box()
        show(Host(box: box))
        box.methods[0].fields.removeAll()
        settle()
        box.methods.removeFirst(2)
        settle()
        check("removing payment methods and their fields", true)

        var draft = ContractImport.Draft()
        draft.milestones = [100, 20, 3].map { Milestone(deliverable: "Part", amount: $0, dueDate: Date()) }
        show(ContractImportView(reviewing: draft, sourceName: "sample.pdf"))
        if let directory = shots { UIShot.writePNG(of: window, to: directory + "/import.png") }
        func press() -> Bool {
            guard let button = find(in: app, { role, name, _ in role == "AXButton" && name == "Remove payment" })
            else { return false }
            AXUIElementPerformAction(button, kAXPressAction as CFString)
            settle()
            return true
        }
        func shows(_ total: String) -> Bool {
            find(in: app, { _, name, value in name.contains(total) || value.contains(total) }) != nil
        }
        check("an import's total is on screen", shows("123.00"))
        check("removing payments from an import updates its total", press() && shows("23.00") && !shows("123.00") && press() && press())
        window.orderOut(nil)
    }

    // MARK: - Configurations

    static let configurations: [UIShot.Configuration] = [
        .init(name: "laptop", width: 1340, height: 900, details: true),
        .init(name: "wide", width: 1680, height: 1050, details: true),
        .init(name: "minimum", width: 1120, height: 800, details: true),
        .init(name: "dark", width: 1340, height: 900, dark: true),
        .init(name: "no preview", width: 1340, height: 900, preview: false, details: true),
        .init(name: "narrow no preview", width: 900, height: 800, preview: false, details: true),
        .init(name: "wide no preview", width: 1920, height: 1080, preview: false, details: true),
        .init(name: "fit page", width: 1340, height: 900, zoom: .fitPage),
        .init(name: "bulk", width: 1340, height: 900, selection: .multiple),
        .init(name: "trashed", width: 1340, height: 900, selection: .trashed),
        .init(name: "projects", width: 1340, height: 900, section: .projects),
    ]

    // MARK: - Fixture

    /// Every status, an overdue invoice, a trashed one, a long address and a
    /// project -- the states the layout has to survive. Lives only in memory.
    @MainActor
    private static func installFixture() {
        let store = AppStore.shared
        var data = AppData.seeded()
        var customer = Customer()
        customer.name = "Lantern Road Media"
        customer.contactName = "Dana Whitfield"
        customer.email = "accounts@example.com"
        customer.addressLine1 = "Building C, 1180 Mission Street, Suite 400 (Loading dock entrance on 8th)"
        customer.city = "San Francisco"; customer.region = "CA"; customer.postalCode = "94103"
        data.customers = [customer]

        func invoice(_ number: String, _ status: InvoiceStatus, dueIn days: Int, trashed: Bool = false) -> Invoice {
            var i = Invoice()
            i.number = number
            i.customerID = customer.id
            i.status = status
            i.issueDate = Calendar.current.date(byAdding: .day, value: days - 30, to: Date())!
            i.dueDate = Calendar.current.date(byAdding: .day, value: days, to: Date())!
            i.items = [LineItem(title: "Episode \(number)", details: "Long x1, Short x1, Reel x1 + VFX graphic package",
                                quantity: 1, price: 150, taxable: false)]
            if status == .paid { i.amountPaid = i.total }
            if trashed { i.deletedAt = Date() }
            return i
        }
        var project = Project()
        project.name = "Night Shift — S1"
        project.customerID = customer.id
        project.contractTotal = 1200
        var first = invoice("12", .sent, dueIn: -5)      // overdue
        first.projectID = project.id
        first.items += [
            LineItem(title: "Colour grade", details: "Per finished minute", quantity: 12, price: 200, taxable: false),
            LineItem(title: "Additional revision round",
                     details: "Round three of notes from the client, covering the opening titles, a recut of the "
                            + "interview section, music swaps in acts two and three, and a new end card.\n"
                            + "Agreed by email on 14 October.",
                     quantity: 1, price: 150, taxable: false),
            LineItem(title: "Hard drive", details: "4TB SSD, delivered with masters", quantity: 1, price: 289, taxable: true),
            LineItem(title: "gfx pkg", details: "lower thirds + endcard", quantity: 1, price: 400, taxable: false),
        ]
        data.projects = [project]
        data.invoices = [first, invoice("13", .draft, dueIn: 20), invoice("14", .paid, dueIn: 10),
                         invoice("15", .sent, dueIn: 15, trashed: true)]
        store.data = data
    }

    // MARK: - Pure checks

    /// Re-measures the badge palette against the selection colours this Mac is
    /// actually using -- so an unusual accent colour fails here, not in use.
    private static func badgeContrast() {
        for (look, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            let app = NSAppearance(named: look)!
            func rgb(_ c: NSColor) -> [Double] {
                var out = [0.0, 0.0, 0.0]
                app.performAsCurrentDrawingAppearance {
                    let s = c.usingColorSpace(.sRGB)!
                    out = [Double(s.redComponent), Double(s.greenComponent), Double(s.blueComponent)]
                }
                return out
            }
            let rows: [(String, [Double])] = [
                ("unselected", rgb(.controlBackgroundColor)),
                ("selected, unfocused or inactive", rgb(.unemphasizedSelectedContentBackgroundColor)),
            ]
            for tone in StatusTone.allCases {
                let t = name == "dark" ? tone.darkText : tone.lightText
                let text = [Double(t.r), Double(t.g), Double(t.b)].map { $0 / 255 }
                let hue = rgb(tone.hue)
                let worst = rows.map { _, row in
                    contrast(text, mix(row, hue, StatusTone.fillOpacity))
                }.min()!
                check("\(name) \(tone) badge on plain and unfocused rows: \(fmt(worst))", worst >= 4.5)
            }
            let accent = rgb(.selectedContentBackgroundColor)
            let onAccent = contrast([1, 1, 1], accent)
            check("\(name) badges on the focused selection (white on accent): \(fmt(onAccent))", onAccent >= 4.5)
        }
    }

    private static func zoomMaths() {
        let page = CGSize(width: 612, height: 792)
        let canvas = CGSize(width: 660, height: 600)
        let width = PreviewZoom.fitWidth.scale(in: canvas, page: page)
        let fit = PreviewZoom.fitPage.scale(in: canvas, page: page)
        check("fit width fills the width", abs(width - (660 - 48) / 612) < 0.001)
        check("fit page fits the height when that is tighter", abs(fit - (600 - 48) / 792) < 0.001)
        check("fit page never exceeds fit width", fit <= width)
        check("a fixed zoom is honoured", PreviewZoom.fixed(1.25).scale(in: canvas, page: page) == 1.25)
        check("zoom is clamped at 300%", PreviewZoom.fixed(9).scale(in: canvas, page: page) == 3)
        check("+ steps from 81% to 100%", PreviewZoom.fitWidth.zoomed(in: true, from: 0.81) == .fixed(1.0))
        check("− steps from 100% to 75%", PreviewZoom.fixed(1).zoomed(in: false, from: 1.0) == .fixed(0.75))
        check("− bottoms out at 25%", PreviewZoom.fixed(0.25).zoomed(in: false, from: 0.25) == .fixed(0.25))
        for zoom in [PreviewZoom.fitWidth, .fitPage, .fixed(1.5)] {
            check("\(zoom) survives being stored", PreviewZoom(storage: zoom.storage) == zoom)
        }
        check("a corrupt stored zoom falls back to fit width", PreviewZoom(storage: "banana") == .fitWidth)
    }

    // MARK: - Window audit

    /// What VoiceOver can reach in one window.
    struct Node {
        let role: String
        let name: String
        let help: String
        let identifier: String
        let frame: NSRect
        let value: String
        let subrole: String
    }

    /// Controls whose only visible content is an icon. Each must have a
    /// tooltip as well as a name, or a sighted mouse user has nothing to go on.
    static let iconOnly: Set<String> = [
        "New Invoice", "New customer", "Line actions", "More", "Preview",
        "Fit page", "Fit width", "Zoom out", "Zoom in", "Columns",
    ]

    @MainActor
    private static func audit(_ window: NSWindow, _ config: UIShot.Configuration) {
        let nodes = readAccessibilityTree()
        // The window's own buttons and the date fields' stepper arrows are
        // AppKit parts that VoiceOver announces by role; they aren't ours to name.
        let windowWidgets: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton",
                                          "AXFullScreenButton", "AXIncrementArrow", "AXDecrementArrow",
                                          "AXIncrementPage", "AXDecrementPage"]
        let controls = nodes.filter { !windowWidgets.contains($0.subrole) }.filter {
            ["AXButton", "AXMenuButton", "AXCheckBox", "AXPopUpButton", "AXRadioButton",
             "AXTextField", "AXDateField", "AXComboBox", "AXSlider"].contains($0.role)
        }
        check("accessibility tree reached (\(controls.count) controls)", controls.count > 10)

        // Text fields are named by their own content or placeholder; the rest
        // need a name of their own.
        let unnamed = controls.filter {
            $0.name.isEmpty && !["AXTextField", "AXDateField", "AXComboBox"].contains($0.role)
                && $0.identifier.isEmpty
        }
        check("every control has a VoiceOver name", unnamed.isEmpty,
              unnamed.prefix(8).map { "\($0.role)/\($0.subrole) at \(Int($0.frame.minX)),\(Int($0.frame.minY))" }
                .joined(separator: "; "))

        let iconControls = controls.filter { node in iconOnly.contains { node.name.hasPrefix($0) } }
        let silent = iconControls.filter { $0.help.isEmpty }
        check("icon-only controls have tooltips (\(iconControls.count) found)", silent.isEmpty,
              silent.map(\.name).joined(separator: ", "))

        check("Import Contract is in view", controls.contains { $0.name == "Import Contract" })

        let showsEditor = config.section == .invoices && config.selection != .multiple
        if showsEditor {
            check("Export PDF is in the toolbar with its label",
                  controls.contains { $0.name == "Export PDF" })

            if let number = nodes.first(where: { $0.role == "AXStaticText" && $0.name == "Invoice number" }),
               let po = nodes.first(where: { $0.role == "AXStaticText" && $0.name == "P.O./S.O." }) {
                check("Details is two columns (P.O. beside invoice number)",
                      abs(number.frame.midY - po.frame.midY) < 4 && po.frame.minX > number.frame.maxX)
            } else {
                check(config.details ? "Details labels found" : "More details says what it holds",
                      !config.details && controls.contains { $0.name.hasPrefix("More details, #") })
            }

            func pane(_ id: String) -> Node? {
                nodes.filter { $0.identifier == id }.max { $0.frame.width < $1.frame.width }
            }
            if let editor = pane("invoice-editor") {
                check("editor keeps its 520pt minimum (\(Int(editor.frame.width)))", editor.frame.width >= 519)
            } else {
                check("editor pane found", false)
            }
            let preview = pane("invoice-preview")
            if config.preview {
                if let preview {
                    check("preview keeps its 360pt minimum (\(Int(preview.frame.width)))",
                          preview.frame.width >= 359)
                    check("zoom control present",
                          controls.contains { $0.name == "Fit page" } && controls.contains { $0.name == "Zoom in" })
                } else {
                    check("preview pane found", false)
                }
            } else {
                check("preview hidden when turned off", preview == nil)
                // The column caps and centres once the pane is wider than the cap.
                if let editor = pane("invoice-editor"),
                   let left = nodes.first(where: { $0.role == "AXStaticText" && $0.name == "Invoice number" }),
                   let right = controls.first(where: { $0.name == "Columns" }) {
                    let width = right.frame.maxX - left.frame.minX
                    let limit = Metrics.editorMaxWidth - 2 * Metrics.gutter
                    check("content no wider than the cap (\(Int(width)) ≤ \(Int(limit)))", width <= limit + 1)
                    if editor.frame.width > Metrics.editorMaxWidth + 40 {
                        let leftMargin = left.frame.minX - editor.frame.minX
                        let rightMargin = editor.frame.maxX - right.frame.maxX
                        check("content centred (margins \(Int(leftMargin)) / \(Int(rightMargin)))",
                              abs(leftMargin - rightMargin) < 24)
                    }
                    // Every item field stays inside the column, so quantity,
                    // price and amount sit with the item they belong to.
                    let itemFields = controls.filter {
                        $0.role == "AXTextField" && $0.frame.minY > right.frame.maxY
                            && $0.frame.minX >= left.frame.minX - 2
                    }
                    let spill = itemFields.filter { $0.frame.maxX > right.frame.maxX + 2 }
                    check("item fields stay within the column (\(itemFields.count) checked)", spill.isEmpty,
                          spill.prefix(3).map { "\(Int($0.frame.minX))–\(Int($0.frame.maxX))" }.joined(separator: ", "))
                }
            }
        }

        // The primary action is reachable whatever is showing.
        check("New Invoice is in the toolbar", controls.contains { $0.name == "New Invoice" })

        if config.name == "laptop" {
            // Key within this process only -- never activating the app, which
            // would take the screen from whoever is using it.
            window.makeKey()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            check("the status menu is in the toolbar, showing the status",
                  nodes.contains { $0.role == "AXPopUpButton" && $0.name.contains("Status") },
                  nodes.filter { $0.role == "AXPopUpButton" }.map(\.name).joined(separator: ", "))
            focusSurvivesPreviewToggle()
            suggestionsAreInlineAndNeedAcceptance()
        }

        if config.selection == .trashed {
            check("trashed invoice offers Put Back", controls.contains { $0.name == "Put Back" })
        }
        if config.section == .projects {
            check("projects list reachable", nodes.contains { $0.name.contains("Night Shift") })
        }
    }

    /// Reads the window the way VoiceOver does: through the accessibility
    /// API, as a client. SwiftUI builds its tree only for a client that asks,
    /// so walking NSAccessibility in process sees an empty host view.
    ///
    /// On the main thread, deliberately. A process querying itself is answered
    /// on the calling thread, so asking from a background thread drives AppKit
    /// off the main thread -- it warns about the layout engine and corrupts
    /// later reads. It works here because launching has finished first.
    @MainActor
    private static func readAccessibilityTree() -> [Node] {
        let app = AXUIElementCreateApplication(getpid())
        AXUIElementSetMessagingTimeout(app, 5)
        // Tells SwiftUI an assistive client is here, so it builds the tree.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        var nodes: [Node] = []
        if let windows = copy(app, kAXWindowsAttribute) as? [AXUIElement] {
            // The newest window is the configuration under test.
            for window in windows where nodes.isEmpty || copy(window, kAXMainAttribute) as? Bool == true {
                var found: [Node] = []
                walk(window, depth: 0, into: &found)
                if found.count > nodes.count { nodes = found }
            }
        }
        return nodes
    }

    /// Puts the caret in the invoice-number field, presses the toolbar's
    /// Preview toggle twice, and checks the caret never left the field.
    @MainActor
    private static func focusSurvivesPreviewToggle() {
        let app = AXUIElementCreateApplication(getpid())
        guard let window = (copy(app, kAXWindowsAttribute) as? [AXUIElement])?.first,
              let number = find(in: window, { role, _, value in role == "AXTextField" && value == "12" }),
              let toggle = find(in: window, { role, name, _ in role == "AXCheckBox" && name == "Preview" })
        else { check("focus test could find its field and the Preview toggle", false); return }

        AXUIElementSetAttributeValue(number, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        func focusedIsNumber() -> Bool {
            guard let focused = copy(app, kAXFocusedUIElementAttribute) else { return false }
            let f = focused as! AXUIElement
            return (copy(f, kAXRoleAttribute) as? String) == "AXTextField"
                && (copy(f, kAXValueAttribute) as? String) == "12"
        }
        let before = focusedIsNumber()
        check("caret placed in the invoice number", before)
        guard before else { return }
        for _ in 0..<2 {
            AXUIElementPerformAction(toggle, kAXPressAction as CFString)
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        }
        check("hiding and showing the preview keeps the caret in place", focusedIsNumber())
    }

    /// End to end, with the real on-device model: Review wording puts a
    /// suggestion under the line -- no sheet, no dialog -- names its buttons,
    /// changes nothing until Apply, and Apply writes it.
    @MainActor
    private static func suggestionsAreInlineAndNeedAcceptance() {
        guard OnDeviceAssist.isReady,
              UserDefaults.standard.object(forKey: "onDeviceAssist") as? Bool ?? true else {
            print("  (no on-device model here — skipping the live suggestion check)")
            return
        }
        let app = AXUIElementCreateApplication(getpid())
        guard let window = (copy(app, kAXWindowsAttribute) as? [AXUIElement])?.first,
              let review = find(in: window, { role, name, _ in role == "AXButton" && name == "Review wording" })
        else { check("Review wording is in the Items header", false); return }
        check("Review wording is in the Items header", true)

        let invoiceID = AppStore.shared.data.invoices[0].id
        // Name and description together: a suggestion may rightly keep the
        // name and only reword the description.
        func itemTitles() -> [String] {
            AppStore.shared.invoice(id: invoiceID)?.items.map { $0.title + " | " + $0.details } ?? []
        }
        func itemFigures() -> [String] {
            AppStore.shared.invoice(id: invoiceID)?.items.map { "\($0.quantity)×\($0.price)" } ?? []
        }
        let before = itemTitles()
        let figuresBefore = itemFigures()

        AXUIElementPerformAction(review, kAXPressAction as CFString)
        var apply: AXUIElement?
        let deadline = Date().addingTimeInterval(60)
        while apply == nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            apply = find(in: window, { role, name, _ in role == "AXButton" && name == "Apply suggestion" })
        }
        guard let apply else { check("a suggestion arrived within 60s", false); return }
        check("a suggestion arrived inline", true)
        if let dir = snapshotDirectory, let window = NSApp.windows.first(where: { $0.isVisible }) {
            UIShot.writePNG(of: window, to: "\(dir)/suggestion.png")
        }

        let windows = (copy(app, kAXWindowsAttribute) as? [AXUIElement])?.count ?? 0
        let sheet = find(in: window, { role, _, _ in role == "AXSheet" })
        check("no sheet or dialog was opened", windows == 1 && sheet == nil)
        check("Regenerate and Dismiss are named for VoiceOver",
              find(in: window, { r, n, _ in r == "AXButton" && n == "Regenerate suggestion" }) != nil
                  && find(in: window, { r, n, _ in r == "AXButton" && n == "Dismiss suggestion" }) != nil)
        check("nothing in the invoice changed before Apply", itemTitles() == before, "\(itemTitles())")

        AXUIElementPerformAction(apply, kAXPressAction as CFString)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let after = itemTitles()
        let changed = zip(before, after).filter { $0 != $1 }
        check("Apply rewrote exactly one line", changed.count == 1, "\(changed)")
        check("and left every quantity and price alone", itemFigures() == figuresBefore,
              "\(figuresBefore) → \(itemFigures())")
    }

    private static func find(in element: AXUIElement, depth: Int = 0,
                             _ match: (String, String, String) -> Bool) -> AXUIElement? {
        guard depth < 60 else { return nil }
        let role = copy(element, kAXRoleAttribute) as? String ?? ""
        var name = copy(element, kAXDescriptionAttribute) as? String ?? ""
        if name.isEmpty { name = copy(element, kAXTitleAttribute) as? String ?? "" }
        let value = copy(element, kAXValueAttribute).map { "\($0)" } ?? ""
        if match(role, name, value) { return element }
        for child in copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let hit = find(in: child, depth: depth + 1, match) { return hit }
        }
        return nil
    }

    private static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    private static func walk(_ element: AXUIElement, depth: Int, into nodes: inout [Node]) {
        guard depth < 60 else { return }
        func text(_ attribute: String) -> String { copy(element, attribute) as? String ?? "" }
        var frame = NSRect.zero
        if let p = copy(element, kAXPositionAttribute), let z = copy(element, kAXSizeAttribute) {
            var point = CGPoint.zero, size = CGSize.zero
            AXValueGetValue(p as! AXValue, .cgPoint, &point)
            AXValueGetValue(z as! AXValue, .cgSize, &size)
            frame = NSRect(origin: point, size: size)
        }
        // VoiceOver speaks the description for an icon button and the title
        // for a text one; either counts as a name.
        let role = text(kAXRoleAttribute)
        let value = copy(element, kAXValueAttribute).map { "\($0)" } ?? ""
        var name = text(kAXDescriptionAttribute)
        if name.isEmpty { name = text(kAXTitleAttribute) }
        // Static text has no title; its words are its value.
        if name.isEmpty, role == kAXStaticTextRole as String { name = value }
        nodes.append(Node(role: role, name: name, help: text(kAXHelpAttribute),
                          identifier: text("AXIdentifier"), frame: frame, value: value,
                          subrole: text(kAXSubroleAttribute)))
        guard let children = copy(element, kAXChildrenAttribute) as? [AXUIElement] else { return }
        for child in children { walk(child, depth: depth + 1, into: &nodes) }
    }

    // MARK: - Colour maths

    private static func mix(_ under: [Double], _ over: [Double], _ alpha: Double) -> [Double] {
        zip(under, over).map { $0 * (1 - alpha) + $1 * alpha }
    }

    private static func contrast(_ a: [Double], _ b: [Double]) -> Double {
        func lum(_ c: [Double]) -> Double {
            let l = c.map { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
        }
        let (x, y) = (lum(a), lum(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private static func fmt(_ v: Double) -> String { String(format: "%.2f:1", v) }
}

// MARK: - Screenshots for the README and the website

extension UIRegression {
    /// Everything shown here is invented and lives only in memory. Anything
    /// real must stay out: these images are published.
    @MainActor
    private static func installDemoData() {
        let store = AppStore.shared
        var data = AppData.seeded()
        data.business.name = "Northlight Post LLC"
        data.business.phone = "555-555-0123"
        data.business.email = "hello@example.com"
        data.business.website = "example.com"
        data.business.addressLine1 = "100 Example Ave"
        data.business.city = "Burbank"
        data.business.region = "CA"
        data.business.postalCode = "91502"
        data.business.logoData = nil
        data.business.paymentMethods = data.business.paymentMethods.map { method in
            var method = method
            if method.kind == .zelle { method.set("Recipient name", "NORTHLIGHT POST LLC") }
            return method
        }

        var client = Customer()
        client.name = "Lantern Road Media LLC"
        client.contactName = "Dana Whitfield"
        client.email = "accounts@example.com"
        client.addressLine1 = "200 Sample Street"
        client.city = "Studio City"; client.region = "CA"; client.postalCode = "91604"
        var other = Customer()
        other.name = "Harbour Coffee Roasters"
        other.email = "hello@example.org"
        data.customers = [client, other]

        func day(_ offset: Int) -> Date { Calendar.current.date(byAdding: .day, value: offset, to: Date())! }
        func invoice(_ number: String, _ who: Customer, _ status: InvoiceStatus, due: Int,
                     _ items: [LineItem]) -> Invoice {
            var i = Invoice()
            i.number = number
            i.customerID = who.id
            i.status = status
            i.issueDate = day(due - 14)
            i.dueDate = day(due)
            i.items = items
            if status == .paid { i.amountPaid = i.total; i.paidAt = day(due - 4) }
            return i
        }
        var project = Project()
        project.name = "Night Shift, Season 1"
        project.customerID = client.id
        project.contractTotal = 7500

        var current = invoice("1042", client, .draft, due: 14, [
            LineItem(title: "Episode 2", details: "socialmedida clips 2, full clip 1",
                     quantity: 1, price: 1200, taxable: false),
            LineItem(title: "Colour Grade", details: "Feature-length grade and 2 review sessions",
                     quantity: 1, price: 800, taxable: false),
        ])
        current.projectID = project.id
        var earlier = invoice("1041", client, .sent, due: 5, [
            LineItem(title: "Episode 1", details: "1 full episode and 2 social clips",
                     quantity: 1, price: 2000, taxable: false),
        ])
        earlier.projectID = project.id
        let late = invoice("1039", other, .sent, due: -6, [
            LineItem(title: "Brand Film", details: "Edit and colour", quantity: 1, price: 1075, taxable: false),
        ])
        let settled = invoice("1036", other, .paid, due: -30, [
            LineItem(title: "Social Cutdowns", details: "6 vertical cuts", quantity: 1, price: 640, taxable: false),
        ])
        var trailer = invoice("1038", client, .paid, due: -12, [
            LineItem(title: "Trailer", details: "90-second trailer", quantity: 1, price: 1500, taxable: false),
        ])
        trailer.projectID = project.id
        project.milestones = [
            { var m = Milestone(deliverable: "Trailer", amount: 1500, dueDate: day(-12)); m.invoiceID = trailer.id; return m }(),
            { var m = Milestone(deliverable: "Episode 1", amount: 2000, dueDate: day(5)); m.invoiceID = earlier.id; return m }(),
            { var m = Milestone(deliverable: "Episode 2", amount: 2000, dueDate: day(14)); m.invoiceID = current.id; return m }(),
            Milestone(deliverable: "Episode 3", amount: 2000, dueDate: day(35)),
        ]
        data.invoices = [current, earlier, late, trailer, settled]
        data.projects = [project]
        store.data = data
    }

    /// Through the window server where this Mac allows screen capture: the only
    /// way glass, the toolbar and the sidebar selection draw as they really do.
    /// Without that permission, an offscreen render cropped by `inset` to the
    /// part such a render gets right. Never asks for the permission.
    @MainActor
    private static func shoot(_ window: NSWindow, _ path: String, inset: NSEdgeInsets = .init()) -> Bool {
        if CGPreflightScreenCaptureAccess() {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(1.0))
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            tool.arguments = ["-x", "-o", "-l\(window.windowNumber)", path]
            do { try tool.run() } catch { return false }
            tool.waitUntilExit()
            return tool.terminationStatus == 0
        }
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        let crop = CGRect(x: inset.left * scale, y: inset.top * scale,
                          width: CGFloat(rep.pixelsWide) - (inset.left + inset.right) * scale,
                          height: CGFloat(rep.pixelsHigh) - (inset.top + inset.bottom) * scale)
        guard let image = rep.cgImage?.cropping(to: crop),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }

    @MainActor
    static func demoShots(to directory: String) -> Int32 {
        let restore = UIShot.preservingWindowState()
        defer { restore() }
        print(CGPreflightScreenCaptureAccess() ? "capturing real windows"
              : "no screen capture permission: cropped offscreen renders, without sidebar and toolbar")
        installDemoData()
        var ok = true
        // The sidebar's ideal width and the toolbar's height.
        let paneOnly = NSEdgeInsets(top: 52, left: 240, bottom: 0, right: 0)

        for (name, section, dark) in [("home", SidebarSection.home, true),
                                      ("editor", SidebarSection.invoices, false),
                                      ("editor-dark", .invoices, true),
                                      ("project", .projects, true)] {
            let (window, _) = UIShot.host(.init(name: name, width: 1340, height: 880,
                                                section: section, dark: dark))
            ok = shoot(window, "\(directory)/\(name).png", inset: paneOnly) && ok
            window.orderOut(nil)
        }

        // A report needs a couple of years behind it.
        let store = AppStore.shared, before = store.data
        var third = Customer(), fourth = Customer()
        third.name = "Juniper Audio"
        fourth.name = "Pine Street Films"
        store.data.customers += [third, fourth]
        let clients = store.data.customers
        for n in 0..<34 {
            var i = Invoice()
            i.number = String(1035 - n)
            i.customerID = clients[(n * n + n / 3) % clients.count].id
            i.issueDate = Calendar.current.date(byAdding: .day, value: -20 * n - 45, to: Date())!
            i.dueDate = Calendar.current.date(byAdding: .day, value: 14, to: i.issueDate)!
            i.items = [LineItem(title: "Edit", details: "", quantity: 1,
                                price: Decimal(600 + (n * 737) % 3400 / 50 * 50), taxable: false)]
            i.setStatus(.paid)
            i.paidAt = Calendar.current.date(byAdding: .day, value: 6 + n % 11, to: i.issueDate)
            store.data.invoices.append(i)
        }
        let (reports, _) = UIShot.host(.init(name: "report", width: 1340, height: 1060, section: .reports, dark: true))
        ok = shoot(reports, "\(directory)/report.png", inset: paneOnly) && ok
        reports.orderOut(nil)
        store.data = before

        // Real answers from the real model, not a mock-up of one.
        if OnDeviceAssist.isReady {
            let (window, _) = UIShot.host(.init(name: "suggestion", width: 1340, height: 880))
            _ = readAccessibilityTree()
            let app = AXUIElementCreateApplication(getpid())
            if let ax = (copy(app, kAXWindowsAttribute) as? [AXUIElement])?.first,
               let review = find(in: ax, { role, name, _ in role == "AXButton" && name == "Review wording" }) {
                AXUIElementPerformAction(review, kAXPressAction as CFString)
                var apply: AXUIElement?
                let deadline = Date().addingTimeInterval(60)
                while apply == nil, Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
                    apply = find(in: ax, { r, n, _ in r == "AXButton" && n == "Apply suggestion" })
                }
                RunLoop.current.run(until: Date().addingTimeInterval(1.0))
                ok = apply != nil && shoot(window, "\(directory)/suggestion.png", inset: paneOnly) && ok
            } else { ok = false }
            window.orderOut(nil)

            let contract = """
            FILM EDITOR AGREEMENT
            Company: Lantern Road Media LLC
            Producer: Dana Whitfield
            Address: 200 Sample Street, Studio City, CA 91604
            Phone: 818-555-0142
            Email: accounts@example.com
            And
            Crew Member: Sam Example
            1. Engagement: editing services on the film "Night Shift".
            2. Term: begins on or about 11/20/2026.
            3. Compensation: The Company agrees to pay a flat fee of $4,000.
            $2,000 is payable upon delivery of the first cut, and
            $2,000 is payable upon delivery of the final cut.
            Invoices are payable net 30.
            """
            nonisolated(unsafe) var found: ContractImport.Draft?
            Task { found = try? await ContractImport.extract(from: contract) }
            let deadline = Date().addingTimeInterval(90)
            while found == nil, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            if let found {
                let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 620),
                                     styleMask: [.titled], backing: .buffered, defer: false)
                sheet.title = "Import a contract"
                sheet.appearance = NSAppearance(named: .aqua)
                sheet.contentView = NSHostingView(rootView:
                    ContractImportView(reviewing: found, sourceName: "Editor Agreement.pdf")
                        .environmentObject(AppStore.shared)
                        .environmentObject(AppFocus()))
                sheet.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
                sheet.orderFrontRegardless()
                RunLoop.current.run(until: Date().addingTimeInterval(1.0))
                ok = shoot(sheet, "\(directory)/contract.png", inset: .init(top: 28, left: 0, bottom: 0, right: 0)) && ok
                sheet.orderOut(nil)
            } else { ok = false }

            // The deal-memo shape: a day rate beside a flat fee.
            nonisolated(unsafe) var memo: ContractImport.Draft?
            Task { memo = try? await ContractImport.extract(from: ContractImport.dealMemoSample) }
            let memoDeadline = Date().addingTimeInterval(90)
            while memo == nil, Date() < memoDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            if let memo {
                let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 700),
                                     styleMask: [.titled], backing: .buffered, defer: false)
                sheet.title = "Import a contract"
                sheet.appearance = NSAppearance(named: .aqua)
                sheet.contentView = NSHostingView(rootView:
                    ContractImportView(reviewing: memo, sourceName: "Deal Memo.pdf")
                        .environmentObject(AppStore.shared)
                        .environmentObject(AppFocus()))
                sheet.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
                sheet.orderFrontRegardless()
                RunLoop.current.run(until: Date().addingTimeInterval(1.0))
                ok = shoot(sheet, "\(directory)/contract-rates.png", inset: .init(top: 28, left: 0, bottom: 0, right: 0)) && ok
                sheet.orderOut(nil)
            } else { ok = false }
        } else {
            print("no on-device model: skipped the suggestion and contract shots")
        }
        print(ok ? "demo shots written" : "some demo shots FAILED")
        return ok ? 0 : 1
    }
}
