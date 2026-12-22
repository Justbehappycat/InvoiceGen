import SwiftUI

/// What Home shows, worked out from the data alone so it can be tested.
///
/// Owed means sent and not paid. A draft isn't owed by anyone yet, so it is a
/// thing to finish rather than money on its way.
struct HomeSummary {
    struct Sum: Equatable { let code: String; let amount: Decimal }

    enum Step: Identifiable {
        case overdue(Invoice, days: Int)
        case bill(Milestone, Project)
        case dueSoon(Invoice, days: Int)
        case draft(Invoice)
        var id: UUID {
            switch self {
            case .overdue(let i, _), .dueSoon(let i, _), .draft(let i): return i.id
            case .bill(let m, _): return m.id
            }
        }
    }

    struct Mark: Identifiable {
        let id: UUID
        let day: Int
        let date: Date
        let amount: Decimal
        let code: String
        let customerID: UUID?
        /// Nil for a scheduled payment nobody has billed.
        let invoiceID: UUID?
        let projectID: UUID?
    }

    /// The timeline runs from two weeks back to six weeks ahead.
    static let days = -14...45

    var owed: [Sum] = []
    var overdue: [Sum] = []
    var soon: [Sum] = []
    var toBill: [Sum] = []
    var unpaidCount = 0, overdueCount = 0, soonCount = 0, toBillCount = 0
    var steps: [Step] = []
    var marks: [Mark] = []
    var laterCount = 0

    init(data: AppData, now: Date = Date(), calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        func day(_ date: Date) -> Int {
            calendar.dateComponents([.day], from: today, to: calendar.startOfDay(for: date)).day ?? 0
        }
        func sums(_ invoices: [Invoice]) -> [Sum] {
            Dictionary(grouping: invoices, by: \.currencyCode)
                .map { Sum(code: $0.key, amount: $0.value.reduce(0) { $0 + $1.amountDue }) }
                // The business's own currency first, then the biggest.
                .sorted { a, b in
                    let home = data.business.currencyCode
                    if (a.code == home) != (b.code == home) { return a.code == home }
                    return a.amount != b.amount ? a.amount > b.amount : a.code < b.code
                }
        }
        let live = data.invoices.filter { !$0.isTrashed }
        let active = live.filter { !$0.isArchived }.sorted { $0.dueDate < $1.dueDate }
        let unpaid = active.filter { $0.status == .sent && $0.amountDue > 0 }
        let late = unpaid.filter { day($0.dueDate) < 0 }
        owed = sums(unpaid)
        overdue = sums(late)
        let next = unpaid.filter { (0...30).contains(day($0.dueDate)) }
        soon = sums(next)
        (unpaidCount, overdueCount, soonCount) = (unpaid.count, late.count, next.count)

        let billed = Set(live.map(\.id))
        let unbilled = data.projects.filter { !$0.isArchived }.flatMap { project in
            project.milestones
                .filter { $0.amount > 0 && !($0.invoiceID.map(billed.contains) ?? false) }
                .map { ($0, project) }
        }.sorted { $0.0.dueDate < $1.0.dueDate }

        toBillCount = unbilled.count
        toBill = unbilled.isEmpty ? [] : [Sum(code: data.business.currencyCode,
                                              amount: unbilled.reduce(0) { $0 + $1.0.amount })]

        // Late first, then what is coming up in date order, then drafts.
        let coming: [(day: Int, step: Step)] =
            unbilled.map { (day($0.0.dueDate), .bill($0.0, $0.1)) }.filter { $0.day <= 14 }
            + unpaid.map { (day($0.dueDate), .dueSoon($0, days: day($0.dueDate))) }.filter { (0...7).contains($0.day) }
        steps = late.map { .overdue($0, days: -day($0.dueDate)) }
            + coming.sorted { $0.day < $1.day }.map(\.step)
            + active.filter { $0.status == .draft }.map { .draft($0) }

        let all = unpaid.map {
            Mark(id: $0.id, day: day($0.dueDate), date: $0.dueDate, amount: $0.amountDue, code: $0.currencyCode,
                 customerID: $0.customerID, invoiceID: $0.id, projectID: nil)
        } + unbilled.map {
            Mark(id: $0.0.id, day: day($0.0.dueDate), date: $0.0.dueDate, amount: $0.0.amount,
                 code: data.business.currencyCode, customerID: $0.1.customerID, invoiceID: nil, projectID: $0.1.id)
        }
        marks = all.filter { $0.day <= Self.days.upperBound }.sorted { $0.day < $1.day }
        laterCount = all.count - marks.count
    }

    /// One track per customer, in the order their first payment falls.
    var tracks: [(customerID: UUID?, marks: [Mark])] {
        var order: [UUID?] = []
        for mark in marks where !order.contains(mark.customerID) { order.append(mark.customerID) }
        return order.map { id in (id, marks.filter { $0.customerID == id }) }
    }

