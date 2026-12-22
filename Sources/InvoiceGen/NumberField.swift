import SwiftUI

/// A number field where clearing it means zero.
///
/// SwiftUI's `TextField(value:format:)` parses on every keystroke and, when the
/// parse fails, puts the old value back. An empty string is a failed parse — so
/// deleting the last digit of "500" silently restores 500, and the only way to
/// reach zero is to select-all and type over it. Here the text is the state and
/// the number follows it: empty parses as zero, and a half-typed "1." simply
/// leaves the value alone until it means something.
///
/// Only an edit writes the number. The text the field puts there itself is
/// rounded and in the Mac's own region format; reading that back once turned
/// 12.5 into 125 just by opening an invoice on a Mac that writes "12,5".
struct DecimalField: View {
    let placeholder: String
    @Binding var value: Decimal
    var alignment: TextAlignment = .leading
    var locale: Locale = .current

    @State private var text: String = ""
    /// The number the text was typed to mean; nil when the field wrote the text.
    @State private var typed: Decimal?
    /// Whether the grouping marks in the text are known to be grouping.
    @State private var isGrouped = true
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(placeholder, text: Binding(get: { text }, set: edit))
            .multilineTextAlignment(alignment)
            .focused($isFocused)
            .onAppear(perform: showValue)
            .onChange(of: value) { newValue in
                // Only rewrite the text when the value moved somewhere the
                // typing didn't put it — otherwise typing fights itself.
                if newValue != typed { showValue() }
            }
            .onChange(of: isFocused) { focused in
                // Tidy up once, on the way out — never mid-edit.
                if !focused { showValue() }
            }
    }

    private func showValue() {
        text = Self.string(from: value, locale: locale)
        typed = nil
        isGrouped = true
    }

    private func edit(_ newText: String) {
        // AppKit also reports the text unchanged when editing ends.
        guard newText != text else { return }
        let marks = NumberMarks(locale: locale)
        isGrouped = marks.isGrouped(newText, after: text, wasGrouped: isGrouped)
        text = newText
        guard let next = Self.value(for: newText, locale: locale, isGrouped: isGrouped) else { return }
        typed = next
        if next != value { value = next }
    }

    /// What the typed text means, or nil to leave the value untouched.
    /// Empty is zero — that is the whole point. An unparseable fragment
    /// ("-", "abc") means "not yet", so the value keeps its last meaning
    /// and the text keeps what was typed.
    static func value(for text: String, locale: Locale = .current, isGrouped: Bool = false) -> Decimal? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return 0 }
        return NumberMarks(locale: locale).decimal(from: trimmed, isGrouped: isGrouped)
    }

    static func string(from value: Decimal, locale: Locale = .current) -> String {
        Fmt.quantity(value, locale: locale)
    }
}

/// Reads a number the way the Mac's region writes it.
///
/// The region's own marks come first. The other one is still understood where
/// it can only mean one thing: "12.5" typed on a German Mac is twelve and a
/// half, because a grouping mark is followed by three digits. "1.250" there is
/// one thousand two hundred and fifty.
struct NumberMarks {
    /// "." or ",", whichever this region puts before the decimals.
    let decimal: Character
    /// The one of the two that isn't.
    let other: Character
    /// Whether this region groups with `other`, rather than a space or apostrophe.
    let groupsWithOther: Bool
    private let grouping: String

    init(locale: Locale) {
        let decimal = Self.plain(locale.decimalSeparator ?? ".").first == "," ? Character(",") : "."
        other = decimal == "," ? "." : ","
        grouping = Self.plain(locale.groupingSeparator ?? "")
        groupsWithOther = grouping == String(other)
        self.decimal = decimal
    }

