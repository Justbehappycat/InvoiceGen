import Foundation

/// The stretch of time a report covers. Stored by its raw value: "ytd", "1y",
/// "3y", "all" or a year.
enum ReportPeriod: RawRepresentable, Hashable, Identifiable {
    case yearToDate, twelveMonths, threeYears, all
    case year(Int)

    init?(rawValue: String) {
        switch rawValue {
        case "ytd": self = .yearToDate
        case "1y": self = .twelveMonths
        case "3y": self = .threeYears
        case "all": self = .all
        default:
            guard let year = Int(rawValue), (1970...9999).contains(year) else { return nil }
            self = .year(year)
        }
    }

    var rawValue: String {
        switch self {
        case .yearToDate: return "ytd"
        case .twelveMonths: return "1y"
        case .threeYears: return "3y"
        case .all: return "all"
        case .year(let year): return String(year)
        }
    }
    var id: String { rawValue }

    var short: String {
        switch self {
        case .yearToDate: return "YTD"
        case .twelveMonths: return "1Y"
        case .threeYears: return "3Y"
        case .all: return "All"
        case .year(let year): return String(year)
        }
    }

    func title(now: Date = Date(), calendar: Calendar = .current) -> String {
        switch self {
        case .yearToDate: return "\(String(calendar.component(.year, from: now))) so far"
        case .twelveMonths: return "Last 12 months"
        case .threeYears: return "Last 3 years"
        case .all: return "All time"
        case .year(let year): return String(year)
        }
    }

    static let rolling: [ReportPeriod] = [.yearToDate, .twelveMonths, .threeYears, .all]
}

/// A summary of the money over a period, in one currency.
///
/// Received counts money on the day it was paid. Invoiced counts invoices that
/// went out, on their own date. The two are different questions, so both are
/// shown and never mixed. Drafts were never sent and trash is not business, so
/// neither is invoiced; archived invoices are finished, not undone, and count.
struct Report {
    struct Bucket: Identifiable, Equatable {
        let start: Date
        var received: Decimal = 0
        var invoiced: Decimal = 0
        var id: Date { start }
    }

    struct Line: Identifiable, Equatable {
        /// Nil for invoices with no customer.
        let key: UUID?
        let name: String
        var received: Decimal = 0
        var invoiced: Decimal = 0
        var owed: Decimal = 0
        var count = 0
        var id: String { key?.uuidString ?? "none" }
    }

    let period: ReportPeriod
    let currency: String
    /// Up to but not including `end`.
    let start: Date, end: Date
    let byYear: Bool

    var received: Decimal = 0
    var invoiced: Decimal = 0
    var owed: Decimal = 0
    /// The tax share of what was received.
    var tax: Decimal = 0
    var invoiceCount = 0
    var payingClients = 0
    /// Average days from invoice to payment, where the payment date is known.
    var daysToPay: Int?
    /// Payments with no date on record, counted on their invoice date.
    var undated = 0
    /// Received over the same stretch before this one.
    var before: Decimal?
    var buckets: [Bucket] = []
    var clients: [Line] = []
    var jobs: [Line] = []
    var invoices: [Invoice] = []

