import SwiftUI

/// Snow falling towards a wandering heat source and turning into rising sparks. Shared by the
/// iPhone's full-screen scene and the watch app, so both show the same picture.
enum Snowfall {
    private static func noise(_ i: Int, _ k: Double) -> Double {
        let v = sin(Double(i) * 127.1 + k * 311.7) * 43758.5453
        return v - v.rounded(.down)
    }

    static func draw(_ ctx: GraphicsContext, _ size: CGSize, _ t: Double) {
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