    /// Which row each block sits on so none covers another; nil when full.
    static func lanes(starts: [CGFloat], width: CGFloat, count: Int) -> [Int?] {
        var ends = [CGFloat](repeating: -.infinity, count: count)
        return starts.map { start in
            guard let lane = ends.firstIndex(where: { $0 <= start }) else { return nil }
            ends[lane] = start + width + 4
            return lane
        }
    }
}

struct HomeView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var focus: AppFocus
    @State private var showsAll = false

    var body: some View {
        let summary = HomeSummary(data: store.data)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                figures(summary)
                MoneyTimeline(summary: summary, open: open)
                nextUp(summary)
            }
            .padding(20)
            .frame(maxWidth: 1000, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("Home")
        .navigationSubtitle("")
        .accessibilityIdentifier("home")
    }

    // MARK: Figures

    private func figures(_ summary: HomeSummary) -> some View {
        HStack(spacing: 0) {
            figure("Outstanding", summary.owed, count(summary.unpaidCount, "invoice"))
            Divider()
            figure("Overdue", summary.overdue, count(summary.overdueCount, "invoice"), late: summary.overdueCount > 0)
            Divider()
            figure("Due in 30 days", summary.soon, count(summary.soonCount, "invoice"))
            Divider()
            figure("Not billed yet", summary.toBill, count(summary.toBillCount, "payment"))
        }
        .fixedSize(horizontal: false, vertical: true)
        .modifier(Panel())
    }

    private func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }

    private func figure(_ label: String, _ sums: [HomeSummary.Sum], _ note: String, late: Bool = false) -> some View {
        let first = sums.first ?? .init(code: store.data.business.currencyCode, amount: 0)
        let others = sums.dropFirst().map { "+ " + Fmt.currency($0.amount, code: $0.code) }
        return VStack(alignment: .leading, spacing: 5) {
            SlateLabel(label)
            Text(Fmt.currency(first.amount, code: first.code))
                .font(.system(size: 21, weight: .semibold)).monospacedDigit()
                .foregroundStyle(late ? StatusTone.overdue.text : first.amount == 0 ? .secondary : .primary)
                .lineLimit(1).minimumScaleFactor(0.6)
            Text((others + [note]).joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: Table

    private enum Column {
        static let due: CGFloat = 92, status: CGFloat = 76, amount: CGFloat = 92, action: CGFloat = 152
    }

    private func nextUp(_ summary: HomeSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Needs attention").font(.system(size: 13, weight: .semibold))
            VStack(spacing: 0) {
                if summary.steps.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(nsColor: StatusTone.paid.hue))
                            .accessibilityHidden(true)
                        Text("All caught up. Late invoices, drafts and payments ready to bill show up here.")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                } else {
                    HStack(spacing: 12) {
                        SlateLabel("Client").frame(maxWidth: .infinity, alignment: .leading)
                        SlateLabel("Due").frame(width: Column.due, alignment: .leading)
                        SlateLabel("Status").frame(width: Column.status, alignment: .leading)
                        SlateLabel("Amount").frame(width: Column.amount, alignment: .trailing)
                        Color.clear.frame(width: Column.action, height: 1)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.primary.opacity(0.03))
                }
                let shown = showsAll ? summary.steps : Array(summary.steps.prefix(8))
                ForEach(shown) { step in
                    Divider().opacity(0.7)
                    row(step)
                }
                if summary.steps.count > shown.count {
                    Divider().opacity(0.7)
                    Button("Show \(summary.steps.count - shown.count) more") { showsAll = true }
                        .buttonStyle(.borderless).padding(10)
                }
            }
            .modifier(Panel())
        }
    }

    @ViewBuilder
    private func row(_ step: HomeSummary.Step) -> some View {
        switch step {
        case .overdue(let invoice, let days):
            line(invoice, when: "\(days) day\(days == 1 ? "" : "s") late", tone: .overdue, status: "Overdue") {
                Button("Follow up") { store.sendInvoice(invoice.id, .reminder) }
                    .help("Open a reminder email with the invoice attached. You send it.")
                markPaid(invoice)
            }
        case .dueSoon(let invoice, let days):
            line(invoice, when: days == 0 ? "Today" : days == 1 ? "Tomorrow" : "In \(days) days", tone: .sent, status: "Sent") {
                markPaid(invoice)
            }
        case .draft(let invoice):
            line(invoice, when: nil, tone: .draft, status: "Draft") {
                Button("Finish") { open(invoice.id) }.help("Open this draft")
            }
        case .bill(let milestone, let project):
            entry(customer: store.customer(id: project.customerID), title: project.displayName, detail: milestone.displayName,
                  date: milestone.dueDate, when: nil, tone: .draft, status: "Not billed",
                  amount: Fmt.currency(milestone.amount, code: store.data.business.currencyCode),
                  open: { focus.projectID = project.id; focus.requestedSection = .projects }) {
                Button("Bill it") {
                    if let made = store.createInvoice(forMilestone: milestone.id, inProject: project.id) { open(made.id) }
                }
                .help("Make a draft invoice for this payment")
            }
        }
    }

    private func markPaid(_ invoice: Invoice) -> some View {
        Button("Mark paid") { store.setStatus(.paid, on: invoice.id) }
            .help("Record it as paid in full (⌘Z undoes it)")
    }

    private func line<Actions: View>(_ invoice: Invoice, when: String?, tone: StatusTone, status: String,
                                     @ViewBuilder actions: () -> Actions) -> some View {
        let customer = store.customer(id: invoice.customerID)
        return entry(customer: customer, title: customer?.displayName ?? "No customer", detail: "#\(invoice.number)",
                     date: invoice.dueDate, when: when, tone: tone, status: status,
                     amount: Fmt.currency(invoice.amountDue, code: invoice.currencyCode),
                     open: { open(invoice.id) }, actions: actions)
    }

    private func entry<Actions: View>(customer: Customer?, title: String, detail: String, date: Date, when: String?,
                                      tone: StatusTone, status: String, amount: String,
                                      open: @escaping () -> Void, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 12) {
                    HStack(spacing: 10) {
                        Circle().fill(Vivid.color(Vivid.mark(for: customer?.id))).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title).fontWeight(.medium).lineLimit(1)
                            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(Fmt.shortDate(date)).monospacedDigit().lineLimit(1)
                        if let when { Text(when).font(.caption).foregroundStyle(tone.text).lineLimit(1) }
                    }
                    .frame(width: Column.due, alignment: .leading)
                    StatusChip.capsule(status, tone: tone, onAccent: false).fixedSize()
                        .frame(width: Column.status, alignment: .leading)
                    Text(amount).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                        .frame(width: Column.amount, alignment: .trailing)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(title), \(detail), \(status), due \(Fmt.shortDate(date)), \(amount)")
            HStack(spacing: 6) { actions() }
                .controlSize(.small).fixedSize()
                .frame(width: Column.action, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 46)
    }

    private func open(_ id: UUID) {
        focus.invoiceID = id
        focus.requestedSection = .invoices
    }
}

