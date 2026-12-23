import SwiftUI

/// Full-screen moving picture shown under load. Snow falls towards a heat source and turns into
/// rising sparks. The ground is near black and the readout drifts, so no bright pixel stays put.
/// Drawn at 30 fps with simple shapes: light enough not to disturb the benchmark.
struct SnowScene: View {
    let title: String, time: String, rows: [(String, String)], footer: String
    @State private var born = Date() // state, or every new reading would restart the movement

    var body: some View {
        GeometryReader { outer in
            let safe = outer.safeAreaInsets
            TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                let t = context.date.timeIntervalSince(born)
                GeometryReader { geo in
                    let area = Fold.clearArea(in: CGRect(x: safe.leading, y: safe.top, width: geo.size.width - safe.leading - safe.trailing,
                                                         height: geo.size.height - safe.top - safe.bottom),
                                              divisions: Fold.divisions(geo), occlusions: Fold.occlusions(geo))
                    let width = min(340, area.width - 48)
                    ZStack {
                        Canvas { ctx, size in draw(ctx, size, t) }
                        readout
                            .frame(width: width, alignment: .leading)
                            .position(x: area.midX + sin(t / 23) * max(0, (area.width - width) / 2 - 12),
                                      y: area.midY + sin(t / 31) * max(0, (area.height - 370) / 2))
                    }
                }
            }
            .ignoresSafeArea()
        }
        .background(Color(red: 0.02, green: 0.035, blue: 0.06))
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("轻点返回控制页")
        .accessibilityAddTraits(.isButton)
    }

    private var readout: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(time).font(.system(size: 76, weight: .bold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
            ForEach(rows, id: \.0) { row in
                HStack { Text(row.0); Spacer(); Text(row.1).bold().monospacedDigit() }.font(.title3)
            }
            Text(footer).font(.footnote).opacity(0.75).padding(.top, 6)
        }
        .foregroundStyle(Color(white: 0.86))
        .shadow(color: .black, radius: 6)
    }

    private func noise(_ i: Int, _ k: Double) -> Double {
        let v = sin(Double(i) * 127.1 + k * 311.7) * 43758.5453
        return v - v.rounded(.down)
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize, _ t: Double) {
        let w = size.width, h = size.height, unit = min(w, h)
        // The heat source wanders along the bottom and breathes.
        let heat = CGPoint(x: w * (0.5 + 0.3 * sin(t / 17)), y: h * (0.92 + 0.05 * sin(t / 11)))
        let radius = unit * (0.62 + 0.06 * sin(t * 1.3))
        ctx.fill(Path(ellipseIn: CGRect(x: heat.x - radius, y: heat.y - radius, width: radius * 2, height: radius * 2)),
                 with: .radialGradient(Gradient(colors: [Color(red: 1, green: 0.48, blue: 0.1).opacity(0.75),
                                                         Color(red: 0.75, green: 0.16, blue: 0.02).opacity(0.35), .clear]),
                                       center: heat, startRadius: 0, endRadius: radius))
        for i in 0..<150 {
            let depth = 0.35 + 0.65 * noise(i, 1)
            let fall = (noise(i, 2) + t * 0.07 * depth).truncatingRemainder(dividingBy: 1)
            let x = w * noise(i, 3) + sin(t * 0.6 + Double(i)) * 18 * depth, y = (h + 20) * fall - 10
            let near = hypot(x - heat.x, y - heat.y) / radius
            guard near > 0.55 else { continue } // melted
            let r = 3.6 * depth * min(1, (near - 0.55) * 3)
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                     with: .color(Color(red: 0.8, green: 0.89, blue: 0.97).opacity(0.3 + 0.5 * depth)))
        }
        for i in 0..<70 {
            let life = (noise(i, 4) + t * (0.10 + 0.12 * noise(i, 5))).truncatingRemainder(dividingBy: 1)
            let x = heat.x + (noise(i, 6) - 0.5) * radius * 1.1 + sin(t * 1.7 + Double(i) * 2) * 22 * life
            let y = heat.y - life * h * 0.55, r = 2.6 * (1 - life) + 0.4
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                     with: .color(Color(red: 1, green: 0.75 - 0.4 * life, blue: 0.25 * (1 - life)).opacity(0.9 * (1 - life))))
        }
    }
}

/// Parts of the screen the system has reserved: the fold of a half-open iPhone Duo, and active cameras.
enum Fold {
    static func divisions(_ geo: GeometryProxy) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return geo.reservedRegions(kind: .division).filter(\.isActive).map(\.frame)
    }

    static func occlusions(_ geo: GeometryProxy) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return geo.reservedRegions(kind: .occlusion).filter(\.isActive).map(\.frame)
    }

    /// The largest part of `area` on one side of every reserved region. Equal halves: top or left wins.
    static func clearArea(in area: CGRect, divisions: [CGRect], occlusions: [CGRect]) -> CGRect {
        (divisions + occlusions).reduce(area) { rest, cut in
            guard rest.intersects(cut) else { return rest }
            return [CGRect(x: rest.minX, y: rest.minY, width: rest.width, height: max(0, cut.minY - rest.minY)),
                    CGRect(x: rest.minX, y: rest.minY, width: max(0, cut.minX - rest.minX), height: rest.height),
                    CGRect(x: rest.minX, y: cut.maxY, width: rest.width, height: max(0, rest.maxY - cut.maxY)),
                    CGRect(x: cut.maxX, y: rest.minY, width: max(0, rest.maxX - cut.maxX), height: rest.height)]
                .reduce(.zero) { $1.width * $1.height > $0.width * $0.height + 1 ? $1 : $0 }
        }
    }
}
