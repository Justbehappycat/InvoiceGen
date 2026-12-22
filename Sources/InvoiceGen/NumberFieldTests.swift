import SwiftUI
import AppKit

/// Region formats, and real fields in an offscreen window: that showing a number
/// never changes it, and that typing gives the number the region means.
@MainActor
enum NumberFieldTests {
    private static var failures = 0

    static func run() {
        reading(); roundTrips(); showing(); typing(); wholeNumbers()
        print(failures == 0 ? "all number-field checks passed" : "\(failures) FAILED")
        if failures > 0 { exit(1) }
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failures += 1 }
        print("  \(ok ? "ok  " : "FAIL") \(name)\(ok || detail.isEmpty ? "" : " — \(detail)")")
    }

    private static func n(_ text: String) -> Decimal {
        Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))!
    }

    private static func reading() {
        print("typed from nothing, by region:")
        let cases: [(String, String, String?)] = [
            ("en_US", "12.5", "12.5"), ("en_US", "12,5", "12.5"), ("en_US", "1,250", "1250"),
            ("en_US", "1,250.50", "1250.5"), ("en_US", "1.250,50", "1250.5"), ("en_US", "1,234,567", "1234567"),
            ("en_US", "0,250", "0.25"), ("en_US", "1,2,3", nil), ("en_US", "5-3", nil),
            ("de_DE", "12,5", "12.5"), ("de_DE", "12.5", "12.5"), ("de_DE", "1.250", "1250"),
            ("de_DE", "1.250,50", "1250.5"), ("de_DE", "1,250.50", "1250.5"), ("de_DE", "1,", "1"),
            ("de_DE", "-3,5", "-3.5"), ("de_DE", "1,2,3", nil), ("de_DE", "", "0"),
            ("fr_FR", "1 250,5", "1250.5"), ("fr_FR", "1\u{202F}250,5", "1250.5"), ("fr_FR", "1.250", "1.25"),
            ("de_CH", "1’250.5", "1250.5"), ("de_CH", "12,5", "12.5"), ("en_IN", "12,34,567.5", "1234567.5"),
            ("sv_SE", "\u{2212}3,5", "-3.5"), ("ar_EG", "١٢٫٥", "12.5"),
        ]
        for (region, text, expected) in cases {
            let got = DecimalField.value(for: text, locale: Locale(identifier: region))
            check("\(region) \"\(text)\" → \(expected ?? "leave")", got == expected.map(n), "\(String(describing: got))")
        }
    }

    private static func roundTrips() {
        print("what a field shows reads back as the same number:")
        for region in ["en_US", "de_DE", "fr_FR", "de_CH", "en_IN", "sv_SE", "pt_BR", "ar_EG", "ja_JP"] {
            let locale = Locale(identifier: region)
            let wrong = ["0", "0.5", "12.5", "1.25", "0.125", "1.125", "1075", "1250.5", "1234567.89", "-12.5", "-1250"].filter {
                DecimalField.value(for: DecimalField.string(from: n($0), locale: locale),
                                   locale: locale, isGrouped: true) != n($0)
            }
            check(region, wrong.isEmpty, wrong.joined(separator: " "))
        }
    }

    // MARK: Real fields

    private final class Model: ObservableObject {
        @Published var value: Decimal { didSet { writes += 1 } }
        @Published var count: Int { didSet { writes += 1 } }
        var writes = 0
        init(_ value: Decimal, count: Int = 0) { self.value = value; self.count = count }
    }

    private struct Fields: View {
        @ObservedObject var model: Model
        let locale: Locale
        let whole: Bool
        var body: some View {
            VStack {
                if whole {
                    IntegerField(placeholder: "", value: $model.count, minimum: 1)
                } else {
                    DecimalField(placeholder: "", value: $model.value, locale: locale)
                }
                TextField("elsewhere", text: .constant(""))
            }.frame(width: 200, height: 80)
        }
    }

    @MainActor private final class Bench {
        let model: Model
        let window: NSWindow
        init(_ model: Model, _ region: String = "en_US", whole: Bool = false) {
            self.model = model
            window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 200, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(
                rootView: Fields(model: model, locale: Locale(identifier: region), whole: whole))
            window.orderFront(nil)
            spin()
        }
        func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.08)) }
        private var fields: [NSTextField] {
            func all(_ view: NSView) -> [NSTextField] {
                (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(all)
            }
            return all(window.contentView!).filter(\.isEditable)
                .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        }
        var shown: String { fields.first?.stringValue ?? "no field" }
        private var editor: NSTextView? { window.firstResponder as? NSTextView }
        func focus() { window.makeFirstResponder(fields.first); spin() }
        func leave() { window.makeFirstResponder(fields.last); spin() }
        func selectAll() { editor?.selectAll(nil) }
        func end() { editor?.moveToEndOfDocument(nil) }
        func type(_ text: String) {
            for character in text { editor?.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)); spin() }
        }
        func paste(_ text: String) { editor?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)); spin() }
        func delete() { editor?.deleteBackward(nil); spin() }
        func close() { window.orderOut(nil); window.contentViewController = nil }
    }

    private static func showing() {
        print("showing a number, then clicking in and out, changes nothing:")
        for (region, value, text) in [("de_DE", "12.5", "12,5"), ("de_DE", "1250.5", "1.250,5"),
                                      ("fr_FR", "12.5", "12,5"), ("en_US", "12.34567", "12.3457"),
                                      ("de_DE", "0.123456", "0,1235")] {
            let model = Model(n(value)), bench = Bench(model, region)
            let shown = bench.shown
            bench.focus(); bench.leave()
            check("\(region) \(value) shows \(text)", shown == text && model.value == n(value) && model.writes == 0,
                  "shows \(shown), now \(model.value), \(model.writes) writes")
            bench.close()
        }
    }

    private static func typing() {
        print("typing in a real field:")
        func trial(_ name: String, _ region: String, _ start: String, _ expected: String, _ text: String,
                   _ keys: (Bench) -> Void) {
            let model = Model(n(start)), bench = Bench(model, region)
            bench.focus()
            keys(bench)
            let live = model.value
            bench.leave()
            check(name, live == n(expected) && model.value == live && bench.shown == text,
                  "\(live) typing, \(model.value) after, shows \(bench.shown)")
            bench.close()
        }
        trial("German 12,5", "de_DE", "7", "12.5", "12,5") { $0.selectAll(); $0.type("12,5") }
        trial("German 12.5, the other mark", "de_DE", "7", "12.5", "12,5") { $0.selectAll(); $0.type("12.5") }
        trial("German 1.250", "de_DE", "7", "1250", "1.250") { $0.selectAll(); $0.type("1.250") }
        trial("German 12.5 pasted over 1.075", "de_DE", "1075", "12.5", "12,5") { $0.selectAll(); $0.paste("12.5") }
        trial("US 12,5, the other mark", "en_US", "7", "12.5", "12.5") { $0.selectAll(); $0.type("12,5") }
        trial("US last digit deleted from 1,075", "en_US", "1075", "107", "107") { $0.end(); $0.delete() }
        trial("US digit added to 1,075", "en_US", "1075", "10752", "10,752") { $0.end(); $0.type("2") }
        trial("US 1,250 typed, then a digit deleted", "en_US", "7", "125", "125") {
            $0.selectAll(); $0.type("1,250"); $0.end(); $0.delete()
        }
        trial("German last digit deleted from 1.075", "de_DE", "1075", "107", "107") { $0.end(); $0.delete() }
        trial("cleared to zero", "de_DE", "500", "0", "0") { b in b.end(); for _ in 0..<3 { b.delete() } }
        trial("half-typed 1, on leaving", "de_DE", "7", "1", "1") { $0.selectAll(); $0.type("1,") }

        let model = Model(n("7")), bench = Bench(model, "de_DE")
        bench.focus(); bench.selectAll(); bench.type("12,5")
        model.value = n("1250.5"); bench.spin()
        check("a change from elsewhere, such as undo, is shown", bench.shown == "1.250,5" && model.value == n("1250.5"),
              "shows \(bench.shown), \(model.value)")
        bench.close()
    }

    private static func wholeNumbers() {
        print("whole numbers:")
        var model = Model(0, count: 0), bench = Bench(model, whole: true)
        check("showing 0 doesn't raise it to the minimum", model.count == 0 && model.writes == 0, "\(model.count)")
        bench.close()
        model = Model(0, count: 30); bench = Bench(model, whole: true)
        bench.focus(); bench.selectAll(); bench.type("4x5"); bench.leave()
        check("typing 4x5 gives 45", model.count == 45 && bench.shown == "45", "\(model.count), shows \(bench.shown)")
        bench.close()
    }
}
