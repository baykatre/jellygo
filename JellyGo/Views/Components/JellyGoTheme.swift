import SwiftUI

/// The app's single colour palette. Every screen takes its colours from here so the bordo,
/// the status colours and the background black stay the same tone everywhere.
nonisolated enum JGColor {
    // MARK: Brand (bordo)
    /// Accent: buttons, selected states, icon badges, live dot, favourite heart.
    static let brand = Color(red: 0.769, green: 0.165, blue: 0.251)      // #C42A40
    /// Darker end of brand gradients.
    /// The brand colour for words on a dark page: #C42A40 is too dark for small text there.
    static let brandText = Color(red: 0.941, green: 0.337, blue: 0.420)  // #F0566B
    static let brandDeep = Color(red: 0.549, green: 0.078, blue: 0.157)  // #8C1428
    /// Very dark bordo used as a tint inside backgrounds.
    static let brandShade = Color(red: 0.227, green: 0.039, blue: 0.078) // #3A0A14

    static let brandGradient = LinearGradient(colors: [brand, brandDeep],
                                              startPoint: .topLeading, endPoint: .bottomTrailing)

    // MARK: Status (muted; small marks only)
    static let success = Color(red: 0.373, green: 0.749, blue: 0.541)    // watched, direct play
    static let warning = Color(red: 0.851, green: 0.627, blue: 0.314)    // transcoding, buffering
    static let info = Color(red: 0.420, green: 0.659, blue: 0.949)       // direct stream (video copied)
    static let danger = Color(red: 0.898, green: 0.282, blue: 0.302)     // delete, errors

    // MARK: Pro
    static let goldTop = Color(red: 0.949, green: 0.769, blue: 0.420)
    static let goldBottom = Color(red: 0.851, green: 0.557, blue: 0.227)
    static let goldGradient = LinearGradient(colors: [goldTop, goldBottom],
                                             startPoint: .topLeading, endPoint: .bottomTrailing)

    // MARK: Neutrals
    /// The one background black for every page, sheet and overlay.
    static let canvas = Color(red: 0.031, green: 0.027, blue: 0.039)     // #08070A
    /// Bottom sheets: one step above the page black, so a sheet reads as a raised card.
    static let sheet = Color(red: 0.090, green: 0.082, blue: 0.106)      // #17151B
    /// Image placeholders and empty surfaces.
    static let placeholder = Color(red: 0.102, green: 0.094, blue: 0.114) // #1A181D
}

// MARK: - Fonts

/// An exact size that follows the text size set on the phone, up to `limit` where there is no more room.
private struct ScaledFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight
    private let design: Font.Design
    private let limit: CGFloat

    init(size: CGFloat, weight: Font.Weight, design: Font.Design, limit: CGFloat) {
        // Grows like the text style nearest to it.
        let style: Font.TextStyle = switch size {
        case ..<12: .caption2
        case ..<13: .caption
        case ..<14: .footnote
        case ..<16: .subheadline
        case ..<19: .body
        case ..<28: .title2
        default: .title
        }
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
        self.design = design
        self.limit = limit
    }

    func body(content: Content) -> some View {
        content.font(.system(size: min(size, limit), weight: weight, design: design))
    }
}

extension View {
    /// For words; symbols in round buttons of a fixed size keep `.font(.system(size:))`.
    func scaledFont(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default,
                    upTo limit: CGFloat) -> some View {
        modifier(ScaledFont(size: size, weight: weight, design: design, limit: limit))
    }
}

/// A name on a card or in a row: one line, two with very large text, where one holds only a few letters.
private struct NameLines: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let reservesSpace: Bool

    func body(content: Content) -> some View {
        content.lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1, reservesSpace: reservesSpace)
    }
}

extension View {
    /// `reservesSpace` for cards side by side: what is below the names stays on one line.
    func nameLines(reservesSpace: Bool = true) -> some View {
        modifier(NameLines(reservesSpace: reservesSpace))
    }
}
