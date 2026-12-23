import SwiftUI

// MARK: - Spotting the same client twice

extension Customer {
    /// The name without case, accents, punctuation or spacing, so
    /// "Harbour Film, LLC" and "Harbour Film LLC" are one client.
    static func plainName(_ name: String) -> String {
        words(name).joined()
    }

    private static func words(_ name: String) -> [String] {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static let companyWords: Set<String> = ["llc", "inc", "incorporated", "ltd", "limited", "corp", "corporation", "co", "company", "gmbh"]

    /// Worth asking about: the same name, or the same but for a missing "LLC".
    /// Two different endings are two different companies.
    func looksLike(_ other: Customer) -> Bool {
        func split(_ name: String) -> (base: String, ending: String) {
            var all = Self.words(name)
            let ending = all.count > 1 && Self.companyWords.contains(all.last!) ? all.removeLast() : ""
            return (all.joined(), ending)
        }
        let (a, b) = (split(name), split(other.name))
        return id != other.id && !a.base.isEmpty && a.base == b.base && (a.ending == b.ending || a.ending.isEmpty || b.ending.isEmpty)
    }

    fileprivate var hasAddress: Bool {
        ![addressLine1, addressLine2, city, region, postalCode].allSatisfy(\.isEmpty)
    }

    fileprivate mutating func takeAddress(from other: Customer) {
        addressLine1 = other.addressLine1; addressLine2 = other.addressLine2
        city = other.city; region = other.region
        postalCode = other.postalCode; country = other.country
    }
}

extension Array where Element == Customer {
    /// The client a contract names: exactly if there is one, otherwise the same
    /// but for punctuation. A comma doesn't make a new client.
    func firstIndex(named name: String) -> Int? {
        if let exact = firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return exact }
        let plain = Customer.plainName(name)
        return plain.isEmpty ? nil : firstIndex { Customer.plainName($0.name) == plain }
    }
}

/// The details a merge can take from either record. An address is one thing:
/// half of each would be worse than either.
enum MergeField: String, CaseIterable, Identifiable {
    case name = "Business name", contact = "Contact name", email = "Email", phone = "Phone", address = "Address"
    var id: String { rawValue }

    func value(_ customer: Customer) -> String {
        switch self {
        case .name: return customer.name
        case .contact: return customer.contactName
        case .email: return customer.email
        case .phone: return customer.phone
        case .address: return customer.hasAddress ? customer.addressLines.joined(separator: ", ") : ""
        }
    }

    func copy(from: Customer, to: inout Customer) {
        switch self {
        case .name: to.name = from.name
        case .contact: to.contactName = from.contactName
        case .email: to.email = from.email
        case .phone: to.phone = from.phone
        case .address: to.takeAddress(from: from)
        }
    }

    func conflicts(_ a: Customer, _ b: Customer) -> Bool {
        !value(a).isEmpty && !value(b).isEmpty && value(a) != value(b)
    }
}

extension Customer {
    /// This record with `other` folded in: blanks are filled, `fromOther`
    /// settles what differs, and both sets of notes are kept.
    func merging(_ other: Customer, fromOther: Set<MergeField> = []) -> Customer {
        var result = self
        for field in MergeField.allCases where !field.value(other).isEmpty {
            if field.value(self).isEmpty || fromOther.contains(field) { field.copy(from: other, to: &result) }
        }
        if !other.notes.isEmpty, other.notes != notes {
            result.notes = [notes, other.notes].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        result.createdAt = min(createdAt, other.createdAt)
        result.mergedIDs = (mergedIDs ?? []) + [other.id] + (other.mergedIDs ?? [])
        return result
    }
}

extension AppData {
    /// Points invoices and projects at the customer theirs was merged into.
    mutating func followMerges() {
        let live = Set(customers.map(\.id))
        var target: [UUID: UUID] = [:]
        for customer in customers { for old in customer.mergedIDs ?? [] where !live.contains(old) { target[old] = customer.id } }
        guard !target.isEmpty else { return }
        for i in invoices.indices { if let id = invoices[i].customerID, let new = target[id] { invoices[i].customerID = new } }
        for i in projects.indices { if let id = projects[i].customerID, let new = target[id] { projects[i].customerID = new } }
    }
}

extension AppStore {
    /// Folds `other` into `id`, which takes over its invoices and projects.
    /// One Undo puts both back.
    @MainActor
    func mergeCustomer(_ other: UUID, into id: UUID, fromOther: Set<MergeField> = []) {
        guard other != id, let gone = customer(id: other),
              let index = data.customers.firstIndex(where: { $0.id == id }) else { return }
        commitHistory()
        defer { commitHistory() }
        var next = data
        next.customers[index] = data.customers[index].merging(gone, fromOther: fromOther)
        next.customers[index].updatedAt = CustomerSync.shared.nextChange(for: data.customers[index])
        next.customers.removeAll { $0.id == other }
        next.followMerges()
        data = next
        sortCustomers()
        CustomerSync.shared.recordDeletions(of: [gone])
        syncCustomers()
    }

