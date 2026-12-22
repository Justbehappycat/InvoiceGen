import SwiftUI

struct ReportView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var focus: AppFocus
    @AppStorage("reportPeriod") private var period: ReportPeriod = .yearToDate
    @State private var currency: String?
    @State private var showsTable = false
    @State private var showsAll = false

    var body: some View {
        let currencies = Report.currencies(store.data)
        let code = currency.flatMap { currencies.contains($0) ? $0 : nil } ?? currencies[0]
        let report = Report(data: store.data, period: period, currency: code)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                TitleCard(kind: .levels, label: "Report", title: period.title(), detail: report.dates) {
                    Menu {
                        Button("PDF Summary…") { ReportExport.savePDF(report, business: store.data.business) }
                        Button("Spreadsheet (CSV)…") {
                            ReportExport.saveCSV(report, customers: store.data.customers, projects: store.data.projects)
                        }
                    } label: { Label("Export", systemImage: "square.and.arrow.down") }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .disabled(report.isEmpty)
                        .help("Save this report as a PDF, or its invoices as a spreadsheet")
                }
                periods(currencies, code)
                if report.isEmpty {
                    Text("Nothing invoiced or paid in this period.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 36)
                        .modifier(Panel())
                } else {
                    figures(report)
                    ReportChart(report: report)
                    monthTable(report)
                    table("Clients", report.clients, report) { focus.customerID = $0; focus.requestedSection = .customers }
                    if !report.jobs.isEmpty {
                        table("Projects", report.jobs, report) { focus.projectID = $0; focus.requestedSection = .projects }
                    }
                    notes(report)
                }
            }
            .padding(20)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("Reports")
        .navigationSubtitle("")
    }

    // MARK: Period

    private func periods(_ currencies: [String], _ code: String) -> some View {
        let years = Report.pastYears(store.data)
        return HStack(spacing: 6) {
            ForEach(ReportPeriod.rolling) { chip($0) }
            if !years.isEmpty { Divider().frame(height: 16).padding(.horizontal, 4) }
            ForEach(years.prefix(4), id: \.self) { chip(.year($0)) }
            if years.count > 4 {
                Menu("Earlier") {
                    ForEach(years.dropFirst(4), id: \.self) { year in
                        Button(String(year)) { period = .year(year) }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            Spacer(minLength: 0)
            if currencies.count > 1 {
                Picker("Currency", selection: Binding(get: { code }, set: { currency = $0 })) {
                    ForEach(currencies, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().fixedSize()
                .help("Each currency is reported on its own")
            }
        }
    }

    private func chip(_ item: ReportPeriod) -> some View {
        let on = item == period
        return Button { period = item } label: {
            Text(item.short)
                .font(.callout.weight(on ? .semibold : .regular)).monospacedDigit()
                .padding(.horizontal, 11).frame(height: 26)
                .foregroundStyle(on ? Color(nsColor: .windowBackgroundColor) : .primary)
                .background(on ? Color.primary.opacity(0.85) : Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.title())
        .accessibilityLabel(item.title())
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Figures

    private func figures(_ report: Report) -> some View {
        func money(_ value: Decimal) -> String { Fmt.currency(value, code: report.currency) }
        let clients = "\(report.payingClients) paying client\(report.payingClients == 1 ? "" : "s")"
        return SlateRow(weights: []) {
            FactCell(label: "Received", value: money(report.received),
                     tint: report.received > 0 ? StatusTone.paid.text : .secondary, first: true,
                     note: report.change() ?? clients)
            FactCell(label: "Invoiced", value: money(report.invoiced),
                     note: "\(report.invoiceCount) invoice\(report.invoiceCount == 1 ? "" : "s")")
            FactCell(label: "Still owed", value: money(report.owed),
                     tint: report.owed > 0 ? StatusTone.overdue.text : .secondary, note: "On these invoices")
            if report.tax != 0 {
                FactCell(label: "Tax received", value: money(report.tax), note: "Part of received")
            }
            FactCell(label: "Time to be paid", value: report.daysToPay.map { "\($0) day\($0 == 1 ? "" : "s")" } ?? "–",
                     tint: report.daysToPay == nil ? .secondary : .primary,
                     note: report.daysToPay == nil ? "No payment dates yet" : "On average")
        }
        .modifier(Panel())
    }

    // MARK: Tables

    private enum Column { static let money: CGFloat = 104 }

    private func amounts(_ values: [Decimal], _ code: String) -> some View {
        ForEach(Array(values.enumerated()), id: \.offset) { _, value in
            Text(value == 0 ? "–" : Fmt.currency(value, code: code))
                .monospacedDigit()
                .foregroundStyle(value == 0 ? .secondary : .primary)
                .lineLimit(1).minimumScaleFactor(0.7)
                .frame(width: Column.money, alignment: .trailing)
        }
    }

    private func header(_ first: String, _ rest: [String]) -> some View {
        HStack(spacing: 12) {
            SlateLabel(first).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(rest, id: \.self) { SlateLabel($0).frame(width: Column.money, alignment: .trailing) }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.primary.opacity(0.03))
    }

    private func table(_ title: String, _ lines: [Report.Line], _ report: Report, open: @escaping (UUID) -> Void) -> some View {
        let shown = showsAll ? lines : Array(lines.prefix(10))
        let top = lines.map(\.received).max() ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(spacing: 0) {
                header(title == "Clients" ? "Client" : "Project", ["Received", "Invoiced", "Still owed"])
                ForEach(shown) { line in
                    Divider().opacity(0.7)
                    Button { if let key = line.key { open(key) } } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Text(line.name).fontWeight(.medium).lineLimit(1)
                                    Text("\(line.count) invoice\(line.count == 1 ? "" : "s")")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                GeometryReader { geo in
                                    let part = top > 0 ? NSDecimalNumber(decimal: line.received / top).doubleValue : 0
                                    Capsule().fill(ReportChart.received).frame(width: max(part > 0 ? 3 : 0, geo.size.width * min(max(part, 0), 1)))
                                }
                                .frame(height: 4)
                                .accessibilityHidden(true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            amounts([line.received, line.invoiced, line.owed], report.currency)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(line.key == nil)
                }
                if lines.count > shown.count {
                    Divider().opacity(0.7)
                    Button("Show \(lines.count - shown.count) more") { showsAll = true }
                        .buttonStyle(.borderless).padding(10)
                }
            }
            .modifier(Panel())
        }
    }

    private func monthTable(_ report: Report) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { showsTable.toggle() } label: {
                Label(showsTable ? "Hide the figures" : "Show the figures \(report.byYear ? "by year" : "by month")",
                      systemImage: showsTable ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.borderless)
            if showsTable {
                VStack(spacing: 0) {
                    header(report.byYear ? "Year" : "Month", ["Received", "Invoiced"])
                    ForEach(report.buckets) { bucket in
                        Divider().opacity(0.7)
                        HStack(spacing: 12) {
                            Text(report.name(bucket)).frame(maxWidth: .infinity, alignment: .leading)
                            amounts([bucket.received, bucket.invoiced], report.currency)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 6)
                    }
                }
                .modifier(Panel())
            }
        }
        .padding(.top, -10)
    }

    private func notes(_ report: Report) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(ReportExport.notes(report), id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
            if report.undated > 0 {
                Text("To set one, open the invoice, click its dates and change Paid on.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

/// Two bars a month: what came in, over what was billed. Sage carries the
/// answer and invoiced stays grey, because two palette hues side by side are
/// too close to tell apart.
struct ReportChart: View {
    static let received = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? Vivid.ns(0x95A478) : Vivid.ns(0x7D8F5A)
    })
    static let invoiced = Color.primary.opacity(0.24)

    let report: Report
    var height: CGFloat = 170
    var framed = true
    @State private var pointed: Date?

    /// A round number at or above the tallest bar.
    static func ceiling(_ value: Double) -> Double {
        guard value > 0 else { return 1 }
        let power = pow(10, floor(log10(value)))
        return ([1, 1.5, 2, 3, 4, 5, 8, 10].first { $0 * power >= value } ?? 10) * power
    }

    static func tick(_ value: Double) -> String {
        func short(_ n: Double) -> String { n == n.rounded() ? String(Int(n)) : String(format: "%.1f", n) }
        return value >= 1_000_000 ? short(value / 1_000_000) + "M" : value >= 1000 ? short(value / 1000) + "K" : short(value)
    }

    private func number(_ value: Decimal) -> Double { max(0, NSDecimalNumber(decimal: value).doubleValue) }

    /// Few enough names that none touch: every one, or every third, sixth…
    private func isNamed(_ index: Int) -> Bool {
        let n = report.buckets.count
        return index % (n <= 13 ? 1 : n <= 24 ? 3 : 6) == 0
    }

    var body: some View {
        let top = Self.ceiling(report.buckets.map { max(number($0.received), number($0.invoiced)) }.max() ?? 0)
        let chart = VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Text(report.byYear ? "By year" : "By month").font(.headline)
                Spacer(minLength: 0)
                if let bucket = report.buckets.first(where: { $0.start == pointed }) {
                    Text(report.name(bucket)).fontWeight(.medium)
                    key(Self.received, "Received " + Fmt.currency(bucket.received, code: report.currency))
                    key(Self.invoiced, "Invoiced " + Fmt.currency(bucket.invoiced, code: report.currency))
                } else {
                    key(Self.received, "Received")
                    key(Self.invoiced, "Invoiced")
                }
            }
            .font(.callout).monospacedDigit()
            .lineLimit(1)
            HStack(alignment: .top, spacing: 8) {
                // Centred on the lines, so the top one hangs above them.
                ZStack(alignment: .topTrailing) {
                    ForEach([0.0, 0.5, 1.0], id: \.self) { part in
                        Text(Self.tick(top * part)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            .frame(height: 14).offset(y: height * (1 - part) - 7)
                    }
                }
                .frame(width: 34, height: height, alignment: .topTrailing)
                bars(top)
            }
        }
        if framed { chart.padding(14).modifier(Panel()) } else { chart }
    }

    private func key(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 9, height: 9)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private func bars(_ top: Double) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(report.buckets.enumerated()), id: \.element.id) { index, bucket in
                VStack(spacing: 5) {
                    HStack(alignment: .bottom, spacing: 2) {
                        bar(number(bucket.received) / top, Self.received)
                        bar(number(bucket.invoiced) / top, Self.invoiced)
                    }
                    .padding(.horizontal, report.buckets.count > 13 ? 1 : 5)
                    .frame(maxWidth: .infinity)
                    .frame(height: height, alignment: .bottom)
                    .background(Color.primary.opacity(bucket.start == pointed ? 0.06 : 0))
                    // Laid over, so a long name never widens its own month.
                    Color.clear.frame(height: 14).overlay {
                        if isNamed(index) { Text(label(bucket)).font(.caption).foregroundStyle(.secondary).fixedSize() }
                    }
                }
                .contentShape(Rectangle())
                .onHover { inside in
                    if inside { pointed = bucket.start } else if pointed == bucket.start { pointed = nil }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(report.name(bucket))
                .accessibilityValue("Received \(Fmt.currency(bucket.received, code: report.currency)), "
                                    + "invoiced \(Fmt.currency(bucket.invoiced, code: report.currency))")
            }
        }
        .background(alignment: .top) {
            ZStack(alignment: .top) {
                ForEach([0.0, 0.5, 1.0], id: \.self) { part in
                    Rectangle().fill(Color.primary.opacity(part == 0 ? 0.25 : 0.08)).frame(height: 1).offset(y: height * (1 - part))
                }
            }
        }
    }

    private func label(_ bucket: Report.Bucket) -> String {
        if report.byYear { return bucket.start.formatted(.dateTime.year()) }
        return bucket.start.formatted(report.buckets.count > 13 ? .dateTime.month(.abbreviated).year(.twoDigits) : .dateTime.month(.abbreviated))
    }

    private func bar(_ part: Double, _ color: Color) -> some View {
        let tall = part > 0 ? max(2, height * part) : 0
        return TopRounded(radius: min(3, tall / 2)).fill(color)
            .frame(maxWidth: 22).frame(height: tall)
    }

    /// Rounded where the figure is, square on the baseline.
    private struct TopRounded: Shape {
        let radius: CGFloat
        func path(in rect: CGRect) -> Path {
            var path = Path()
            let r = min(radius, rect.width / 2)
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
            path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
            path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.closeSubpath()
            return path
        }
    }
}

/// The sidebar beside a report: every period with what came in, to compare at a glance.
struct SidebarReports: View {
    @EnvironmentObject var store: AppStore
    @AppStorage("reportPeriod") private var period: ReportPeriod = .yearToDate

    var body: some View {
        let years = Report.pastYears(store.data)
        List {
            Section("Received") { ForEach(ReportPeriod.rolling) { row($0) } }
            if !years.isEmpty {
                Section("By year") { ForEach(years, id: \.self) { row(.year($0)) } }
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ item: ReportPeriod) -> some View {
        let currency = Report.currencies(store.data)[0]
        let report = Report(data: store.data, period: item, currency: currency)
        return Button { period = item } label: {
            HStack(spacing: 6) {
                Text(item.title()).fontWeight(item == period ? .semibold : .regular)
                Spacer(minLength: 4)
                Text(Fmt.currency(report.received, code: currency))
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(item == period ? .isSelected : [])
    }
}
