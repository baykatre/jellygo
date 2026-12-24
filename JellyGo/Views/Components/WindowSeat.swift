import SwiftUI

/// A window seat with a film playing on the tray: what downloads are for. Offline the shade is down
/// and the phone has nothing to play.
struct WindowSeat: View {
    var isOffline = false

    private static let size = CGSize(width: 184, height: 134)
    private static let edge = Color(red: 0.36, green: 0.34, blue: 0.40)

    var body: some View {
        Canvas { context, _ in
            drawWindow(in: context)
            context.fill(Path(roundedRect: CGRect(x: 1, y: 129, width: 182, height: 4), cornerRadius: 2),
                         with: .color(Color(red: 0.23, green: 0.21, blue: 0.255)))
            drawPhone(in: context)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .accessibilityHidden(true)
    }

    // MARK: - Window

    private func drawWindow(in context: GraphicsContext) {
        let frame = Path(roundedRect: CGRect(x: 24, y: 1, width: 84, height: 112), cornerRadius: 38, style: .continuous)
        context.fill(frame, with: .color(Color(red: 0.114, green: 0.102, blue: 0.129)))
        context.stroke(frame, with: .color(Self.edge.opacity(0.85)), lineWidth: 2)

        let pane = CGRect(x: 34, y: 11, width: 64, height: 92)
        let glass = Path(roundedRect: pane, cornerRadius: 28, style: .continuous)
        var inside = context
        inside.clip(to: glass)
        drawSky(in: inside, pane: pane)
        drawShade(in: inside, pane: pane, down: isOffline ? 58 : 16)
        context.stroke(glass, with: .color(.black.opacity(0.5)), lineWidth: 1.5)
    }

    private static let dusk = Gradient(stops: [
        .init(color: Color(red: 0.051, green: 0.043, blue: 0.086), location: 0),
        .init(color: Color(red: 0.165, green: 0.094, blue: 0.188), location: 0.42),
        .init(color: Color(red: 0.420, green: 0.184, blue: 0.259), location: 0.66),
        .init(color: Color(red: 0.722, green: 0.353, blue: 0.271), location: 0.79),
    ])

    private static let stars: [(x: CGFloat, y: CGFloat, r: CGFloat, light: Double)] = [
        (52, 39, 0.9, 0.8), (77, 35, 0.7, 0.6), (66, 48, 0.6, 0.5), (87, 51, 0.8, 0.6),
    ]

    private func drawSky(in context: GraphicsContext, pane: CGRect) {
        context.fill(Path(pane), with: .linearGradient(Self.dusk, startPoint: CGPoint(x: 0, y: pane.minY),
                                                       endPoint: CGPoint(x: 0, y: pane.maxY)))
        for star in Self.stars {
            context.fill(Path(ellipseIn: CGRect(x: star.x - star.r, y: star.y - star.r, width: star.r * 2, height: star.r * 2)),
                         with: .color(.white.opacity(star.light)))
        }
        let clouds = Path { path in
            path.move(to: CGPoint(x: 34, y: 87))
            path.addCurve(to: CGPoint(x: 56, y: 83), control1: CGPoint(x: 44, y: 82), control2: CGPoint(x: 50, y: 85))
            path.addCurve(to: CGPoint(x: 76, y: 83), control1: CGPoint(x: 62, y: 81), control2: CGPoint(x: 70, y: 80))
            path.addCurve(to: CGPoint(x: 98, y: 81), control1: CGPoint(x: 82, y: 86), control2: CGPoint(x: 90, y: 83))
            path.addLine(to: CGPoint(x: 98, y: 104))
            path.addLine(to: CGPoint(x: 34, y: 104))
            path.closeSubpath()
        }
        context.fill(clouds, with: .color(Color(red: 0.090, green: 0.059, blue: 0.106)))
        let wing = Path { path in
            path.addLines([CGPoint(x: 98, y: 72), CGPoint(x: 59, y: 85), CGPoint(x: 62, y: 89), CGPoint(x: 98, y: 83)])
            path.closeSubpath()
        }
        context.fill(wing, with: .color(Color(red: 0.047, green: 0.035, blue: 0.055)))
    }

    private func drawShade(in context: GraphicsContext, pane: CGRect, down: CGFloat) {
        context.fill(Path(CGRect(x: pane.minX, y: pane.minY, width: pane.width, height: down)),
                     with: .linearGradient(Gradient(colors: [Color(red: 0.20, green: 0.18, blue: 0.22),
                                                             Color(red: 0.25, green: 0.23, blue: 0.275)]),
                                           startPoint: CGPoint(x: 0, y: pane.minY), endPoint: CGPoint(x: 0, y: pane.minY + down)))
        context.fill(Path(CGRect(x: pane.minX, y: pane.minY + down, width: pane.width, height: 2)), with: .color(Self.edge))
        context.fill(Path(roundedRect: CGRect(x: pane.midX - 8, y: pane.minY + down - 6, width: 16, height: 3), cornerRadius: 1.5),
                     with: .color(.white.opacity(0.24)))
    }

    // MARK: - Phone

    private func drawPhone(in context: GraphicsContext) {
        let body = CGRect(x: 93, y: 87, width: 76, height: 41)
        context.fill(Path(roundedRect: body, cornerRadius: 8, style: .continuous),
                     with: .color(Color(red: 0.086, green: 0.078, blue: 0.102)))
        context.stroke(Path(roundedRect: body, cornerRadius: 8, style: .continuous), with: .color(Self.edge), lineWidth: 2)

        let screen = Path(roundedRect: body.insetBy(dx: 5, dy: 4), cornerRadius: 4.5, style: .continuous)
        if isOffline {
            context.fill(screen, with: .color(Color(red: 0.047, green: 0.039, blue: 0.063)))
            context.draw(Text(Image(systemName: "wifi.slash")).font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.62)), at: CGPoint(x: body.midX, y: body.midY))
            return
        }
        context.fill(screen, with: .linearGradient(
            Gradient(colors: [Color(red: 0.478, green: 0.200, blue: 0.275), Color(red: 0.145, green: 0.075, blue: 0.125)]),
            startPoint: CGPoint(x: body.minX, y: body.minY), endPoint: CGPoint(x: body.maxX, y: body.maxY)))
        let play = Path { path in
            path.addLines([CGPoint(x: 127, y: 100), CGPoint(x: 127, y: 113), CGPoint(x: 138, y: 106.5)])
            path.closeSubpath()
        }
        context.fill(play, with: .color(.white.opacity(0.92)))
        context.stroke(play, with: .color(.white.opacity(0.92)), style: StrokeStyle(lineWidth: 1, lineJoin: .round))
        let line = CGRect(x: 104, y: 118, width: 54, height: 1.8)
        context.fill(Path(roundedRect: line, cornerRadius: 0.9), with: .color(.white.opacity(0.25)))
        context.fill(Path(roundedRect: CGRect(x: 104, y: 118, width: 22, height: 1.8), cornerRadius: 0.9),
                     with: .color(Color(red: 0.788, green: 0.192, blue: 0.282)))
    }
}

#Preview {
    VStack(spacing: 40) {
        WindowSeat()
        WindowSeat(isOffline: true)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(white: 0.13))
}
