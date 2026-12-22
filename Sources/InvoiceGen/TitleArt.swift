import SwiftUI

/// The picture on a page's title card. Drawn, not stored: a project or customer
/// always gets the same one, because it is worked out from the id.
struct TitleArt: View {
    enum Kind {
        /// A poster for the job, one of four compositions.
        case poster(UUID?)
        /// A lens iris in the customer's own colour.
        case iris(UUID?)
        case bars
        case leader
        /// Level meters, for a report.
        case levels
    }

    let kind: Kind
    static let ground = Vivid.color(0x1A2122)

    var body: some View {
        Canvas { context, size in
            switch kind {
            case .poster(let id): Self.poster(context, size, id)
            case .iris(let id): Self.iris(context, size, Vivid.mark(for: id))
            case .bars: Self.bars(context, size)
            case .leader: Self.leader(context, size)
            case .levels: Self.levels(context, size)
            }
        }
        .background(Self.ground)
        .accessibilityHidden(true)
    }

    /// Repeatable numbers in 0..<1 from an id.
    private struct Dice {
        var state: UInt64
        init(_ id: UUID?) {
            state = 0xCBF2_9CE4_8422_2325
            if let id { withUnsafeBytes(of: id.uuid) { for byte in $0 { state = (state ^ UInt64(byte)) &* 0x100_0000_01B3 } } }
        }
        mutating func roll() -> CGFloat {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return CGFloat(state >> 40) / CGFloat(1 << 24)
        }
    }

    private static func circle(_ center: CGPoint, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }

    private static func poster(_ context: GraphicsContext, _ size: CGSize, _ id: UUID?) {
        var dice = Dice(id)
        let w = size.width, h = size.height
        let sets = [[0x3E6A69, 0x78AEBF, 0xBA7C65, 0xA89889], [0x3C4A4D, 0xA89A33, 0x95A478, 0xBA7C65],
                    [0x6B7E7D, 0xBA7C65, 0x78AEBF, 0x3E6A69], [0x3E6A69, 0x95A478, 0xA89889, 0xA89A33]]
        let inks = sets[Int(dice.roll() * 4)].map(Vivid.color)
        // Left of the top corner, where the buttons go.
        let across = w * (0.56 + dice.roll() * 0.08)

        switch Int(dice.roll() * 4) {
        case 0: // A low sun over hills.
            context.fill(circle(CGPoint(x: across, y: h * 0.46), h * 0.34), with: .color(inks[2]))
            for layer in 0..<3 {
                let base = h * (0.52 + CGFloat(layer) * 0.17), swell = h * 0.13, shift = dice.roll() * 6
                var hill = Path()
                hill.move(to: CGPoint(x: 0, y: h))
                for step in 0...60 {
                    let t = CGFloat(step) / 60
                    hill.addLine(to: CGPoint(x: t * w, y: base + sin(t * (7 + CGFloat(layer) * 2) + shift) * swell))
                }
                hill.addLine(to: CGPoint(x: w, y: h))
                hill.closeSubpath()
                context.fill(hill, with: .color([inks[1], inks[0], Vivid.color(0x2A3638)][layer]))
            }
        case 1: // A projector's throw.
            let lamp = CGPoint(x: w * 0.92, y: h * (0.62 + dice.roll() * 0.2))
            for beam in 0..<9 {
                let a = CGFloat.pi * (0.72 + CGFloat(beam) * 0.062), reach = w
                var ray = Path()
                ray.move(to: lamp)
                ray.addLine(to: CGPoint(x: lamp.x + cos(a) * reach, y: lamp.y + sin(a) * reach))
                ray.addLine(to: CGPoint(x: lamp.x + cos(a + 0.12) * reach, y: lamp.y + sin(a + 0.12) * reach))
                ray.closeSubpath()
                context.fill(ray, with: .color(inks[beam % 4].opacity(0.9)))
            }
            context.fill(circle(lamp, h * 0.2), with: .color(ground))
            context.fill(circle(lamp, h * 0.11), with: .color(inks[3]))
        case 2: // Rings, like a reel seen up close.
            let hub = CGPoint(x: across, y: h * (0.75 + dice.roll() * 0.3))
            for ring in 0..<6 {
                context.fill(circle(hub, h * (1.12 - CGFloat(ring) * 0.18)),
                             with: .color(ring == 5 ? ground : inks[ring % 4]))
            }
        default: // A skyline and its moon.
            context.fill(circle(CGPoint(x: across, y: h * 0.36), h * 0.22), with: .color(inks[2]))
            var x = w * 0.36, n = 0
            while x < w {
                let wide = h * (0.13 + dice.roll() * 0.16), tall = h * (0.25 + dice.roll() * 0.5)
                context.fill(Path(CGRect(x: x, y: h - tall, width: wide, height: tall)),
                             with: .color([inks[0], inks[1], Vivid.color(0x2A3638), inks[3]][n % 4]))
                x += wide + 2
                n += 1
            }
        }
    }