    /// Any script's digits, minus signs and Arabic separators as ASCII.
    private static func plain(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x200E, 0x200F, 0x061C: continue              // direction marks
            case 0x2212: out += "-"
            case 0x066B: out += "."
            case 0x066C: out += ","
            case 0x00A0, 0x202F, 0x2009: out += " "
            case 0x2019: out += "'"
            default:
                if let digit = Character(scalar).wholeNumberValue, (0...9).contains(digit) {
                    out += String(digit)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    /// Groups of three after the first, or India's twos before a last three.
    private static func isGrouping(_ text: Substring, by mark: Character) -> Bool {
        let groups = text.split(separator: mark, omittingEmptySubsequences: false)
        guard groups.count > 1, let first = groups.first, let last = groups.last else { return false }
        return (1...3).contains(first.count) && first.first != "0" && last.count == 3
            && groups.dropFirst().dropLast().allSatisfy { $0.count == 3 || $0.count == 2 }
    }

    /// Deleting a digit from "1,250" leaves "1,25", which still means 125; the
    /// same text typed from nothing is one and a quarter. So: marks are grouping
    /// once they have been, until an edit adds one that doesn't fit.
    func isGrouped(_ new: String, after old: String, wasGrouped: Bool) -> Bool {
        let new = Self.plain(new), old = Self.plain(old)
        if Self.isGrouping(new.prefix { $0 != decimal }, by: other) { return true }
        let start = zip(new, old).prefix { $0 == $1 }.count
        let end = zip(new.dropFirst(start).reversed(), old.dropFirst(start).reversed())
            .prefix { $0 == $1 }.count
        let added = new.dropFirst(start).dropLast(end)
        return wasGrouped && !added.contains(other)
    }

    func decimal(from text: String, isGrouped: Bool) -> Decimal? {
        var body = Substring(Self.plain(text))
        let isNegative = body.first == "-"
        if isNegative { body = body.dropFirst() }
        if !groupsWithOther, !grouping.isEmpty {
            body = Substring(body.replacingOccurrences(of: grouping, with: ""))
        }
        // The whole text has to be a number, so "12abc" doesn't become 12.
        guard body.contains(where: \.isNumber),
              body.allSatisfy({ $0.isNumber || $0 == decimal || $0 == other }) else { return nil }

        var point = decimal
        let others = body.filter { $0 == other }.count
        if others > 0 {
            let whole = body.prefix { $0 != decimal }
            let hasDecimal = whole.count < body.count
            if body.dropFirst(whole.count).contains(other) {
                // "1,250.50" where the comma is the decimal: written the other way round.
                guard others == 1,
                      Self.isGrouping(body.prefix { $0 != other }, by: decimal) else { return nil }
                point = other
            } else if others == 1, !hasDecimal, !groupsWithOther {
                point = other
            } else if Self.isGrouping(whole, by: other) || (groupsWithOther && isGrouped) {
                // Grouping, dropped below.
            } else if others == 1, !hasDecimal {
                point = other
            } else {
                return nil
            }
        }
        guard body.filter({ $0 == point }).count <= 1 else { return nil }
        let digits = body.compactMap { $0 == point ? "." : $0.isNumber ? String($0) : nil }.joined()
        return Decimal(string: (isNegative ? "-" : "") + digits, locale: Locale(identifier: "en_US_POSIX"))
    }
}

/// The same, for whole numbers — payment terms, the next invoice number.
struct IntegerField: View {
    let placeholder: String
    @Binding var value: Int
    var minimum: Int = 0
    var alignment: TextAlignment = .leading

    @State private var text: String = ""
    @FocusState private var isFocused: Bool

    /// Empty means the floor, not "put the old number back".
    static func value(for digits: String, minimum: Int) -> Int? {
        if digits.isEmpty { return minimum }
        guard let parsed = Int(digits) else { return nil }
        return max(minimum, parsed)
    }

    var body: some View {
        TextField(placeholder, text: Binding(get: { text }, set: edit))
            .multilineTextAlignment(alignment)
            .focused($isFocused)
            .onAppear { text = String(value) }
            .onChange(of: value) { newValue in
                if Int(text) != newValue { text = String(newValue) }
            }
            .onChange(of: text) { newText in
                let digits = newText.filter(\.isNumber)
                if digits != newText, newText != String(value) { text = digits }
            }
            .onChange(of: isFocused) { focused in
                if !focused { text = String(value) }
            }
    }

    /// As above: only an edit writes the number, never the field's own text.
    private func edit(_ newText: String) {
        guard newText != text else { return }
        text = newText
        if let next = Self.value(for: newText.filter(\.isNumber), minimum: minimum), next != value {
            value = next
        }
    }
}
