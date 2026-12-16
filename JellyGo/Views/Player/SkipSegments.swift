import SwiftUI

// MARK: - Server Data

struct MediaSegmentsResponse: Decodable {
    let items: [MediaSegmentDTO]?
    enum CodingKeys: String, CodingKey { case items = "Items" }
}

struct MediaSegmentDTO: Decodable {
    let type: String?
    let startTicks: Int64
    let endTicks: Int64

    enum CodingKeys: String, CodingKey {
        case type = "Type", startTicks = "StartTicks", endTicks = "EndTicks"
    }
}

// MARK: - Segments

/// A part of an episode the viewer may want to pass over.
struct SkipSegment: Equatable {
    enum Kind { case intro, recap, preview, credits }
    let kind: Kind
    let start: Double
    /// Nil: runs to the end of the file.
    let end: Double?

    func contains(_ seconds: Double, total: Double) -> Bool {
        seconds >= start && seconds < (end ?? total)
    }

    /// The words on the button that jumps past it.
    var skipTitle: String {
        switch kind {
        case .intro: String(localized: "Skip Intro", bundle: AppState.currentBundle)
        case .recap: String(localized: "Skip Recap", bundle: AppState.currentBundle)
        case .preview: String(localized: "Skip Preview", bundle: AppState.currentBundle)
        case .credits: String(localized: "Skip Credits", bundle: AppState.currentBundle)
        }
    }
}

/// Where the intro, recap and credits of the playing episode are. The server's own marks come
/// first; without them, chapters named like those parts stand in.
@Observable
final class SkipSegments {
    private(set) var segments: [SkipSegment] = []

    /// An intro longer than this is not a chapter worth skipping as one.
    private static let longestIntro: Double = 300

    func load(itemId: String, appState: AppState) async {
        segments = []
        guard !appState.serverURL.isEmpty, !appState.token.isEmpty else { return }
        let marked = (try? await JellyfinAPI.shared.getMediaSegments(
            serverURL: appState.serverURL, itemId: itemId, token: appState.token)) ?? []
        guard !Task.isCancelled else { return }
        var found = marked.compactMap(Self.segment(from:))
        if found.isEmpty,
           let info = try? await JellyfinAPI.shared.getScrubbingPreviews(
               serverURL: appState.serverURL, itemId: itemId, userId: appState.userId, token: appState.token) {
            guard !Task.isCancelled else { return }
            found = Self.segments(fromChapters: info.chapters ?? [])
        }
        segments = found.sorted { $0.start < $1.start }
    }

    func reset() { segments = [] }

    /// The part playing at `seconds` that has a skip button (everything but the credits).
    func skippable(at seconds: Double, total: Double) -> SkipSegment? {
        segments.first { $0.kind != .credits && $0.contains(seconds, total: total) && ($0.end ?? total) - seconds > 1 }
    }

    /// Where the credits begin, when they are marked.
    var creditsStart: Double? { segments.first { $0.kind == .credits }?.start }

    /// Parts on the bar, as fractions of the film.
    func marks(total: Double) -> [ClosedRange<Double>] {
        guard total > 0 else { return [] }
        return segments.compactMap { s in
            let lo = max(0, min(1, s.start / total)), hi = max(0, min(1, (s.end ?? total) / total))
            return hi > lo ? lo...hi : nil
        }
    }

    private static func segment(from dto: MediaSegmentDTO) -> SkipSegment? {
        let kind: SkipSegment.Kind
        switch dto.type?.lowercased() {
        case "intro": kind = .intro
        case "recap": kind = .recap
        case "preview": kind = .preview
        case "outro": kind = .credits
        default: return nil
        }
        let start = Double(dto.startTicks) / 10_000_000, end = Double(dto.endTicks) / 10_000_000
        guard end > start + 1 else { return nil }
        return SkipSegment(kind: kind, start: start, end: end)
    }

    private static func segments(fromChapters chapters: [ScrubbingChapter]) -> [SkipSegment] {
        let sorted = chapters.sorted { $0.startPositionTicks < $1.startPositionTicks }
        var result: [SkipSegment] = []
        for (i, chapter) in sorted.enumerated() {
            guard let kind = kind(ofChapter: chapter.name) else { continue }
            let start = Double(chapter.startPositionTicks) / 10_000_000
            let end = i + 1 < sorted.count ? Double(sorted[i + 1].startPositionTicks) / 10_000_000 : nil
            if let end, end <= start + 1 { continue }
            if kind != .credits, (end ?? .infinity) - start > longestIntro { continue }
            result.append(SkipSegment(kind: kind, start: start, end: end))
        }
        return result
    }

    private static func kind(ofChapter name: String?) -> SkipSegment.Kind? {
        guard let name = name?.trimmingCharacters(in: .whitespaces).lowercased(), !name.isEmpty else { return nil }
        if ["op", "intro", "opening", "opening credits", "opening theme", "theme song"].contains(name)
            || name.hasPrefix("intro") || name.hasPrefix("opening") { return .intro }
        if name == "recap" || name.hasPrefix("recap") || name.hasPrefix("previously") { return .recap }
        if ["ed", "outro", "ending", "credits", "end credits", "closing credits", "ending credits", "ending theme"].contains(name)
            || name.hasPrefix("end credits") || name.hasPrefix("credits") { return .credits }
        if name == "preview" || name.hasPrefix("next episode") || name.hasPrefix("next time") { return .preview }
        return nil
    }
}