/// Payments cut together like an edit: a track per client, a clip per payment
/// starting on its due date, and the playhead at today.
private struct MoneyTimeline: View {
    let summary: HomeSummary
    let open: (UUID) -> Void
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var focus: AppFocus

    private static let names: CGFloat = 148, ruler: CGFloat = 26, row: CGFloat = 32, clip: CGFloat = 88
    private static let maxTracks = 6

    var body: some View {
        let tracks = Array(summary.tracks.prefix(Self.maxTracks))
        let left = summary.marks.count - tracks.reduce(0) { $0 + $1.marks.count } + summary.laterCount
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Payment timeline").font(.system(size: 13, weight: .semibold))
                Spacer()
                if left > 0 { Text("\(left) more not shown").font(.caption).foregroundStyle(.secondary) }
            }
            GeometryReader { geo in
                let width = geo.size.width - Self.names
                let layout = tracks.map { lanes($0.marks) }
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        SlateLabel("Client").padding(.leading, 14)
                            .frame(width: Self.names, height: Self.ruler, alignment: .leading)
                        ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                            Divider().opacity(0.7)
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 1.5).fill(Vivid.color(Vivid.mark(for: track.customerID)))
                                    .frame(width: 3, height: 16)
                                Text(store.customer(id: track.customerID)?.displayName ?? "No customer")
                                    .font(.callout).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.leading, 14).padding(.trailing, 6)
                            .frame(height: height(layout[index]) - 1)
                        }
                    }
                    .frame(width: Self.names)
                    .background(Color.primary.opacity(0.03))
                    Divider()
                    ZStack(alignment: .topLeading) {
                        ticks(width)
                        VStack(spacing: 0) {
                            Color.clear.frame(height: Self.ruler)
                            ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                                Divider().opacity(0.7)
                                ZStack(alignment: .topLeading) {
                                    Color.clear
                                    ForEach(Array(track.marks.enumerated()), id: \.element.id) { n, mark in
                                        clip(mark).offset(x: start(mark, width),
                                                          y: CGFloat(layout[index][n]) * Self.row + 4)
                                    }
                                }
                                .frame(height: height(layout[index]) - 1)
                            }
                        }
                        playhead.offset(x: x(0, width) - 5)
                    }
                    .clipped()
                }
            }
            .frame(height: Self.ruler + max(Self.row, tracks.reduce(0) { $0 + height(lanes($1.marks)) }))
            .overlay {
                if tracks.isEmpty {
                    Text("Sent invoices and scheduled payments appear here by due date.")
                        .font(.callout).foregroundStyle(.secondary).padding(.top, Self.ruler)
                }
            }
            .modifier(Panel())
        }
    }

    /// Rows are decided at the narrowest the track gets, so the panel's height
    /// is known up front; a wider window only spreads the clips further apart.
    private func lanes(_ marks: [HomeSummary.Mark]) -> [Int] {
        HomeSummary.lanes(starts: marks.map { start($0, 480) }, width: Self.clip, count: marks.count).map { $0 ?? 0 }
    }
    private func height(_ lanes: [Int]) -> CGFloat { CGFloat((lanes.max() ?? 0) + 1) * Self.row }
    private func start(_ mark: HomeSummary.Mark, _ width: CGFloat) -> CGFloat {
        min(x(mark.day, width) + 1, width - Self.clip - 4)
    }

    private func ticks(_ width: CGFloat) -> some View {
        let days = HomeSummary.days
        return ZStack(alignment: .topLeading) {
            Canvas { context, size in
                for day in days {
                    let week = day % 7 == 0, at = x(day, width)
                    var tick = Path()
                    tick.move(to: CGPoint(x: at, y: Self.ruler - (week ? 9 : 4)))
                    tick.addLine(to: CGPoint(x: at, y: Self.ruler))
                    context.stroke(tick, with: .color(.primary.opacity(week ? 0.45 : 0.2)), lineWidth: 1)
                    if week {
                        var line = Path()
                        line.move(to: CGPoint(x: at, y: Self.ruler))
                        line.addLine(to: CGPoint(x: at, y: size.height))
                        context.stroke(line, with: .color(.primary.opacity(0.05)), lineWidth: 1)
                    }
                }
            }
            ForEach([-14, 14, 28, 42], id: \.self) { day in
                Text(date(day)).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.secondary)
                    .offset(x: x(day, width) + 4, y: 4)
            }
            Text("Today").font(.system(size: 9.5, weight: .semibold, design: .monospaced)).foregroundStyle(Vivid.brass)
                .offset(x: x(0, width) + 9, y: 4)
        }
        .accessibilityHidden(true)
    }

    private var playhead: some View {
        VStack(spacing: 0) {
            Path { p in
                p.move(to: .zero); p.addLine(to: CGPoint(x: 11, y: 0)); p.addLine(to: CGPoint(x: 11, y: 8))
                p.addLine(to: CGPoint(x: 5.5, y: 14)); p.addLine(to: CGPoint(x: 0, y: 8)); p.closeSubpath()
            }
            .fill(Vivid.brass).frame(width: 11, height: 14)
            Rectangle().fill(Vivid.brass).frame(width: 1.5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func clip(_ mark: HomeSummary.Mark) -> some View {
        let late = mark.day < 0 && mark.invoiceID != nil
        let color = late ? Color(nsColor: StatusTone.overdue.hue) : Vivid.color(Vivid.mark(for: mark.customerID))
        let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        let who = store.customer(id: mark.customerID)?.displayName ?? "No customer"
        let words = "\(who), \(Fmt.currency(mark.amount, code: mark.code)), "
            + (mark.invoiceID == nil ? "not billed yet, " : late ? "overdue, " : "") + "due \(Fmt.shortDate(mark.date))"
        return Button {
            if let id = mark.invoiceID { open(id) } else {
                focus.projectID = mark.projectID
                focus.requestedSection = .projects
            }
        } label: {
            Text(Fmt.currency(mark.amount, code: mark.code))
                .font(.caption.weight(.medium)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
                .padding(.horizontal, 7)
                .frame(width: Self.clip, height: Self.row - 9, alignment: .leading)
                .background(color.opacity(mark.invoiceID == nil ? 0.08 : 0.38))
                .background(Color(nsColor: .windowBackgroundColor))
                .clipShape(shape)
                // Dashed: agreed, but no invoice exists for it.
                .overlay {
                    shape.strokeBorder(color.opacity(0.9),
                                       style: StrokeStyle(lineWidth: 1, dash: mark.invoiceID == nil ? [4, 3] : []))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(words)
        .accessibilityLabel(words)
    }

    private func x(_ day: Int, _ width: CGFloat) -> CGFloat {
        let range = HomeSummary.days
        return CGFloat(max(day, range.lowerBound) - range.lowerBound) / CGFloat(range.count) * width
    }

    private func date(_ day: Int) -> String {
        (Calendar.current.date(byAdding: .day, value: day, to: Date()) ?? Date())
            .formatted(.dateTime.month(.abbreviated).day())
    }
}
