import SwiftUI

struct CustomerDetailView: View {
    @State private var customerToDelete: UUID?
    @State private var merge: CustomerMergeRequest?
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var focus: AppFocus
    @Binding var customer: Customer

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                TitleCard(kind: .iris(customer.id), label: "Customer", title: customer.displayName,
                          detail: [customer.contactName, customer.email].filter { !$0.isEmpty }.joined(separator: " · ")) {
                    Button {
                        let invoice = store.newInvoice(customerID: customer.id)
                        focus.invoiceID = invoice.id
                        focus.requestedSection = .invoices
                    } label: {
                        Label("New invoice", systemImage: "plus")
                    }
                    .buttonStyle(NextStepButtonStyle())
                    .help("New invoice for this customer")
                }
                DuplicateNotice(customer: customer.id) { merge = $0 }
                figures
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        let invoices = store.invoices(for: customer.id)
                        if invoices.isEmpty {
                            Text("No invoices yet.").foregroundStyle(.secondary)
                        } else {
                            ForEach(invoices) { invoice in
                                HStack {
                                    Text("#\(invoice.number)").frame(width: 60, alignment: .leading)
                                    Text(Fmt.shortDate(invoice.issueDate)).foregroundStyle(.secondary)
                                    Spacer()
                                    if invoice.status == .paid, invoice.amountDue > 0 {
                                        Text("\(Fmt.currency(invoice.amountDue, code: invoice.currencyCode)) not recorded as paid")
                                            .font(.callout).foregroundStyle(.secondary)
                                    }
                                    StatusChip(status: invoice.status, overdue: invoice.isOverdue)
                                    Text(Fmt.currency(invoice.total, code: invoice.currencyCode))
                                        .frame(width: 100, alignment: .trailing)
                                    Button("Open") {
                                        focus.invoiceID = invoice.id
                                        focus.requestedSection = .invoices
                                    }
                                    .buttonStyle(.borderless)
                                }
                                if invoice.id != invoices.last?.id { Divider() }
                            }
                        }
                    }
                    .padding(6)
                } label: {
                    Text("Invoices").font(.headline)
                }

                GroupBox {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                        GridRow {
                            Text("Business name").frame(width: 100, alignment: .leading)
                            TextField("", text: $customer.name)
                        }
                        GridRow {
                            Text("Contact name")
                            TextField("", text: $customer.contactName)
                        }
                        GridRow {
                            Text("Email")
                            TextField("", text: $customer.email)
                        }
                        GridRow {
                            Text("Phone")
                            TextField("", text: $customer.phone)
                        }
                    }
                    .padding(6)
                } label: {
                    Text("Contact").font(.headline)
                }

                GroupBox {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                        GridRow {
                            Text("Address").frame(width: 100, alignment: .leading)
                            TextField(hint: "Street", text: $customer.addressLine1)
                        }
                        GridRow {
                            Text("")
                            TextField(hint: "Suite / unit", text: $customer.addressLine2)
                        }
                        GridRow {
                            Text("City")
                            HStack(spacing: 8) {
                                TextField(hint: "City", text: $customer.city)
                                TextField(hint: "State", text: $customer.region).frame(width: 90)
                                TextField(hint: "Postal code", text: $customer.postalCode).frame(width: 110)
                            }
                        }
                        GridRow {
                            Text("Country")
                            TextField("", text: $customer.country)
                        }
                    }
                    .padding(6)
                } label: {
                    Text("Address").font(.headline)
                }

                GroupBox {
                    BoxedEditor(text: $customer.notes, height: 90, label: "Internal notes")
                        .padding(6)
                } label: {
                    Text("Internal notes").font(.headline)
                }

                HStack {
                    Spacer()
                    Button { merge = .init(keep: customer.id) } label: {
                        Label("Merge with another…", systemImage: "arrow.triangle.merge")
                    }
                    .disabled(store.data.customers.count < 2)
                    Button(role: .destructive) {
                        customerToDelete = customer.id
                    } label: {
                        Label("Delete customer", systemImage: "trash")
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .groupBoxStyle(PanelBoxStyle())
        .navigationTitle(customer.displayName)
        .confirmsDeletingCustomer($customerToDelete)
        .mergesCustomers($merge)
        .onAppear { focus.customerID = customer.id }
        .onDisappear { store.sortCustomers() }
    }

    /// Drafts are left out: nobody has been asked for that money yet.
    private var figures: some View {
        let billed = store.invoices(for: customer.id).filter { $0.status != .draft }
        let late = billed.contains(where: \.isOverdue)
        let owed = billed.reduce(Decimal(0)) { $0 + $1.amountDue }
        return SlateRow(weights: []) {
            FactCell(label: "Billed", value: money(billed) { $0.total }, first: true)
            FactCell(label: "Paid", value: money(billed) { $0.total - $0.amountDue },
                     tint: billed.contains { $0.total > $0.amountDue } ? StatusTone.paid.text : .secondary)
            FactCell(label: "Outstanding", value: money(billed) { $0.amountDue },
                     tint: late ? StatusTone.overdue.text : owed > 0 ? .primary : .secondary)
        }
        .modifier(Panel())
    }

    /// Each currency on its own: dollars and euros don't add up.
    private func money(_ invoices: [Invoice], _ amount: (Invoice) -> Decimal) -> String {
        let home = store.data.business.currencyCode
        let sums = Dictionary(grouping: invoices, by: \.currencyCode)
            .map { (code: $0.key, amount: $0.value.reduce(Decimal(0)) { $0 + amount($1) }) }
            .filter { $0.amount != 0 }
            .sorted { ($0.code == home ? "" : $0.code) < ($1.code == home ? "" : $1.code) }
        return sums.isEmpty ? Fmt.currency(0, code: home)
            : sums.map { Fmt.currency($0.amount, code: $0.code) }.joined(separator: " + ")
    }
}

extension View {
    /// Asks before deleting the customer in `id`, saying which invoices lose it.
    func confirmsDeletingCustomer(_ id: Binding<UUID?>) -> some View {
        modifier(CustomerDeletionPrompt(id: id))
    }
}

private struct CustomerDeletionPrompt: ViewModifier {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var focus: AppFocus
    @Binding var id: UUID?

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete \(store.customer(id: id)?.displayName ?? "this customer")?",
            isPresented: Binding(get: { id != nil }, set: { if !$0 { id = nil } }),
            presenting: id
        ) { id in
            Button("Delete", role: .destructive) {
                if focus.customerID == id { focus.customerID = nil }
                store.deleteCustomer(id: id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { id in
            Text(store.customerDeletionWarning(id: id))
        }
    }
}