    init(data: AppData, period: ReportPeriod, currency: String? = nil,
         now: Date = Date(), calendar: Calendar = .current) {
        let code = currency ?? data.business.currencyCode
        let live = data.invoices.filter { !$0.isTrashed && $0.currencyCode == code }
        self.period = period
        self.currency = code

        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
        func monthStart(_ date: Date) -> Date { calendar.dateInterval(of: .month, for: date)!.start }
        func yearStart(_ date: Date) -> Date { calendar.dateInterval(of: .year, for: date)!.start }
        func add(_ unit: Calendar.Component, _ n: Int, _ date: Date) -> Date { calendar.date(byAdding: unit, value: n, to: date)! }

        let start: Date, end: Date
        var shift: (Calendar.Component, Int)?
        switch period {
        case .yearToDate:
            (start, end, shift) = (yearStart(now), tomorrow, (.year, -1))
        case .twelveMonths:
            // Whole months, this one included, so the bars are twelve months.
            (start, end, shift) = (add(.month, -11, monthStart(now)), tomorrow, (.month, -12))
        case .threeYears:
            (start, end, shift) = (add(.month, -35, monthStart(now)), tomorrow, (.month, -36))
        case .year(let year):
            let first = calendar.date(from: DateComponents(year: year, month: 1, day: 1))!
            (start, end, shift) = (first, add(.year, 1, first), (.year, -1))
        case .all:
            let dates = live.flatMap { [$0.issueDate, $0.receivedOn] }
            start = monthStart(dates.min() ?? now)
            end = max(tomorrow, add(.day, 1, calendar.startOfDay(for: dates.max() ?? now)))
        }
        self.start = start
        self.end = end
        byYear = (calendar.dateComponents([.month], from: start, to: end).month ?? 0) > 36

        let unit: Calendar.Component = byYear ? .year : .month
        var at = byYear ? yearStart(start) : start
        while at < end { buckets.append(Bucket(start: at)); at = add(unit, 1, at) }
        let slot = Dictionary(uniqueKeysWithValues: buckets.enumerated().map { ($1.start, $0) })
        func index(_ date: Date) -> Int? { slot[byYear ? yearStart(date) : monthStart(date)] }

        let customers = Dictionary(data.customers.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let projects = Dictionary(data.projects.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        var byClient: [UUID?: Line] = [:], byJob: [UUID?: Line] = [:]
        var waits: [Int] = []

        for invoice in live {
            let issued = invoice.status != .draft && invoice.issueDate >= start && invoice.issueDate < end
            let paid = invoice.amountPaid != 0 && invoice.receivedOn >= start && invoice.receivedOn < end
            guard issued || paid else { continue }
            invoices.append(invoice)

            let client = invoice.customerID.flatMap { customers[$0] == nil ? nil : $0 }
            var line = byClient[client] ?? Line(key: client, name: client.flatMap { customers[$0] } ?? "No customer")
            let job = invoice.projectID.flatMap { projects[$0] == nil ? nil : $0 }
            var jobLine = byJob[job] ?? Line(key: job, name: job.flatMap { projects[$0] } ?? "")
            line.count += 1
            jobLine.count += 1

            if issued {
                invoiced += invoice.total
                invoiceCount += 1
                line.invoiced += invoice.total
                jobLine.invoiced += invoice.total
                if let i = index(invoice.issueDate) { buckets[i].invoiced += invoice.total }
                if invoice.status == .sent, !invoice.isArchived, invoice.amountDue > 0 {
                    owed += invoice.amountDue
                    line.owed += invoice.amountDue
                    jobLine.owed += invoice.amountDue
                }
            }
            if paid {
                received += invoice.amountPaid
                line.received += invoice.amountPaid
                jobLine.received += invoice.amountPaid
                if let i = index(invoice.receivedOn) { buckets[i].received += invoice.amountPaid }
                if invoice.total != 0 { tax += (invoice.taxAmount * invoice.amountPaid / invoice.total).rounded(2) }
                if let paidAt = invoice.paidAt {
                    if invoice.amountDue <= 0 {
                        waits.append(max(0, calendar.dateComponents(
                            [.day], from: calendar.startOfDay(for: invoice.issueDate),
                            to: calendar.startOfDay(for: paidAt)).day ?? 0))
                    }
                } else { undated += 1 }
            }
            byClient[client] = line
            if job != nil { byJob[job] = jobLine }
        }

        func ranked(_ lines: [UUID?: Line]) -> [Line] {
            lines.values.sorted {
                if $0.received != $1.received { return $0.received > $1.received }
                if $0.invoiced != $1.invoiced { return $0.invoiced > $1.invoiced }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        clients = ranked(byClient)
        jobs = ranked(byJob)
        payingClients = clients.filter { $0.key != nil && $0.received > 0 }.count
        daysToPay = waits.isEmpty ? nil : Int((Double(waits.reduce(0, +)) / Double(waits.count)).rounded())
        invoices.sort { $0.issueDate != $1.issueDate ? $0.issueDate < $1.issueDate : $0.number.localizedStandardCompare($1.number) == .orderedAscending }

        if let shift {
            let (from, to) = (add(shift.0, shift.1, start), add(shift.0, shift.1, end))
            let sum = live.filter { $0.receivedOn >= from && $0.receivedOn < to }.reduce(Decimal(0)) { $0 + $1.amountPaid }
            before = sum > 0 ? sum : nil
        }
    }

    var isEmpty: Bool { invoices.isEmpty }

    /// "Up 12% on 2025", only when there is something to compare with.
    func change(calendar: Calendar = .current) -> String? {
        guard let before else { return nil }
        let percent = Int((NSDecimalNumber(decimal: (received - before) / before).doubleValue * 100).rounded())
        let year = calendar.component(.year, from: start)
        let than: String
        switch period {
        case .yearToDate: than = "on the same dates in \(String(year - 1))"
        case .year: than = "on \(String(year - 1))"
        case .twelveMonths: than = "on the 12 months before"
        case .threeYears: than = "on the 3 years before"
        case .all: return nil
        }
        return percent == 0 ? "Level with " + than.dropFirst(3) : "\(percent > 0 ? "Up" : "Down") \(abs(percent))% \(than)"
    }

    var dates: String {
        let last = Calendar.current.date(byAdding: .day, value: -1, to: end)!
        return "\(Fmt.shortDate(start)) to \(Fmt.shortDate(last))"
    }

    func name(_ bucket: Bucket) -> String {
        bucket.start.formatted(byYear ? .dateTime.year() : .dateTime.month(.abbreviated).year())
    }

    /// Years before this one with any business in them, newest first.
    static func pastYears(_ data: AppData, now: Date = Date(), calendar: Calendar = .current) -> [Int] {
        let this = calendar.component(.year, from: now)
        var years = Set<Int>()
        for invoice in data.invoices where !invoice.isTrashed {
            if invoice.status != .draft { years.insert(calendar.component(.year, from: invoice.issueDate)) }
            if invoice.amountPaid != 0 { years.insert(calendar.component(.year, from: invoice.receivedOn)) }
        }
        return years.filter { $0 < this }.sorted(by: >)
    }

    /// The business's own currency first, then any others in use.
    static func currencies(_ data: AppData) -> [String] {
        let used = Set(data.invoices.filter { !$0.isTrashed && ($0.status != .draft || $0.amountPaid != 0) }.map(\.currencyCode))
        let home = data.business.currencyCode
        return (used.contains(home) || used.isEmpty ? [home] : []) + used.subtracting([home]).sorted()
    }

    /// Every invoice behind the figures, one per row.
    func csv(customers: [Customer], projects: [Project]) -> String {
        func cell(_ text: String) -> String {
            // A spreadsheet runs a cell that starts like a formula.
            let safe = text.first.map { "=+-@\t\r".contains($0) } == true ? "'" + text : text
            return safe.contains { ",\"\n\r".contains($0) } ? "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : safe
        }
        func amount(_ value: Decimal) -> String { NSDecimalNumber(decimal: value.rounded(2)).stringValue }
        let clientNames = Dictionary(customers.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let jobNames = Dictionary(projects.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        var rows = ["Invoice,Client,Project,Invoice date,Due date,Paid on,Status,Currency,Subtotal,Discount,Tax,Total,Paid,Amount due"]
        for i in invoices {
            rows.append([
                cell(i.number), cell(i.customerID.flatMap { clientNames[$0] } ?? ""), cell(i.projectID.flatMap { jobNames[$0] } ?? ""),
                Fmt.fileDate(i.issueDate), Fmt.fileDate(i.dueDate), i.paidAt.map(Fmt.fileDate) ?? "",
                i.status.label, i.currencyCode, amount(i.subtotal), amount(i.discountAmount), amount(i.taxAmount),
                amount(i.total), amount(i.amountPaid), amount(i.amountDue)
            ].joined(separator: ","))
        }
        return rows.joined(separator: "\r\n") + "\r\n"
    }
}
