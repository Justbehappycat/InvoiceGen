import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// A report on paper, and the invoices behind it as a spreadsheet.
@MainActor
enum ReportExport {
    static func notes(_ report: Report) -> [String] {
        var notes = ["Received counts money on the day it was paid. Invoiced counts sent and paid invoices on their invoice date. "
                     + "Drafts and deleted invoices are left out, and expenses aren't tracked, so this isn't profit."]
        if report.undated > 0 {
            notes.append("\(report.undated) payment\(report.undated == 1 ? " has" : "s have") no payment date on record, "
                         + "so \(report.undated == 1 ? "it counts" : "they count") on the invoice date.")
        }
        return notes
    }

    private static func fileName(_ report: Report, _ type: String) -> String {
        "Report_\(report.period.title().replacingOccurrences(of: " ", with: "-"))_\(report.currency).\(type)"
    }

    static func savePDF(_ report: Report, business: BusinessProfile) {
        guard let data = pdf(report, business: business) else { NSSound.beep(); return }
        save(data, fileName(report, "pdf"), .pdf)
    }

    static func saveCSV(_ report: Report, customers: [Customer], projects: [Project]) {
        // The mark tells Excel the file is UTF-8; without it accents break.
        save(Data(("\u{FEFF}" + report.csv(customers: customers, projects: projects)).utf8),
             fileName(report, "csv"), .commaSeparatedText)
    }

    private static func save(_ data: Data, _ name: String, _ type: UTType) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url, options: .atomic) } catch { NSAlert(error: error).runModal(); return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: Paper

    enum Row: Equatable {
        case heading(String, [String])
        case line(String, [Decimal])
    }

    static func rows(_ report: Report) -> [Row] {
        func section(_ title: String, _ lines: [Report.Line]) -> [Row] {
            lines.isEmpty ? [] : [.heading(title, ["Received", "Invoiced", "Still owed"])]
                + lines.map { .line($0.name, [$0.received, $0.invoiced, $0.owed]) }
        }
        return section("Clients", report.clients) + section("Projects", report.jobs)
            + [.heading(report.byYear ? "By year" : "By month", ["Received", "Invoiced"])]
            + report.buckets.filter { $0.received != 0 || $0.invoiced != 0 }.map { .line(report.name($0), [$0.received, $0.invoiced]) }
    }

    /// The first sheet also carries the figures and the chart. A heading is
    /// never left alone at the foot of a sheet, and a table that runs over
    /// repeats its own at the top of the next.
    static func pages(_ rows: [Row], first: Int = 17, rest: Int = 31) -> [[Row]] {
        func weight(_ row: Row) -> Int { if case .heading = row { return 2 } else { return 1 } }
        var pages: [[Row]] = [[]], used = 0, heading: Row?
        for row in rows {
            let room = pages.count == 1 ? first : rest
            let needed = weight(row) + (weight(row) == 2 ? 1 : 0)
            if used + needed > room {
                pages.append([])
                used = 0
                if weight(row) == 1, case .heading(let title, let columns) = heading {
                    pages[pages.count - 1].append(.heading(title + ", continued", columns))
                    used = 2
                }
            }
            if weight(row) == 2 { heading = row }
            pages[pages.count - 1].append(row)
            used += weight(row)
        }
        return pages
    }

    static func pdf(_ report: Report, business: BusinessProfile) -> Data? {
        let size = CGSize(width: InvoiceDocumentView.pageWidth, height: InvoiceDocumentView.pageHeight)
        let output = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: output as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        let sheets = pages(rows(report))
        for (index, rows) in sheets.enumerated() {
            let renderer = ImageRenderer(content: Sheet(report: report, business: business, rows: rows, page: index + 1, of: sheets.count)
                .frame(width: size.width, height: size.height))
            renderer.render { _, draw in
                context.beginPDFPage(nil)
                context.setFillColor(NSColor.white.cgColor)
                context.fill(box)
                draw(context)
                context.endPDFPage()
            }
        }
        context.closePDF()
        return output as Data
    }

    private struct Sheet: View {
        let report: Report
        let business: BusinessProfile
        let rows: [Row]
        let page: Int, of: Int

        private func money(_ value: Decimal) -> String { Fmt.currency(value, code: report.currency) }

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text(page == 1 ? report.period.title() : "\(report.period.title()), continued")
                        .font(.system(size: page == 1 ? 26 : 14, weight: .semibold))
                    Spacer()
                    Text(business.name).font(.system(size: 11, weight: .medium))
                }
                if page == 1 {
                    Text("Income report, \(report.dates), in \(report.currency)")
                        .font(.system(size: 11)).foregroundStyle(.secondary).padding(.top, 4)
                    HStack(alignment: .top, spacing: 0) {
                        figure("Received", money(report.received), report.change() ?? "")
                        figure("Invoiced", money(report.invoiced), "\(report.invoiceCount) invoice\(report.invoiceCount == 1 ? "" : "s")")
                        figure("Still owed", money(report.owed), "On these invoices")
                        if report.tax != 0 { figure("Tax received", money(report.tax), "Part of received") }
                        if let days = report.daysToPay { figure("Time to be paid", "\(days) day\(days == 1 ? "" : "s")", "On average") }
                    }
                    .padding(.vertical, 16)
                    ReportChart(report: report, height: 110, framed: false).padding(.bottom, 4)
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in line(row) }
                Spacer(minLength: 0)
                HStack(alignment: .bottom) {
                    if page == of {
                        Text(ReportExport.notes(report).joined(separator: " ")).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 24)
                    Text("Page \(page) of \(of)").fixedSize()
                }
                .font(.system(size: 8.5)).foregroundStyle(.secondary)
            }
            .padding(48)
            .foregroundStyle(.black)
            .background(.white)
            .environment(\.colorScheme, .light)
        }

        private func figure(_ label: String, _ value: String, _ note: String) -> some View {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.system(size: 9)).foregroundStyle(.secondary)
                Text(value).font(.system(size: 15, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                Text(note).font(.system(size: 8.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        @ViewBuilder private func line(_ row: Row) -> some View {
            switch row {
            case .heading(let title, let columns):
                VStack(spacing: 4) {
                    Spacer(minLength: 0)
                    HStack {
                        Text(title).font(.system(size: 12, weight: .semibold)).frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(columns, id: \.self) {
                            Text($0).font(.system(size: 9)).foregroundStyle(.secondary).frame(width: 84, alignment: .trailing)
                        }
                    }
                    Rectangle().fill(.black.opacity(0.6)).frame(height: 0.75)
                }
                .frame(height: 40)
            case .line(let name, let values):
                VStack(spacing: 0) {
                    HStack {
                        Text(name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                            Text(value == 0 ? "–" : money(value)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                                .frame(width: 84, alignment: .trailing)
                        }
                    }
                    .font(.system(size: 10.5))
                    .frame(maxHeight: .infinity)
                    Rectangle().fill(.black.opacity(0.1)).frame(height: 0.5)
                }
                .frame(height: 20)
            }
        }
    }
}
