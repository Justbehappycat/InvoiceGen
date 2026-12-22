import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var focus: AppFocus

    @State private var section: SidebarSection
    @State private var search = ""
    @State private var statusFilter: InvoiceStatus?
    @State private var showNotice = false
    @State private var shownNotice: StoreNotice?

    init(initialSection: SidebarSection = .invoices) {
        _section = State(initialValue: initialSection)
    }

    private var alertTitle: String {
        switch shownNotice {
        case .unreadableData: return "Your data file couldn't be read"
        case .detailsSetAside: return "Payment details were found outside the vault"
        case .vaultTrouble, nil: return "Payment details couldn't be verified"
        }
    }

    private func alertMessage(_ notice: StoreNotice) -> String {
        switch notice {
        case .unreadableData:
            let copy = store.unreadableFile?.copy.map { " A copy is at \($0.lastPathComponent)." } ?? ""
            return "The file was left exactly as it is.\(copy)\n\nNothing you do now will be saved. "
                + "To carry on, use File ▸ Restore From Backup…, or quit and repair the file."
        case .detailsSetAside:
            return "data.json holds payment details that don't match the encrypted vault. "
                + "They are not being used: your invoices show the vault's details.\n\n"
                + "If you didn't add them, someone may have edited the file. "
                + "Look at them in Settings ▸ Security."
        case .vaultTrouble:
            return store.vaultStatus.message + "\n\n" + (store.showsUnverifiedDetails
                ? "The details on your invoices come from an unencrypted file instead. "
                    + "Check them before you send anything, and see Settings ▸ Security."
                : "They have been left off your invoices until you sort it out in Settings ▸ Security.")
        }
    }

    /// Stays up for as long as the problem does, unlike the alert.
    @ViewBuilder
    private var warningBanner: some View {
        if store.unreadableFile != nil {
            banner("Nothing is being saved: your data file couldn't be read. "
                   + "Use File ▸ Restore From Backup… to carry on.")
        } else if let problem = store.saveProblem {
            banner("Your changes aren't being saved. \(problem) The app keeps trying; "
                   + "File ▸ Back Up Data… can save a copy elsewhere.")
        } else if store.showsUnverifiedDetails {
            banner("Payment details are unverified. They aren't from the encrypted vault, "
                   + "so check them before you send an invoice.")
        }
    }

    private func banner(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            // Not fixedSize: in the split view that is measured at its
            // narrowest, and the banner pushes the editor off the window.
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.18))
            .background(.background)
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(section: $section, search: $search, statusFilter: $statusFilter)
                .navigationSplitViewColumnWidth(min: 216, ideal: 240, max: 400)
        } detail: {
            // A row of its own, not a safe-area inset: the editor's split view
            // ignores the inset and the banner covers its first heading.
            VStack(spacing: 0) {
                warningBanner
                detail
            }
            .frame(minWidth: 680)
        }
        .navigationSplitViewStyle(.balanced)
        .textFieldStyle(BoxedFieldStyle())
        .tint(Vivid.accent)
        .alert(alertTitle, isPresented: $showNotice, presenting: shownNotice) { notice in
            switch notice {
            case .unreadableData:
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([store.unreadableFile?.copy ?? store.storageURL])
                }
                Button("OK", role: .cancel) {}
            case .vaultTrouble, .detailsSetAside:
                Button("Open Settings") {
                    SettingsWindowController.shared.show(store: store, focus: focus)
                }
                Button("Later", role: .cancel) {}
            }
        } message: { Text(alertMessage($0)) }
        // Not a check when the window appears: the vault opens in the
        // background and is often still opening then, so the alert was missed.
        // This hears the current value and every later one.
        .onReceive(store.$notice) { notice in
            guard let notice else { return }
            shownNotice = notice
            showNotice = true
            DispatchQueue.main.async { store.dismissNotice() }
        }
        .task {
            // Marks a UI-check copy on the Dock, where it can't be mistaken
            // for the real app and costs the layout nothing.
            if AppStore.isUICheck { NSApp.dockTile.badgeLabel = "UI" }
        }
        .onChange(of: focus.requestedSection) { newValue in
            if let newValue {
                section = newValue
                focus.requestedSection = nil
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        switch section {
        case .home:
            HomeView()
        case .invoices:
            if focus.isMultiSelecting {
                BulkInvoiceView()
            } else if let id = focus.invoiceID, let binding = store.binding(invoiceID: id) {
                InvoiceEditorView(invoice: binding)
                    .id(id)
            } else {
                EmptyStateView(
                    systemImage: "doc.text",
                    title: "No invoice selected",
                    message: "Pick an invoice on the left, or press ⌘N to start a new one.",
                    art: .leader
                )
            }
        case .projects:
            if let id = focus.projectID, let binding = store.binding(projectID: id) {
                ProjectDetailView(project: binding)
                    .id(id)
            } else {
                EmptyStateView(
                    systemImage: "folder",
                    title: "No project selected",
                    message: "A project holds one job: its payment schedule, its invoices, "
                           + "and what is still owed on it.",
                    art: .poster(nil)
                )
            }
        case .customers:
            if let id = focus.customerID, let binding = store.binding(customerID: id) {
                CustomerDetailView(customer: binding)
                    .id(id)
            } else {
                EmptyStateView(
                    systemImage: "person.2",
                    title: "No customer selected",
                    message: "Customers you save here are remembered and reusable on every invoice.",
                    art: .iris(nil)
                )
            }
        case .reports:
            ReportView()
        case .items:
            CatalogView()
        case .settings:
            SettingsView()
        }
    }
}

