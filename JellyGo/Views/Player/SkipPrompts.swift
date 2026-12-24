import SwiftUI

/// The "Skip Intro" button and the next-episode card, in the bottom corner of the player.
/// Redraws with the playback position on its own, so the player screen around it does not.
struct SkipPromptLayer: View {
    @ObservedObject var live: PlayerLiveState
    let segments: SkipSegments
    let seconds: () -> Double
    let total: Double
    let isPlaying: Bool
    /// The controls are on screen: the button shows for the whole part, and stands above them.
    let controlsShown: Bool
    let next: JellyfinItem?
    let nextDismissed: Bool
    /// Off when the sleep timer ends with this episode, or when one in between may be missing on the
    /// device: the card then waits for a tap.
    let startsNext: Bool
    let serverURL: String
    let onSkip: (Double) -> Void
    let onPlayNext: () -> Void
    let onWatchCredits: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Without marked credits the card comes this long before the end.
    private static let unmarkedCreditsLead: Double = 30
    /// Without the controls, the skip button stays this long after its part begins.
    private static let buttonLinger: Double = 10

    private enum Prompt: Equatable {
        case skip(SkipSegment)
        case next
    }

    private var prompt: Prompt? {
        guard total > 0 else { return nil }
        let t = seconds()
        if next != nil, !nextDismissed, total > 120 {
            let creditsAt = segments.creditsStart ?? (total - Self.unmarkedCreditsLead)
            if t >= creditsAt { return .next }
        }
        if let part = segments.skippable(at: t, total: total),
           controlsShown || t - part.start < Self.buttonLinger {
            return .skip(part)
        }
        return nil
    }

    var body: some View {
        let prompt = prompt
        ZStack(alignment: .bottomTrailing) {
            switch prompt {
            case .skip(let part):
                SkipButton(title: part.skipTitle) { onSkip(part.end ?? total) }
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottomTrailing)))
            case .next:
                if let next {
                    NextEpisodeCard(episode: next, serverURL: serverURL,
                                    startsAlone: startsNext,
                                    running: startsNext && (isPlaying || seconds() >= total - 1.5),
                                    onPlay: onPlayNext, onWatchCredits: onWatchCredits)
                        .id(next.id)
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                }
            case nil:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .animation(.spring(duration: 0.4, bounce: 0.15), value: prompt)
    }
}

// MARK: - Skip Button

private struct SkipButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "forward.fill").scaledFont(15, weight: .semibold, upTo: 21)
                Text(title).scaledFont(15, weight: .bold, upTo: 21)
            }
            .foregroundStyle(Color(red: 0.03, green: 0.03, blue: 0.04))
            .padding(.horizontal, 20)
            .frame(height: 44)
            .background(.white, in: Capsule())
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}

// MARK: - Next Episode Card

private struct NextEpisodeCard: View {
    let episode: JellyfinItem
    let serverURL: String
    /// Else it waits for a tap, without a countdown.
    let startsAlone: Bool
    /// Counts down only while the film plays (or has ended).
    let running: Bool
    let onPlay: () -> Void
    let onWatchCredits: () -> Void

    private static let countdown: Double = 8
    /// Seconds counted down before the current run (the film may pause in between).
    @State private var spent: Double = 0
    /// When the current run began; nil while paused.
    @State private var runStart: Date?

    private func elapsed(at now: Date) -> Double {
        min(Self.countdown, spent + (runStart.map { now.timeIntervalSince($0) } ?? 0))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                thumbnail
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Next Episode", bundle: AppState.currentBundle))
                        .scaledFont(12, weight: .bold, upTo: 16)
                        .tracking(0.6)
                        .textCase(.uppercase)
                        .foregroundStyle(JGColor.brandText)
                    Text(title)
                        .scaledFont(16, weight: .bold, upTo: 23)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let mins = episode.runtimeMinutes, mins > 0 {
                        Text(String(format: AppState.currentBundle.localizedString(forKey: "%lld min", value: nil, table: nil), Int64(mins)))
                            .scaledFont(13, upTo: 18)
                            .foregroundStyle(.white.opacity(0.68))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button(action: onPlay) {
                    // Redrawn every frame of the screen while counting, so the fill flows.
                    TimelineView(.animation(paused: runStart == nil)) { context in
                        let done = elapsed(at: context.date)
                        HStack(spacing: 8) {
                            Image(systemName: "play.fill").scaledFont(14, upTo: 19)
                            Text(startsAlone
                                 ? String(format: AppState.currentBundle.localizedString(forKey: "Play · %lld s", value: nil, table: nil),
                                          Int64(max(1, (Self.countdown - done).rounded(.up))))
                                 : String(localized: "Play", bundle: AppState.currentBundle))
                                .scaledFont(15, weight: .bold, upTo: 20)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .foregroundStyle(Color(red: 0.03, green: 0.03, blue: 0.04))
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(alignment: .leading) {
                            GeometryReader { g in
                                JGColor.brand.opacity(0.18)
                                    .frame(width: g.size.width * done / Self.countdown)
                            }
                        }
                    }
                    .background(.white)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onWatchCredits) {
                    Text(String(localized: "Watch Credits", bundle: AppState.currentBundle))
                        .scaledFont(15, weight: .semibold, upTo: 20)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.clear.interactive(), in: .capsule)
            }
        }
        .padding(14)
        .frame(maxWidth: 340)
        .glassEffect(.regular.tint(Color.black.opacity(0.3)), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .task(id: running) {
            guard running else { return }
            runStart = .now
            do {
                try await Task.sleep(for: .seconds(max(0, Self.countdown - spent)))
            } catch {
                // Paused: keep what was counted, go on from there.
                spent = elapsed(at: .now)
                runStart = nil
                return
            }
            onPlay()
        }
    }

    private var title: String {
        let tag = EpisodeLabel.tag(season: episode.parentIndexNumber, episode: episode.indexNumber)
        return tag.isEmpty ? episode.name : "\(tag) \u{00B7} \(episode.name)"
    }

    private var thumbnail: some View {
        FallbackAsyncImage(
            primaryURL: DownloadManager.localPosterURL(itemId: episode.id)
                ?? JellyfinAPI.shared.imageURL(serverURL: serverURL, itemId: episode.id, maxWidth: 400),
            fallbackURL: episode.seriesId.flatMap {
                DownloadManager.localBackdropURL(itemId: $0)
                    ?? JellyfinAPI.shared.backdropURL(serverURL: serverURL, itemId: $0, maxWidth: 400)
            },
            placeholder: Color(red: 0.10, green: 0.09, blue: 0.11)
        )
        .aspectRatio(contentMode: .fill)
        .frame(width: 128, height: 72)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
