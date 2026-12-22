import SwiftUI

extension Invoice {
    var tone: StatusTone {
        isOverdue ? .overdue : status == .paid ? .paid : status == .sent ? .sent : .draft
    }
}

/// The sidebar beside Home: jobs and clients to go straight to, not the
/// invoices again, which Home itself is showing. Searching looks through all three.
struct SidebarHome: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var focus: AppFocus
    @Binding var section: SidebarSection
    let search: String

    private func matches(_ words: String...) -> Bool {
        search.isEmpty || words.contains { $0.localizedCaseInsensitiveContains(search) }
    }

    private var projects: [Project] {
        let found = store.data.projects
            .filter { (!$0.isArchived || !search.isEmpty)
                && matches($0.displayName, store.customer(id: $0.customerID)?.displayName ?? "") }
            .sorted { $0.createdAt > $1.createdAt }
        return Array(found.prefix(search.isEmpty ? 6 : 20))
    }

    /// The clients billed most recently.
    private var clients: [Customer] {
        var latest: [UUID: Date] = [:]
        for invoice in store.activeInvoices {
            guard let id = invoice.customerID else { continue }
            latest[id] = max(latest[id] ?? .distantPast, invoice.issueDate)
        }
        let found = store.data.customers
            .filter { matches($0.displayName, $0.email) }
            .sorted {
                let (a, b) = (latest[$0.id] ?? .distantPast, latest[$1.id] ?? .distantPast)
                return a != b ? a > b : $0.displayName < $1.displayName
            }
        return Array(found.prefix(search.isEmpty ? 6 : 20))
    }

    private var invoices: [Invoice] {
        guard !search.isEmpty else { return [] }
        return Array(store.activeInvoices.filter {
            matches($0.number, store.customer(id: $0.customerID)?.displayName ?? "")
                || $0.items.contains { matches($0.title) }
        }.prefix(20))
    }

    var body: some View {
        let (projects, clients, invoices) = (projects, clients, invoices)
        List {
            if !invoices.isEmpty {
                Section("Invoices") {
                    ForEach(invoices) { invoice in
                        InvoiceRow(invoice: invoice, customer: store.customer(id: invoice.customerID))
                            .modifier(Opens { focus.select([invoice.id]); section = .invoices })
                    }
                }
            }
            if !projects.isEmpty {
                Section("In production") {
                    ForEach(projects) { project in
                        job(project).modifier(Opens { focus.projectID = project.id; section = .projects })
                    }
                }
            }
            if !clients.isEmpty {
                Section(search.isEmpty ? "Recent clients" : "Clients") {
                    ForEach(clients) { client in
                        HStack(spacing: 8) {
                            CustomerMark(customer: client, size: 20)
                            Text(client.displayName).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .modifier(Opens { focus.customerID = client.id; section = .customers })
                    }
                }
            }
            if projects.isEmpty, clients.isEmpty, invoices.isEmpty {
                Text(search.isEmpty ? "Your jobs and clients show up here." : "Nothing matches “\(search)”.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
    }

    private func job(_ project: Project) -> some View {
        let payments = project.milestones.sorted { $0.dueDate < $1.dueDate }
        let tones = payments.map { store.billedInvoice(for: $0)?.tone }
        let paid = tones.filter { $0 == .paid }.count
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(Vivid.color(Vivid.mark(for: project.customerID))).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(project.displayName).lineLimit(1)
                Spacer(minLength: 4)
                if !payments.isEmpty {
                    Text("\(paid)/\(payments.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .help("\(paid) of \(payments.count) payments paid")
                        .accessibilityLabel("\(paid) of \(payments.count) payments paid")
                }
            }
            if !payments.isEmpty {
                // The project's filmstrip, in miniature.
                HStack(spacing: 2) {
                    ForEach(Array(tones.enumerated()), id: \.offset) { _, tone in
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(tone.map { Color(nsColor: $0.hue) } ?? Color.primary.opacity(0.14))
                    }
                }
                .frame(height: 5)
                .padding(.leading, 13)
                .accessibilityHidden(true)
            }
        }
    }

    private struct Opens: ViewModifier {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        func body(content: Content) -> some View {
            Button(action: action) { content.padding(.vertical, 2).contentShape(Rectangle()) }
                .buttonStyle(.plain)
        }
    }
}

/// What is owed, on a frame of film at the foot of the sidebar. In every
/// section and always the same height, so nothing around it moves.
struct OwedFrame: View {
    let summary: HomeSummary
    let currency: String
    let open: () -> Void

    private func words(_ sums: [HomeSummary.Sum]) -> String {
        sums.isEmpty ? Fmt.currency(0, code: currency)
            : sums.map { Fmt.currency($0.amount, code: $0.code) }.joined(separator: " + ")
    }

    /// How much of it is late. Only in one currency: two can't share a bar.
    private var late: Double? {
        guard summary.owed.count == 1, let owed = summary.owed.first, owed.amount > 0 else { return nil }
        let overdue = summary.overdue.first?.amount ?? 0
        return NSDecimalNumber(decimal: overdue / owed.amount).doubleValue
    }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 5) {
                // Plain white, not .secondary: the sidebar blends that with what is
                // behind it, which turns it dark in light mode.
                SlateLabel("Outstanding", color: .white.opacity(0.6))
                Text(words(summary.owed))
                    .font(.system(size: 17, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.6)
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        if let late {
                            if late > 0 {
                                Capsule().fill(Color(nsColor: StatusTone.overdue.hue))
                                    .frame(width: late >= 1 ? nil : max(4, (geo.size.width - 2) * late))
                            }
                            if late < 1 { Capsule().fill(Color(nsColor: StatusTone.sent.hue)) }
                        } else {
                            Capsule().fill(Color.white.opacity(0.14))
                        }
                    }
                }
                .frame(height: 4)
                .accessibilityHidden(true)
                Text(summary.overdueCount > 0 ? "\(words(summary.overdue)) overdue" : "Nothing overdue")
                    .font(.caption)
                    .foregroundStyle(summary.overdueCount > 0 ? Vivid.color(0xE8B5A2) : .white.opacity(0.6))
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 19)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { FilmBase() }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
        .help("Sent and not yet paid. Click for Home.")
    }
}
