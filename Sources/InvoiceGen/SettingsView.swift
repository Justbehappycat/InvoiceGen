import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    @StateObject private var updater = UpdateController.shared
    @StateObject private var customerSync = CustomerSync.shared
    @State private var publishTokenEntry = ""
    @State private var tokenSaved = false
    @State private var confirmingNewVault = false
    @State private var recoveryFailed = false
    @ObservedObject private var paymentLock = PaymentLock.shared
    @AppStorage("onDeviceAssist") private var onDeviceAssist = true
    @AppStorage("onDeviceAssistProactive") private var onDeviceAssistProactive = true

    private var business: Binding<BusinessProfile> {
        Binding(get: { store.data.business }, set: { store.data.business = $0 })
    }

    var body: some View {
        HSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    TitleCard(kind: .leader, label: "Your business",
                              title: store.data.business.name.isEmpty ? "Settings" : store.data.business.name,
                              detail: "Shown on your invoices.", height: 124) {}
                    identity
                    branding
                    columns
                    verification
                    payments
                    security
                    publishing
                    defaults
                    storage
                    iCloud
                    assist
                    updates
                }
                .padding(20)
                .frame(maxWidth: 640, alignment: .leading)
            }
            .frame(minWidth: 520, idealWidth: 560)

            DocumentPreview(
                invoice: previewInvoice,
                customer: store.data.customers.first ?? Customer(name: "Sample Customer LLC"),
                business: store.data.business
            )
            .frame(minWidth: 300, idealWidth: 520)
        }
        .groupBoxStyle(PanelBoxStyle())
        .navigationTitle("Settings")
    }

    private var previewInvoice: Invoice {
        store.data.invoices.first ?? {
            var invoice = Invoice()
            invoice.number = "1"
            invoice.notes = store.data.business.defaultNotes
            invoice.footerMessage = store.data.business.defaultFooterMessage
            invoice.items = [LineItem(title: "Sample service", details: "", quantity: 1, price: 500)]
            return invoice
        }()
    }

    private var identity: some View {
        GroupBox {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Business name")
                    TextField("", text: business.name)
                }
                GridRow {
                    Text("Address")
                    TextField(hint: "Street", text: business.addressLine1)
                }
                GridRow {
                    Text("City")
                    HStack(spacing: 8) {
                        TextField(hint: "City", text: business.city)
                        TextField(hint: "State", text: business.region).frame(width: 90)
                        TextField(hint: "Postal code", text: business.postalCode).frame(width: 110)
                    }
                }
                GridRow {
                    Text("Country")
                    TextField("", text: business.country)
                }
                GridRow {
                    Text("Phone")
                    TextField("", text: business.phone)
                }
                GridRow {
                    Text("Email")
                    TextField("", text: business.email)
                }
                GridRow {
                    Text("Website")
                    TextField("", text: business.website)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Business").font(.headline)
        }
    }

    private var branding: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 14) {
                    Group {
                        if let data = store.data.business.logoData, let image = NSImage(data: data) {
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                        } else {
                            RoundedRectangle(cornerRadius: Metrics.corner)
                                .fill(Color.secondary.opacity(0.15))
                                .overlay(Text("No logo").font(.caption).foregroundStyle(.secondary))
                        }
                    }
                    .frame(width: 140, height: 60)

                    VStack(alignment: .leading, spacing: 6) {
                        Button("Choose logo…") { pickLogo() }
                        Button("Remove logo") { store.data.business.logoData = nil }
                            .disabled(store.data.business.logoData == nil)
                    }
                }

                HStack(spacing: 16) {
                    ColorPicker(
                        "Accent color",
                        selection: Binding(
                            get: { Color(hex: store.data.business.accentHex) },
                            set: { store.data.business.accentHex = $0.hexString }
                        ),
                        supportsOpacity: false
                    )
                    .fixedSize()

                    Picker("Template", selection: business.templateStyle) {
                        ForEach(TemplateStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .frame(width: 200)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Branding").font(.headline)
        }
    }

    private var columns: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                ColumnSettingsEditor(columns: business.defaultColumns)
                Text("New invoices start from these. Any invoice can override them from the Columns button above its items.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Line item columns").font(.headline)
        }
    }

    private var payments: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                PaymentMethodsEditor(methods: business.paymentMethods, showEnableToggles: false)
                Text("These appear in the invoice's “How to Pay” block. New invoices copy this list; you can then tweak it per invoice.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Payment methods").font(.headline)
        }
    }

    @State private var passphrase = ""
    @State private var passphraseConfirm = ""
    @State private var passphraseNote: String?
    @ObservedObject private var lock = PaymentLock.shared

    private var verification: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: store.hasVerificationPassphrase ? "barcode" : "barcode.viewfinder")
                        .foregroundStyle(store.hasVerificationPassphrase ? .green : .secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.hasVerificationPassphrase
                             ? "Invoices carry a verification code."
                             : "No passphrase set — invoices print without a code.")
                        Text("The code is a signature over the invoice number, date, total quantity "
                             + "and total amount. Change any of them and it stops verifying. "
                             + "Same passphrase on another Mac ⇒ same codes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Toggle("Print the barcode on invoices", isOn: business.printVerificationCode)
                    .disabled(!store.hasVerificationPassphrase)

                Picker("The mark", selection: Binding(
                    get: { store.data.business.verificationMarkStyle },
                    set: { newValue in
                        store.data.business.verificationMarkStyle = newValue
                        // A choice made here is deliberate, so the one-time
                        // correction must never second-guess it.
                        store.data.business.markStyleMigrated = true
                    }
                )) {
                    ForEach(VerificationMarkStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                .pickerStyle(.radioGroup)
                .disabled(!store.hasVerificationPassphrase)

                if store.data.business.verificationMarkStyle == .banner {
                    HStack(spacing: 10) {
                        Text("Stripe tone")
                        Slider(value: business.verificationBarTone, in: 0.02...0.40)
                            .frame(width: 200)
                        Text(String(format: "%.0f%%", store.data.business.verificationBarTone * 100))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 16)
                } else if store.data.business.verificationMarkStyle == .strip {
                    Picker("Strip tone", selection: business.verificationStripInk) {
                        Text("Quiet — matches the banner").tag(false)
                        Text("Ink — readable by a scanner").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .padding(.leading, 16)
                }

                markNote

                LockButton(
                    unlockReason: "set the invoice verification passphrase",
                    lockedHint: "The passphrase is hidden until you authenticate."
                )

                if lock.isUnlocked {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                        GridRow {
                            Text(store.hasVerificationPassphrase ? "New passphrase" : "Passphrase")
                            SecureField("", text: $passphrase).frame(width: 220)
                        }
                        GridRow {
                            Text("Confirm")
                            SecureField("", text: $passphraseConfirm).frame(width: 220)
                        }
                    }
                    HStack(spacing: 10) {
                        Button(store.hasVerificationPassphrase ? "Change passphrase" : "Set passphrase") {
                            savePassphrase()
                        }
                        .disabled(passphrase.count < 8 || passphrase != passphraseConfirm)
                        if store.hasVerificationPassphrase {
                            Button("Copy current passphrase") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(
                                    store.data.business.verificationPassphrase, forType: .string
                                )
                                passphraseNote = "Copied to the clipboard — paste it somewhere safe."
                            }
                        }
                    }
                    Text("At least 8 characters. Changing it invalidates the codes on every invoice "
                         + "already sent, so pick one you'll keep.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let passphraseNote {
                    Text(passphraseNote).font(.caption).foregroundStyle(.secondary)
                }

                Divider()
                Button("Verify an invoice…") {
                    VerifyWindowController.shared.show(store: store)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Invoice verification").font(.headline)
        }
    }

    /// Whether the bars can print straight on the banner colour is a print
    /// question, so the app measures it (print contrast signal, the barcode
    /// standards' own metric) and says what it did.
    /// Print contrast signal is the barcode standards' own metric, so the app
    /// measures it and says plainly what the chosen tone can and can't do.
    /// Says what the chosen mark can actually do, rather than implying a
    /// barcode that isn't one.
    @ViewBuilder
    private var markNote: some View {
        if store.data.business.verificationMarkStyle == .banner {
            let tone = store.data.business.verificationBarTone
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "app.badge.checkmark").foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text(String(format: "Stripes at %.0f%% — print contrast %.2f, far under the "
                     + "0.70 a handheld scanner needs, and that's fine: the app reads its own "
                     + "mark by sampling where it knows the stripes are and comparing against "
                     + "the pattern these numbers should produce. Tested down to 2%%. Drop the "
                     + "PDF here to check one.", tone * 100, tone))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if store.data.business.verificationMarkStyle == .letters {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "textformat").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("The code is cut into the letterforms and nothing extends past them. "
                     + "This is a brand mark, not a scannable symbol — Code 128 needs every "
                     + "column, and the gaps between letters delete some. Verification is "
                     + "unaffected: the code prints in the footer, and dropping the PDF here "
                     + "still checks the page against it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            contrastNote
        }
    }

    private var contrastNote: some View {
        let business = store.data.business
        let field = NSColor(Color(hex: business.accentHex))
        let bars = business.verificationStripInk
            ? Verification.inkColor
            : NSColor(Color(hex: business.accentHex).adjustingBrightness(0.78))
        let contrast = Verification.printContrast(bars: bars, onField: field)
        let scannable = contrast >= Verification.minimumContrast
        return HStack(alignment: .top, spacing: 6) {
            Image(systemName: scannable ? "barcode.viewfinder" : "eye")
                .foregroundStyle(scannable ? .green : .secondary)
                .accessibilityHidden(true)
            Text(scannable
                 ? "Print contrast \(String(format: "%.2f", contrast)) — above the "
                   + "\(String(format: "%.2f", Verification.minimumContrast)) floor, so a scanner "
                   + "can read the strip off a printed sheet."
                 : "Print contrast \(String(format: "%.2f", contrast)), under the "
                   + "\(String(format: "%.2f", Verification.minimumContrast)) floor. The strip is "
                   + "decorative at this tone: verify by dropping the PDF here, or by the code "
                   + "printed in the footer. Switch to ink if you want it scannable — there is no "
                   + "tone in between that passes.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func savePassphrase() {
        store.setVerificationPassphrase(passphrase)
        passphraseNote = "Saved. New invoices will carry a code."
        passphrase = ""
        passphraseConfirm = ""
    }

    private var security: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: store.vaultStatus.isTrouble
                          ? "exclamationmark.triangle.fill" : "lock.shield.fill")
                        .foregroundStyle(store.vaultStatus.isTrouble ? .orange : .green)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.secretsLoaded
                             ? store.vaultStatus.message
                             : "Opening the payment vault…")
                        Text("Sealed with AES-GCM under a key in your login Keychain, at \(PaymentVault.shared.vaultURL.lastPathComponent)."
                             + (store.secretsUnprotected || !store.setAsideDetails.isEmpty
                                ? "" : " data.json holds no payment details."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if store.secretsUnprotected {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("The payment details in use are unverified and stored in plain text in data.json.")
                            Text("They are never added to the existing vault. Once it opens again its own details come back, and these are set aside for you to check.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if store.vaultStatus.isTrouble, store.secretsLoaded, store.unreadableFile == nil {
                    HStack {
                        if store.vaultStatus == .keyUnavailable {
                            Button("Try Again") { store.retryVault() }
                                .help("Opens the vault again, if the Keychain key has come back.")
                        } else {
                            Button("Trust the Current File") {
                                PaymentLock.shared.unlock(reason: "trust the payment file as it is now") {
                                    store.trustVaultFile()
                                }
                            }
                            .help("Only if you know why it changed — for example you restored a backup.")
                        }
                        Button("Start a New Vault…") { confirmingNewVault = true }
                    }
                    if recoveryFailed {
                        Text("The new vault couldn't be saved.")
                            .font(.caption).foregroundStyle(StatusTone.overdue.text)
                    }
                }

                if !store.setAsideDetails.isEmpty { setAsideList }

                Divider()

                Text("Recent changes to payment details").font(.callout.weight(.medium))
                let log = store.vaultChangeLog.reversed().prefix(6)
                if log.isEmpty {
                    Text("No changes recorded yet.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(log)) { entry in
                        HStack {
                            Text(entry.summary).font(.caption)
                            Spacer()
                            Text(Fmt.shortDate(entry.date)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Security").font(.headline)
        }
        .confirmationDialog("Start a new payment vault?", isPresented: $confirmingNewVault,
                            titleVisibility: .visible) {
            Button("Start a New Vault", role: .destructive) {
                let newKey = store.vaultStatus == .keyUnavailable
                PaymentLock.shared.unlock(reason: "start a new payment vault") {
                    recoveryFailed = !store.startNewVault(newKey: newKey)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(store.vaultStatus == .keyUnavailable
                 ? "The encryption key is replaced, so the current vault can never be opened again. "
                   + "The unverified details now on your invoices are sealed into the new one: "
                   + "check them first."
                 : "The current vault file is renamed and kept. The new one starts with only the "
                   + "details on your invoices now, and you enter the rest again.")
        }
    }

    /// Details that turned up in data.json. Shown so they can be recognised or
    /// typed in again by hand; there is deliberately no button that adopts them.
    private var setAsideList: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Unverified payment details were found in data.json. They are not being used.")
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(setAsideMethods) { method in
                    Text(method.displayTitle + ": " + method.fields.filter { !$0.value.isEmpty }.map {
                        "\($0.label) \(paymentLock.isUnlocked ? $0.value : PaymentLock.mask($0.value))"
                    }.joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if !store.setAsideDetails.verificationPassphrase.isEmpty {
                    Text("A verification passphrase").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    if !paymentLock.isUnlocked {
                        Button("Show") { PaymentLock.shared.unlock(reason: "show unverified payment details") }
                    }
                    Button("Discard", role: .destructive) {
                        PaymentLock.shared.unlock(reason: "discard unverified payment details") {
                            store.discardSetAsideDetails()
                        }
                    }
                }
            }
        }
    }

    /// Each different set once, however many invoices carry it.
    private var setAsideMethods: [PaymentMethod] {
        let aside = store.setAsideDetails
        var seen = Set<[String]>()
        return (aside.businessMethods + aside.invoiceMethods.values.flatMap { $0 }
                + aside.templateMethods.values.flatMap { $0 })
            .filter { seen.insert([$0.displayTitle] + $0.fields.map { $0.label + "=" + $0.value }).inserted }
    }

    private var publishing: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Address")
                        TextField(hint: "https://invoice.finecut.com", text: business.publishBaseURL)
                    }
                    GridRow {
                        Text("Token")
                        HStack(spacing: 8) {
                            SecureField(Keychain.publishToken() == nil ? "Paste the token" : "••••••••••••",
                                        text: $publishTokenEntry)
                            Button("Save") {
                                Keychain.setPublishToken(publishTokenEntry)
                                publishTokenEntry = ""
                                tokenSaved = true
                            }
                            .disabled(publishTokenEntry.isEmpty)
                            if Keychain.publishToken() != nil {
                                Button("Remove") {
                                    Keychain.setPublishToken("")
                                    tokenSaved = false
                                }
                            }
                        }
                    }
                }

                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: store.publishingIsConfigured ? "link.circle.fill" : "link.slash")
                        .foregroundStyle(store.publishingIsConfigured ? .green : .secondary)
                        .accessibilityHidden(true)
                    Text(store.publishingIsConfigured
                         ? "Ready. \"Share\" on an invoice publishes it and copies the link. "
                           + "Only the PDF and a short summary — number, dates, total, status — leave "
                           + "this Mac; payment details stay inside the PDF, as they do in an email."
                         : "Publishing is off. Set the address and paste the token from the Worker "
                           + "to turn it on. Nothing is uploaded until you press Share on an invoice.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("A published link is unguessable but not password-protected — anyone holding "
                     + "the URL can open that one invoice, which is what lets a client just click it. "
                     + "Unpublish from the same menu when a job is done.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Publishing").font(.headline)
        }
    }

    private var defaults: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Default currency")
                    Picker("Default currency", selection: business.currencyCode) {
                        ForEach(Fmt.currencyCodes, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 110)

                    Spacer()

                    Text("Payment terms")
                    IntegerField(placeholder: "0", value: business.defaultPaymentTermDays)
                        .frame(width: 50)
                    Text("days").foregroundStyle(.secondary)
                }

                Text("Default notes / terms (anything beyond payment details)").font(.callout)
                BoxedEditor(text: business.defaultNotes, height: 150, label: "Default notes and terms")

                Text("Default footer message").font(.callout)
                TextField("", text: business.defaultFooterMessage)

                Text("New invoices start from these values.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Invoice defaults").font(.headline)
        }
    }

    private var storage: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Next invoice number")
                    IntegerField(placeholder: "1", value: Binding(
                        get: { store.data.nextInvoiceNumber },
                        set: { store.data.nextInvoiceNumber = $0 }
                    ), minimum: 1)
                    .frame(width: 70)
                    Spacer()
                }
                Text(store.storageURL.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                HStack(spacing: 6) {
                    Text("InvoiceGen")
                    Text(AppVersion.display)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                HStack {
                    Button("Reveal data file") {
                        store.saveNow()
                        NSWorkspace.shared.activateFileViewerSelecting([store.storageURL])
                    }
                    Button("Back up…") { backup() }
                    Button("Restore…") { restore() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Data").font(.headline)
        }
    }

    private var iCloud: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if CustomerSync.isAvailable {
                    Toggle("Keep customers in iCloud Drive", isOn: Binding(
                        get: { customerSync.isEnabled },
                        set: { newValue in
                            customerSync.isEnabled = newValue
                            if newValue { store.syncCustomers() }
                        }
                    ))
                    Text("Your customer list is shared with your other Macs through "
                         + "iCloud Drive. Invoices stay on this Mac, and payment details "
                         + "stay in this Mac's encrypted vault — its key never leaves the "
                         + "Keychain, so a shared vault could not be read anyway.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if customerSync.isEnabled {
                        HStack(spacing: 8) {
                            Button("Sync Now") { store.syncCustomers() }
                                .controlSize(.small)
                            if let error = customerSync.lastError {
                                Label(error, systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(StatusTone.overdue.text)
                            } else if let when = customerSync.lastSynced {
                                Text("Last synced \(when.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let url = customerSync.fileURL {
                            Text(url.path.replacingOccurrences(
                                of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                                .font(.caption.monospaced())
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                        }
                    }
                } else {
                    Label("iCloud Drive is not turned on for this Mac.",
                          systemImage: "icloud.slash")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Turn it on in System Settings ▸ Apple Account ▸ iCloud to share "
                         + "your customer list between Macs.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("iCloud").font(.headline)
        }
    }

    private var assist: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Offer to tidy up item wording", isOn: $onDeviceAssist)
                Toggle("Suggest wording as I edit", isOn: $onDeviceAssistProactive)
                    .disabled(!onDeviceAssist)
                    .padding(.leading, 20)
                Text("Checks a line once you pause or move on from it, and shows a suggestion under "
                     + "it only when there is one worth making. Off, the model runs only when you ask.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
                Text("Adds \"Tidy up wording\" to a line item's menu. Apple's model runs on "
                     + "this Mac — nothing is sent anywhere, and it works with no network at all.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: OnDeviceAssist.isReady
                          ? "checkmark.seal.fill" : "exclamationmark.circle")
                        .foregroundStyle(OnDeviceAssist.isReady ? .green : .secondary)
                        .accessibilityHidden(true)
                    Text(OnDeviceAssist.readiness.explanation
                         ?? "Ready. Suggestions are always shown before anything changes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("It rewords only. Quantity, price and the total are never touched, and a "
                     + "suggestion that changes a number is discarded instead of shown.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("On-device assist").font(.headline)
        }
    }

    private var updates: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Check for updates automatically", isOn: $updater.automaticChecks)
                Text("Checks GitHub at most once a day and never installs anything on its own — "
                     + "you are always asked first. Turn this off to keep the app fully offline.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Check Now…") { updater.checkManually() }
                        .disabled(updater.isBusy)
                    if updater.isBusy {
                        ProgressView().controlSize(.small)
                    }
                }
                Text("An update is only installed if it is signed by the same Developer ID as this "
                     + "copy. Anything else is refused and discarded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        } label: {
            Text("Updates").font(.headline)
        }
    }

    // MARK: - Panels

    private func pickLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .pdf, .image]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) {
            store.data.business.logoData = data
        }
    }

    private func backup() {
        BackupPrompt.run(store: store)
    }

    private func restore() {
        RestorePrompt.run(store: store)
    }
}