    private static func iris(_ context: GraphicsContext, _ size: CGSize, _ hex: Int) {
        let h = size.height, blades = 8
        let c = CGPoint(x: max(size.width - h * 1.85, size.width / 2), y: h / 2)
        let outer = h * 0.86, inner = h * 0.25, turn = 2 * CGFloat.pi / CGFloat(blades)
        func at(_ radius: CGFloat, _ angle: CGFloat) -> CGPoint {
            CGPoint(x: c.x + cos(angle) * radius, y: c.y + sin(angle) * radius)
        }
        for blade in 0..<blades {
            let a = CGFloat(blade) * turn
            var path = Path()
            path.move(to: at(inner, a))
            path.addLine(to: at(inner, a + turn))
            path.addLine(to: at(outer, a + turn * 2.1))
            path.addArc(center: c, radius: outer, startAngle: .radians(a + turn * 2.1),
                        endAngle: .radians(a + turn * 1.1), clockwise: true)
            path.closeSubpath()
            context.fill(path, with: .color(Vivid.color(hex)))
            // Each blade catches the light a little differently.
            let shade = 0.30 + 0.28 * cos(a - 0.9)
            context.fill(path, with: .color(ground.opacity(max(0.04, shade))))
            context.stroke(path, with: .color(ground), lineWidth: 1.5)
        }
    }

    private static func bars(_ context: GraphicsContext, _ size: CGSize) {
        let inks = [0xA89889, 0xA89A33, 0x78AEBF, 0x95A478, 0xBA7C65, 0x3E6A69, 0x6B7E7D]
        let start = size.width * 0.42, wide = (size.width - start) / CGFloat(inks.count)
        for (n, hex) in inks.enumerated() {
            let x = start + CGFloat(n) * wide
            context.fill(Path(CGRect(x: x, y: 0, width: wide + 0.5, height: size.height * 0.74)), with: .color(Vivid.color(hex)))
            let under = n % 2 == 0 ? inks[inks.count - 1 - n] : 0x1A2122
            context.fill(Path(CGRect(x: x, y: size.height * 0.74, width: wide + 0.5, height: size.height * 0.26)),
                         with: .color(Vivid.color(under)))
        }
    }

    private static func levels(_ context: GraphicsContext, _ size: CGSize) {
        let steps = 11, gap: CGFloat = 3
        let tall = (size.height - gap) / CGFloat(steps), wide = tall * 2.1
        var x = size.width * 0.36, n = 0
        while x < size.width {
            // Rises across the card with a beat to it, like a good year.
            let t = (x - size.width * 0.36) / (size.width * 0.64)
            let lit = Int((0.24 + 0.50 * t + 0.20 * sin(CGFloat(n) * 1.9)) * CGFloat(steps))
            for step in 0..<steps {
                let hex = step >= 8 ? 0xBA7C65 : step >= 6 ? 0xA89A33 : step >= 3 ? 0x95A478 : 0x3E6A69
                let box = CGRect(x: x, y: size.height - CGFloat(step + 1) * tall, width: wide - gap, height: tall - gap)
                context.fill(Path(roundedRect: box, cornerRadius: 2),
                             with: .color(step < lit ? Vivid.color(hex) : .white.opacity(0.045)))
            }
            x += wide
            n += 1
        }
    }

    private static func leader(_ context: GraphicsContext, _ size: CGSize) {
        let h = size.height, c = CGPoint(x: size.width * 0.78, y: h / 2)
        let line = GraphicsContext.Shading.color(Vivid.color(0xA89889))
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Vivid.color(0x3C4A4D).opacity(0.6)))
        var sweep = Path()
        sweep.move(to: c)
        sweep.addArc(center: c, radius: size.width, startAngle: .degrees(-90), endAngle: .degrees(35), clockwise: false)
        sweep.closeSubpath()
        context.fill(sweep, with: .color(Vivid.color(0x3E6A69)))
        var cross = Path()
        cross.move(to: CGPoint(x: size.width * 0.6, y: c.y)); cross.addLine(to: CGPoint(x: size.width, y: c.y))
        cross.move(to: CGPoint(x: c.x, y: 0)); cross.addLine(to: CGPoint(x: c.x, y: h))
        context.stroke(cross, with: line, lineWidth: 1)
        context.stroke(circle(c, h * 0.40), with: line, lineWidth: 3)
        context.stroke(circle(c, h * 0.31), with: line, lineWidth: 3)
    }
}

