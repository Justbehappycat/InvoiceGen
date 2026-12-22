import SwiftUI

/// Reusable products / services so recurring line items can be dropped into
/// any invoice without retyping them.
struct CatalogView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var focus: AppFocus

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                TitleCard(kind: .bars, label: "Saved items", title: "Library",
                          detail: "Reusable line items and whole-invoice templates.") {
                    Button {
                        store.newCatalogItem()
                    } label: {
                        Label("New item", systemImage: "plus")
                    }
                    .buttonStyle(NextStepButtonStyle())
                }

                if !store.data.templates.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Invoice templates").font(.headline)
                        ForEach(store.data.templates) { template in
                            let templateBinding = $store.data.templates.element(template)
                            GroupBox {
                                HStack(spacing: 10) {
                                    TextField(hint: "Template name", text: templateBinding.name)
                                    Text("\(template.items.count) item\(template.items.count == 1 ? "" : "s")")
                                        .foregroundStyle(.secondary)
                                    Text("Net \(template.paymentTermDays)")
                                        .foregroundStyle(.secondary)
                                    Button {
                                        let invoice = store.newInvoice(from: template)
                                        focus.invoiceID = invoice.id
                                        focus.requestedSection = .invoices
                                    } label: {
                                        Label("New invoice", systemImage: "plus")
                                    }
                                    // Labelled, then shown icon-only: VoiceOver
                                    // reads the name, the eye sees the glyph.
                                    Button("Delete template", systemImage: "trash",
                                           role: .destructive) {
                                        store.data.templates.removeAll { $0.id == template.id }
                                    }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                }
                                .padding(6)
                            }
                        }
                    }
                    .padding(.bottom, 6)

                    Text("Saved items").font(.headline)
                }

                if store.data.catalog.isEmpty {
                    Text("Nothing saved yet. Create an item here, or use “Save to items library” on any invoice line.")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 30)
                        .frame(maxWidth: .infinity)
                } else {
                    VStack(spacing: 0) {
                    ForEach(store.data.catalog) { item in
                        let itemBinding = $store.data.catalog.element(item)
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                TextField(hint: "Item name", text: itemBinding.title)
                                    .fontWeight(.medium)
                                DecimalField(placeholder: "0", value: itemBinding.price,
                                             alignment: .trailing)
                                    .monospacedDigit()
                                    .frame(width: 100)
                                Text(store.data.business.currencyCode)
                                    .foregroundStyle(.secondary)
                                Button("Delete saved item", systemImage: "trash",
                                       role: .destructive) {
                                    store.data.catalog.removeAll { $0.id == item.id }
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .padding(.trailing, 6)
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                TextField(hint: "Add a description", text: itemBinding.details, axis: .vertical)
                                    .lineLimit(1...4)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                Toggle("Taxable", isOn: itemBinding.taxable)
                                    .toggleStyle(.checkbox)
                                    .font(.caption)
                                    .fixedSize()
                                    .padding(.trailing, 6)
                            }
                        }
                        .textFieldStyle(InlineFieldStyle())
                        .padding(.vertical, 5).padding(.leading, 10).padding(.trailing, 4)
                        // A spine, like a tape on a shelf.
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Vivid.color(Vivid.mark(for: item.id))).frame(width: 5)
                        }
                        if item.id != store.data.catalog.last?.id { Divider() }
                    }
                    }
                    .modifier(Panel())
                }
            }
            .padding(20)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .groupBoxStyle(PanelBoxStyle())
        .navigationTitle("Items")
    }
}
