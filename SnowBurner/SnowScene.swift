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
                        Canvas { ctx, size in Snowfall.draw(ctx, size, t) }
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
