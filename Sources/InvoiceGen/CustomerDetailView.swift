import SwiftUI

struct CustomerDetailView: View {
    @State private var customerToDelete: UUID?
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var focus: AppFocus
    @Binding var customer: Customer

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                GroupBox {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                        GridRow {
                            Text("Business name")
                            TextField("Acme LLC", text: $customer.name)
                        }
                        GridRow {
                            Text("Contact name")
                            TextField("Jane Doe", text: $customer.contactName)
                        }
                        GridRow {
                            Text("Email")
                            TextField("billing@acme.com", text: $customer.email)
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
                            Text("Address")
                            TextField("Street", text: $customer.addressLine1)
                        }
                        GridRow {
                            Text("")
                            TextField("Suite / unit", text: $customer.addressLine2)
                        }
                        GridRow {
                            Text("City")
                            TextField("", text: $customer.city)
                        }
                        GridRow {
                            Text("State / region")
                            TextField("", text: $customer.region)
                        }
                        GridRow {
                            Text("Postal code")
                            TextField("", text: $customer.postalCode)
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
                    TextEditor(text: $customer.notes)
                        .frame(height: 90)
                        .overlay(RoundedRectangle(cornerRadius: Metrics.corner).stroke(Color.secondary.opacity(0.3)))
                        .padding(6)
                } label: {
                    Text("Internal notes").font(.headline)
                }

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
                                    StatusChip(status: invoice.status, overdue: invoice.isOverdue)
                                    Text(Fmt.currency(invoice.total, code: invoice.currencyCode))
                                        .frame(width: 100, alignment: .trailing)
                                    Button("Open") {
                                        focus.invoiceID = invoice.id
                                        focus.requestedSection = .invoices
                                    }
                                    .buttonStyle(.borderless)
                                }
                                Divider()
                            }
                            HStack {
                                Text("Total billed").font(.callout.weight(.semibold))
                                Spacer()
                                Text(Fmt.currency(
                                    invoices.reduce(Decimal(0)) { $0 + $1.total },
                                    code: store.data.business.currencyCode
                                ))
                                .font(.callout.weight(.semibold))
                            }
                        }
                    }
                    .padding(6)
                } label: {
                    Text("History").font(.headline)
                }

                HStack {
                    Button {
                        let invoice = store.newInvoice(customerID: customer.id)
                        focus.invoiceID = invoice.id
                        focus.requestedSection = .invoices
                    } label: {
                        Label("New invoice for this customer", systemImage: "plus")
                    }
                    Spacer()
                    Button(role: .destructive) {
                        customerToDelete = customer.id
                    } label: {
                        Label("Delete customer", systemImage: "trash")
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(customer.displayName)
        .confirmsDeletingCustomer($customerToDelete)
        .onAppear { focus.customerID = customer.id }
        .onDisappear { store.sortCustomers() }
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
