import SwiftUI

// The logo as the splash screen and the entry screen show it. Both are made of the same pieces, so
// that one goes on where the other ends.

extension EnvironmentValues {
    /// False while the splash screen covers the page.
    @Entry var isSplashOver = true
}

/// The app's mark, always whole: on the entry screen it moves to the corner and only gets smaller.
struct LogoMark: View {
    static let splashSize: CGFloat = 134

    let size: CGFloat

    var body: some View {
        Image("Logo")
            .resizable()
            .frame(width: size, height: size)
            .shadow(color: Color(red: 0.08, green: 0.016, blue: 0.04).opacity(0.5), radius: size * 0.11, y: size * 0.1)
            .accessibilityHidden(true)
    }
}

/// The only colour on the page: the light the logo gives, ember below it and plum above.
struct LogoGlow: View {
    var scale: CGFloat = 1

    var body: some View {
        ZStack {
            SoftLight(color: Color(red: 0.886, green: 0.180, blue: 0.282), strength: 0.215,
                      radii: CGSize(width: 150 * scale, height: 146 * scale))
                .offset(x: -26 * scale, y: 34 * scale)
            SoftLight(color: Color(red: 0.988, green: 0.498, blue: 0.361), strength: 0.055,
                      radii: CGSize(width: 92 * scale, height: 86 * scale))
                .offset(x: -46 * scale, y: 62 * scale)
            SoftLight(color: Color(red: 0.627, green: 0.247, blue: 0.471), strength: 0.125,
                      radii: CGSize(width: 165 * scale, height: 150 * scale))
                .offset(x: 36 * scale, y: -42 * scale)
        }
        // Light takes no room: wider than the phone, it would push the page aside.
        .frame(width: 0, height: 0)
    }
}

/// A light without an edge. A plain two-colour gradient would show a disc.
struct SoftLight: View {
    let color: Color
    let strength: Double
    let radii: CGSize

    private static let reach = 1.9
    private static let falloff: [(place: CGFloat, share: Double)] = (0...16).map { step in
        let place = Double(step) / 16
        return (place, step == 16 ? 0 : exp(-1.6 * pow(place * reach, 2)))
    }

    var body: some View {
        EllipticalGradient(stops: Self.falloff.map { .init(color: color.opacity(strength * $0.share), location: $0.place) },
                           center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
            .frame(width: radii.width * 2 * Self.reach, height: radii.height * 2 * Self.reach)
    }
}

/// Rings that leave the logo as a signal does: slowly, and faster during a scan.
struct LogoRings: View {
    /// The first ring; the others are born from it.
    let radius: CGFloat
    /// They start anew each time they come back.
    let isShown: Bool
    let isScanning: Bool
    /// Where the rings fade out, measured from the logo's centre.
    let top: CGFloat
    let bottom: CGFloat
    /// The words the rings pass behind, measured from the logo's centre.
    let words: CGRect

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clock = RingClock(speed: 0)

    private static let reach: CGFloat = 380
    private static let gap: CGFloat = 48

    var body: some View {
        TimelineView(.animation(paused: reduceMotion || !isShown)) { timeline in
            Canvas { context, size in
                context.translateBy(x: size.width / 2, y: size.height / 2)
                drawRings(in: context, distance: reduceMotion ? 5 * Self.gap : clock.distance(at: timeline.date))
                cutOut(in: context)
            }
        }
        .frame(width: Self.reach * 2, height: Self.reach * 2)
        .opacity(isShown ? 1 : 0)
        .onChange(of: isShown, initial: true) { if isShown { clock = RingClock(speed: speed) } }
        .onChange(of: speed) { clock.setSpeed(speed) }
        .accessibilityHidden(true)
    }

    private var speed: CGFloat { isScanning ? 92 : 46 }

    private func drawRings(in context: GraphicsContext, distance: CGFloat) {
        for ring in 0...Int(distance / Self.gap) {
            let travelled = distance - CGFloat(ring) * Self.gap
            let strength = min(1, travelled / 16) * 0.66 * (1 - travelled / 300)
            guard strength > 0 else { continue }
            let r = radius + travelled
            var context = context
            context.opacity = strength
            context.stroke(Path(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2)),
                           with: .linearGradient(Self.gradient, startPoint: CGPoint(x: -0.76 * r, y: 0.84 * r),
                                                 endPoint: CGPoint(x: 0.76 * r, y: -0.84 * r)),
                           lineWidth: 1)
        }
    }

    /// Bright at the logo's ember end, faint at the other.
    private static let gradient = Gradient(stops: [
        .init(color: Color(red: 1, green: 0.722, blue: 0.596), location: 0),
        .init(color: Color(red: 0.941, green: 0.502, blue: 0.541).opacity(0.62), location: 0.45),
        .init(color: Color(red: 0.780, green: 0.604, blue: 0.706).opacity(0.30), location: 1),
    ])

    private func cutOut(in context: GraphicsContext) {
        var context = context
        context.blendMode = .destinationOut
        let clear = Gradient(colors: [.black, .black.opacity(0)])
        let width = Self.reach * 2
        context.fill(Path(CGRect(x: -Self.reach, y: -Self.reach, width: width, height: max(0, top + 120 + Self.reach))),
                     with: .linearGradient(clear, startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: top + 120)))
        context.fill(Path(CGRect(x: -Self.reach, y: bottom - 70, width: width, height: max(0, Self.reach - bottom + 70))),
                     with: .linearGradient(clear, startPoint: CGPoint(x: 0, y: bottom), endPoint: CGPoint(x: 0, y: bottom - 70)))
        guard !words.isEmpty else { return }
        context.translateBy(x: words.midX, y: words.midY)
        context.scaleBy(x: words.width / words.height, y: 1)
        let r = words.height / 2
        context.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2)),
                     with: .radialGradient(clear, center: .zero, startRadius: r * 0.6, endRadius: r))
    }
}

/// How far the rings have come. Another speed goes on from the same place.
private struct RingClock {
    private var start = Date.now
    private var travelled: CGFloat = 0
    private var speed: CGFloat

    init(speed: CGFloat) { self.speed = speed }

    func distance(at date: Date) -> CGFloat {
        travelled + max(0, date.timeIntervalSince(start)) * speed
    }

    mutating func setSpeed(_ speed: CGFloat) {
        let now = Date.now
        travelled = distance(at: now)
        start = now
        self.speed = speed
    }
}
