import SwiftUI

/// The small amounts of colour. Surfaces stay the system's own; these only
/// ever fill something the size of an icon, a dot or one button.
///
/// One muted palette for all of it. Terracotta, sage and sky also carry
/// overdue, paid and sent (see StatusPalette), and brass is only ever "now".
enum Vivid {
    static func ns(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    static func color(_ hex: Int) -> Color { Color(nsColor: ns(hex)) }

    static let brass = color(0xB0955A)
    static let ink = color(0x141A1B)
    /// Links, focus rings and pressed-in controls: deep teal on white, sky on
    /// dark, because either one alone disappears on the other.
    static let accent = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? ns(0x78AEBF) : ns(0x3E6A69)
    })

    /// Customers. Not brass, which means now, nor terracotta, which means late.
    static let marks = [0x78AEBF, 0xA89889, 0x3E6A69, 0xA89A33, 0x95A478, 0x6B7E7D]

    /// A customer keeps one colour everywhere and on every launch, so it comes
    /// from the id itself; `hashValue` changes each time the app starts.
    static func mark(for id: UUID?) -> Int {
        guard let id else { return 0x3C4A4D }
        let sum = withUnsafeBytes(of: id.uuid) { $0.reduce(0) { $0 + Int($1) } }
        return marks[sum % marks.count]
    }

    /// Lettering for a palette colour: white on the three deep ones.
    static func lettering(on hex: Int) -> Color {
        [0x3E6A69, 0x3C4A4D, 0x6B7E7D].contains(hex) ? .white : ink
    }
}

extension SidebarSection {
    var tint: Int {
        switch self {
        case .home: return 0x3E6A69
        case .invoices: return 0x78AEBF
        case .projects: return 0xA89A33
        case .customers: return 0xBA7C65
        case .reports: return 0xA89889
        case .items: return 0x95A478
        case .settings: return 0x6B7E7D
        }
    }
}

struct SectionIcon: View {
    let section: SidebarSection
    var body: some View {
        Image(systemName: section.systemImage)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Vivid.lettering(on: section.tint))
            .frame(width: 20, height: 20)
            .background(Vivid.color(section.tint), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct CustomerMark: View {
    let customer: Customer?
    var size: CGFloat = 24
    var body: some View {
        Text(customer?.name.first.map { String($0).uppercased() } ?? "?")
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(Vivid.lettering(on: Vivid.mark(for: customer?.id)))
            .frame(width: size, height: size)
            .background(Vivid.color(Vivid.mark(for: customer?.id)), in: Circle())
            .accessibilityHidden(true)
    }
}

/// The small label over a value, as on a slate.
struct SlateLabel: View {
    let text: String
    let color: Color
    init(_ text: String, color: Color = .secondary) { self.text = text; self.color = color }
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            .tracking(0.6)
            .foregroundStyle(color)
            .lineLimit(1)
            .accessibilityLabel(text)
    }
}

/// Cells in fixed proportions, all as tall as the tallest, so rows stacked on
/// each other share the same column lines whatever is written in them.
struct SlateRow: Layout {
    let weights: [CGFloat]

    private func widths(_ total: CGFloat, _ count: Int) -> [CGFloat] {
        let used = (0..<count).map { $0 < weights.count ? weights[$0] : 1 }
        let sum = max(used.reduce(0, +), 1)
        return used.map { total * $0 / sum }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let total = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 480, height: 0)).width
        let height = zip(subviews, widths(total, subviews.count))
            .map { $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height }.max() ?? 0
        return CGSize(width: total, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(bounds.width, subviews.count)) {
            view.place(at: CGPoint(x: x, y: bounds.minY),
                       proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}

/// The one panel surface: a faint fill and a hairline.
struct Panel: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .background(Color.primary.opacity(0.035), in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.1)) }
    }
}

/// The step an invoice is waiting for. One per screen.
struct NextStepButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Vivid.ink)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(Vivid.brass.opacity(configuration.isPressed ? 0.75 : 1),
                        in: RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous))
            .contentShape(Rectangle())
    }
}