struct InvoiceRow: View {
    let invoice: Invoice
    let customer: Customer?

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle().fill(Vivid.color(Vivid.mark(for: customer?.id))).frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text("#\(invoice.number)").font(.body.weight(.semibold))
                    Text(customer?.displayName ?? "No customer")
                        .font(.body)
                        .foregroundStyle(customer == nil ? .secondary : .primary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(invoice.isTrashed
                         ? "Deleted \(Fmt.shortDate(invoice.deletedAt ?? Date()))"
                         : "Due \(Fmt.shortDate(invoice.dueDate))")
                    if invoice.isArchived, !invoice.isTrashed {
                        Image(systemName: "archivebox")
                            .imageScale(.small)
                            .help("Archived")
                            .accessibilityLabel("Archived")
                    }
                }
                .font(.caption)
                .modifier(DueLineStyle(overdue: invoice.isOverdue))
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(Fmt.currency(invoice.total, code: invoice.currencyCode))
                    .font(.callout.weight(.medium))
                StatusChip(status: invoice.status, overdue: invoice.isOverdue)
            }
        }
        .padding(.vertical, 3)
        // Set-aside work reads as set aside.
        .opacity(invoice.isTrashed ? 0.55 : 1)
    }
}

struct StatusChip: View {
    let status: InvoiceStatus
    var overdue: Bool = false

    private var tone: StatusTone { StatusTone(status: status, overdue: overdue) }
    private var label: String { overdue ? "Overdue" : status.label }

    var body: some View {
        if #available(macOS 14.0, *) {
            ProminenceAwareChip(label: label, tone: tone)
        } else {
            StatusChip.capsule(label, tone: tone, onAccent: false)
        }
    }

    /// On the accent-coloured focused selection the badge is white text in a
    /// white outline: white on the accent passes AA by itself, and a tint
    /// behind it would only lower that. Everywhere else it is the measured
    /// text shade over a light tint of the hue. See StatusPalette.
    static func capsule(_ label: String, tone: StatusTone, onAccent: Bool) -> some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(onAccent ? Color.white : tone.text)
            .background(onAccent ? Color.clear : tone.fill, in: Capsule())
            .overlay {
                if onAccent { Capsule().strokeBorder(Color.white.opacity(0.7), lineWidth: 1) }
            }
            .accessibilityLabel("Status: \(label)")
    }
}

@available(macOS 14.0, *)
private struct ProminenceAwareChip: View {
    let label: String
    let tone: StatusTone
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        StatusChip.capsule(label, tone: tone, onAccent: prominence == .increased)
    }
}

struct EmptyStateView: View {
    let systemImage: String
    let title: String
    let message: String
    var art: TitleArt.Kind?

    var body: some View {
        VStack(spacing: 10) {
            if let art {
                TitleArt(kind: art)
                    .frame(width: 320, height: 134)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.bottom, 8)
            } else {
            Image(systemName: systemImage)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
            Text(title).font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.3))
    }
}

/// The due-date line under an invoice: secondary normally, the measured
/// overdue shade when it is late. A plain `.orange` here measured 2.2:1 on a
/// white row and less on a selection.
private struct DueLineStyle: ViewModifier {
    let overdue: Bool
    func body(content: Content) -> some View {
        if overdue {
            content.statusForeground(.overdue)
        } else {
            content.foregroundStyle(.secondary)
        }
    }
}
