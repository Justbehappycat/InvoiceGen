import AppKit

/// Opens an email with the invoice attached. It never sends one: the message
/// is left open in Mail to be read, changed and sent by hand.
@MainActor
final class InvoiceMail: NSObject, NSSharingServiceDelegate {
    enum Kind { case invoice, reminder }
    static let shared = InvoiceMail()

    private var folder: URL?
    private var onHandOff: (() -> Void)?
    private var quitObserver: NSObjectProtocol?

    nonisolated static func subject(_ kind: Kind, invoice: Invoice, business: BusinessProfile) -> String {
        switch kind {
        case .invoice: return "Invoice #\(invoice.number) from \(business.name)"
        case .reminder: return "Reminder: invoice #\(invoice.number) from \(business.name)"
        }
    }

    nonisolated static func body(_ kind: Kind, invoice: Invoice, customer: Customer?, business: BusinessProfile) -> String {
        let first = customer?.contactName.split(separator: " ").first.map(String.init)
        let amount = Fmt.currency(invoice.amountDue, code: invoice.currencyCode)
        let due = Fmt.longDate(invoice.dueDate)
        let middle: String
        switch kind {
        case .invoice:
            middle = "Invoice #\(invoice.number) for \(amount) is attached. Payment is due \(due)."
        case .reminder:
            middle = "A quick reminder that invoice #\(invoice.number) for \(amount) was due \(due). "
                + "Could you let me know when to expect payment? I've attached it again."
        }
        return "\(first.map { "Hi \($0)," } ?? "Hello,")\n\n\(middle)\n\nThank you,\n\(business.name)"
    }

    /// False when this Mac has no mail app that can take an attachment.
    func compose(_ kind: Kind, invoice: Invoice, customer: Customer?, business: BusinessProfile,
                 onHandOff: (() -> Void)? = nil) -> Bool {
        cleanUp()
        guard let data = PDFExporter.makePDFData(invoice: invoice, customer: customer, business: business),
              let service = NSSharingService(named: .composeEmail) else { return false }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = PDFExporter.suggestedFileName(for: invoice).replacingOccurrences(of: "/", with: "-")
        let file = folder.appendingPathComponent(name)
        self.folder = folder
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: file)
        } catch { cleanUp(); return false }
        let items: [Any] = [Self.body(kind, invoice: invoice, customer: customer, business: business), file]
        guard service.canPerform(withItems: items) else { cleanUp(); return false }
        // The PDF carries payment details, so it doesn't outlive the app.
        if quitObserver == nil {
            quitObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { _ in MainActor.assumeIsolated { InvoiceMail.shared.cleanUp() } }
        }
        service.recipients = [customer?.email ?? ""].filter { !$0.isEmpty }
        service.subject = Self.subject(kind, invoice: invoice, business: business)
        service.delegate = self
        self.onHandOff = onHandOff
        service.perform(withItems: items)
        return true
    }

    nonisolated func sharingService(_ service: NSSharingService, didShareItems items: [Any]) {
        Task { @MainActor in
            self.onHandOff?()
            self.onHandOff = nil
        }
    }

    private func cleanUp() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }
}

extension AppStore {
    /// Email it if this Mac can, or save the PDF to send some other way.
    @MainActor
    func sendInvoice(_ id: UUID, _ kind: InvoiceMail.Kind) {
        guard let invoice = invoice(id: id) else { return }
        let customer = customer(id: invoice.customerID)
        if InvoiceMail.shared.compose(kind, invoice: invoice, customer: customer,
                                      business: data.business, onHandOff: { PDFExporter.offerToMarkSent(id, in: self, emailed: true) }) { return }
        PDFExporter.exportWithPanel(invoice: invoice, customer: customer, business: data.business) {
            PDFExporter.offerToMarkSent(id, in: self)
        }
    }
}