    /// Pairs that look like one client entered twice, less any the user has said aren't.
    func duplicateCustomers(except dismissed: String = "") -> [(Customer, Customer)] {
        let all = data.customers
        var pairs: [(Customer, Customer)] = []
        for (n, a) in all.enumerated() {
            for b in all.dropFirst(n + 1) where a.looksLike(b) && !dismissed.contains(Self.pairKey(a.id, b.id)) { pairs.append((a, b)) }
        }
        return pairs
    }

    static func pairKey(_ a: UUID, _ b: UUID) -> String {
        [a.uuidString, b.uuidString].sorted().joined(separator: "+")
    }

    /// What a merge moves, for the sheet.
    func mergeSummary(_ other: UUID) -> String {
        func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        let invoices = invoices(for: other).count, projects = data.projects.filter { $0.customerID == other }.count
        let parts = [invoices > 0 ? count(invoices, "invoice") : nil, projects > 0 ? count(projects, "project") : nil].compactMap { $0 }
        return parts.isEmpty ? "It has no invoices or projects to move." : "Moves \(parts.joined(separator: " and "))."
    }
}

// MARK: - The sheet

struct CustomerMergeRequest: Identifiable {
    let keep: UUID
    var other: UUID?
    var id: UUID { keep }
}

extension View {
    func mergesCustomers(_ request: Binding<CustomerMergeRequest?>) -> some View {
        sheet(item: request) { CustomerMergeSheet(keep: $0.keep, other: $0.other) }
    }
}

struct CustomerMergeSheet: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var focus: AppFocus
    @Environment(\.dismiss) private var dismiss
    let keep: UUID
    @State var other: UUID?
    @State private var fromOther: Set<MergeField> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Merge customers").font(.title2.weight(.semibold))
            if let mine = store.customer(id: keep) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("Keep").foregroundStyle(.secondary).frame(width: 100, alignment: .leading)
                        Text(mine.displayName).fontWeight(.medium)
                    }
                    GridRow {
                        Text("Merge in").foregroundStyle(.secondary)
                        Picker("Merge in", selection: $other) {
                            Text("Choose a customer").tag(UUID?.none)
                            ForEach(store.data.customers.filter { $0.id != keep }) { Text($0.displayName).tag(Optional($0.id)) }
                        }
                        .labelsHidden()
                    }
                }
                if let theirs = store.customer(id: other) {
                    result(mine, theirs)
                    Text("\(store.mergeSummary(theirs.id)) Invoices in the app will show these details; PDFs you've already sent don't change. You can undo this.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Merge") {
                    guard let other else { return }
                    store.mergeCustomer(other, into: keep, fromOther: fromOther)
                    focus.customerID = keep
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(store.customer(id: other) == nil)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onChange(of: other) { _ in fromOther = [] }
    }

    private func result(_ mine: Customer, _ theirs: Customer) -> some View {
        let merged = mine.merging(theirs, fromOther: fromOther)
        return VStack(alignment: .leading, spacing: 10) {
            Text(MergeField.allCases.contains { $0.conflicts(mine, theirs) } ? "Choose what to keep" : "The result").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                ForEach(MergeField.allCases) { field in
                    GridRow {
                        Text(field.rawValue).foregroundStyle(.secondary).frame(width: 100, alignment: .leading)
                        if field.conflicts(mine, theirs) {
                            Picker(field.rawValue, selection: Binding(
                                get: { fromOther.contains(field) },
                                set: { if $0 { fromOther.insert(field) } else { fromOther.remove(field) } }
                            )) {
                                Text(field.value(mine)).tag(false)
                                Text(field.value(theirs)).tag(true)
                            }
                            .pickerStyle(.radioGroup)
                            .labelsHidden()
                        } else {
                            let value = field.value(merged)
                            Text(value.isEmpty ? "–" : value).foregroundStyle(value.isEmpty ? .secondary : .primary)
                        }
                    }
                }
            }
            if !mine.notes.isEmpty || !theirs.notes.isEmpty {
                Text("Internal notes from both are kept.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(Panel())
    }
}

/// "These two look like one client", wherever one of them is on screen.
struct DuplicateNotice: View {
    @EnvironmentObject var store: AppStore
    @AppStorage("customersNotDuplicates") private var dismissed = ""
    /// Only pairs with this customer. Nil shows the first of any.
    var customer: UUID?
    let merge: (CustomerMergeRequest) -> Void

    var body: some View {
        if let pair = store.duplicateCustomers(except: dismissed).first(where: { customer == nil || $0.0.id == customer || $0.1.id == customer }) {
            let (mine, other) = pair.1.id == customer ? (pair.1, pair.0) : pair
            let request = CustomerMergeRequest(keep: mine.id, other: other.id)
            if customer == nil {
                Button { merge(request) } label: {
                    Label("Possible duplicate: \(mine.displayName)", systemImage: "person.2")
                        .lineLimit(2).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .padding(.horizontal, 12).padding(.bottom, 8)
                .help("Review and merge")
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "person.2").foregroundStyle(Vivid.brass)
                    Text("**\(other.displayName)** looks like the same client.").frame(maxWidth: .infinity, alignment: .leading)
                    Button("Not the same") { dismissed += AppStore.pairKey(mine.id, other.id) + " " }.buttonStyle(.borderless)
                    Button("Merge…") { merge(request) }
                }
                .padding(12)
                .modifier(Panel())
            }
        }
    }
}