/// How a page opens: its name over its picture. Dark in both appearances, like
/// a title on screen, so the lettering never depends on the art behind it.
struct TitleCard<Actions: View>: View {
    let kind: TitleArt.Kind
    let label: String
    let title: String
    var detail = ""
    var height: CGFloat = 148
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 5) {
                SlateLabel(label)
                Spacer(minLength: 0)
                Text(title)
                    .font(.system(size: 28, weight: .semibold))
                    .lineLimit(2).minimumScaleFactor(0.7)
                    .fixedSize(horizontal: false, vertical: true)
                if !detail.isEmpty {
                    Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .shadow(color: TitleArt.ground, radius: 6)
            .padding(18)
            .frame(maxWidth: 440, maxHeight: .infinity, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            // The corner is cut out of the picture, so a button never sits on it.
            if Actions.self != EmptyView.self {
                HStack(spacing: 8) { actions() }
                    .padding(10)
                    .background {
                        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(TitleArt.ground)
                            .padding([.top, .trailing], -12)
                    }
            }
        }
        .foregroundStyle(.white)
        .frame(height: height)
        .background {
            TitleArt(kind: kind).mask {
                LinearGradient(stops: [.init(color: .clear, location: 0.30), .init(color: .black, location: 0.62)],
                               startPoint: .leading, endPoint: .trailing)
            }
        }
        .background(TitleArt.ground)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.white.opacity(0.08)) }
        .environment(\.colorScheme, .dark)
    }
}

/// Bare film: near-black with a row of perforations along each edge.
struct FilmBase: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Vivid.color(0x101415)))
            var x: CGFloat = 8
            while x < size.width - 8 {
                for y in [5, size.height - 11] {
                    context.fill(Path(roundedRect: CGRect(x: x, y: y, width: 8, height: 6), cornerRadius: 1.5),
                                 with: .color(.white.opacity(0.22)))
                }
                x += 16
            }
        }
        .accessibilityHidden(true)
    }
}

/// A job's payments as a strip of film, a frame each, coloured by where the
/// money has got to.
struct FilmStrip: View {
    struct Frame: Identifiable {
        let id: UUID
        let name: String
        let amount: String
        let date: Date
        let status: String
        /// Nil until it has been billed.
        let tone: StatusTone?
    }
    let frames: [Frame]

    var body: some View {
        GeometryReader { geo in
            let gap: CGFloat = 4
            let wide = min(150, (geo.size.width - 16 - gap * CGFloat(frames.count - 1)) / CGFloat(max(frames.count, 1)))
            HStack(spacing: gap) {
                ForEach(frames) { frame in picture(frame, wide: max(wide, 2)) }
                // The rest of the reel, not shot yet.
                let blank = Int(((geo.size.width - 16) / (wide + gap)).rounded(.up)) - frames.count
                ForEach(0..<max(blank, 0), id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Color.white.opacity(0.035))
                        .frame(width: max(wide, 2), height: 54)
                }
            }
            .padding(.horizontal, 8)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
        }
        .frame(height: 84)
        .background { FilmBase() }
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func picture(_ frame: Frame, wide: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        let light = frame.tone != nil && frame.tone != .draft
        let words = "\(frame.name), \(frame.amount), due \(Fmt.shortDate(frame.date)), \(frame.status)"
        return VStack(alignment: .leading, spacing: 1) {
            if wide >= 64 {
                Text(frame.amount).font(.callout.weight(.semibold)).monospacedDigit()
                Text(frame.date.formatted(.dateTime.month(.abbreviated).day())).font(.caption)
                if wide >= 84 { Text(frame.status).font(.caption) }
            }
        }
        .lineLimit(1).minimumScaleFactor(0.7)
        .foregroundStyle(light ? Vivid.ink : .white)
        .padding(.horizontal, 7)
        .frame(width: wide, height: 54, alignment: .leading)
        .background(frame.tone.map { Color(nsColor: $0.hue) } ?? Color.white.opacity(0.07), in: shape)
        .overlay {
            if frame.tone == nil {
                shape.strokeBorder(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .help(words)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words)
    }
}

/// One figure in a row of them.
struct FactCell: View {
    let label: String
    let value: String
    var tint: Color = .primary
    var first = false
    var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            SlateLabel(label)
            Text(value).font(.system(size: 18, weight: .semibold)).monospacedDigit()
                .foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.6)
            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            if !first { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1) }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Group boxes on the same panel as everything else.
struct PanelBoxStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            configuration.label
            configuration.content
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(Panel())
        }
    }
}
