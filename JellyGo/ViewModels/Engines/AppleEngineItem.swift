#if canImport(KSPlayer)
import AVFoundation

/// What `AppleEngine` plays. Every seek and every pick in Apple's menu ends up here, also those of the
/// system: Apple's screen and the picture in picture window send AVPlayer without asking the app.
nonisolated final class AppleEngineItem: AVPlayerItem, @unchecked Sendable {
    /// The film is repackaged on this device.
    nonisolated(unsafe) weak var localRemux: LocalRemux?
    nonisolated(unsafe) var onSeek: (@MainActor () -> Void)?

    // MARK: Apple's menu

    nonisolated(unsafe) private var onPick: (@MainActor (AppleMenu.Pick) -> Void)?
    @MainActor private var audible: AVMediaSelectionGroup?
    @MainActor private var legible: AVMediaSelectionGroup?

    /// Has Apple's screen show the stream's `AppleMenu` in place of its list of sound tracks.
    @MainActor func offerMenu(_ picked: @escaping @MainActor (AppleMenu.Pick) -> Void) {
        onPick = picked
        Task { @MainActor [weak self] in
            guard let asset = self?.asset,
                  let audible = try? await asset.loadMediaSelectionGroup(for: .audible),
                  let scheme = audible.customMediaSelectionScheme else { return }
            let legible = try? await asset.loadMediaSelectionGroup(for: .legible)
#if DEBUG
            for option in legible?.options ?? [] {
                let traits = (option.propertyList() as? [String: Any])?.description.replacingOccurrences(of: "\n", with: " ") ?? "-"
                routeLog("subtitle option \"\(option.displayName)\" language=\(option.extendedLanguageTag ?? "-") machine=\(option.hasMediaCharacteristic(.init(rawValue: "public.machine-generated"))) \(traits)")
            }
#endif
            guard let self else { return }
            self.audible = audible
            self.legible = legible
            preferredCustomMediaSelectionSchemes = [scheme]
        }
    }

    /// What Apple's menu calls.
    override func select(_ setting: AVMediaPresentationSetting, for group: AVMediaSelectionGroup) {
        super.select(setting, for: group)
        guard let onPick, let pick = AppleMenu.pick(setting.mediaCharacteristic.rawValue) else { return }
        Task { @MainActor in
            guard let audible, currentMediaSelection.selectedMediaOption(in: audible)?.hasMediaCharacteristic(setting.mediaCharacteristic) != true
            else { return }
#if DEBUG
            routeLog("picked in Apple's menu: \(pick)")
#endif
            if case .delay = pick, let option = audible.options.first(where: { $0.hasMediaCharacteristic(setting.mediaCharacteristic) }) {
                select(option, in: audible)
            }
            onPick(pick)
            if case .delay = pick, let legible, let subtitle = currentMediaSelection.selectedMediaOption(in: legible) {
                // AVPlayer asks for the lines again, which now come with the delay.
                select(nil, in: legible)
                select(subtitle, in: legible)
            }
        }
    }

    // MARK: Seeking

    /// In a film repackaged here AVPlayer has to be sent to a keyframe, unless it already holds
    /// everything from there up to the wanted picture: then it can go to exactly that one.
    override func seek(to wanted: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime, completionHandler: ((Bool) -> Void)?) {
        if let localRemux {
            let now = currentTime().seconds
            let isLoaded = localRemux.canShow(wanted.seconds, loaded: loadedTimeRanges.map(\.timeRangeValue))
            let time = isLoaded ? wanted.seconds : localRemux.start(for: wanted.seconds, from: now)
#if DEBUG
            let line = String(format: "seek from %.1f to %.1f: going to %.1f", now, wanted.seconds, time)
            Task { @MainActor in routeLog(line) }
#endif
            let tolerance: CMTime = isLoaded ? .zero : .positiveInfinity
            super.seek(to: CMTime(seconds: time, preferredTimescale: 1000), toleranceBefore: tolerance, toleranceAfter: tolerance,
                       completionHandler: completionHandler)
        } else {
            super.seek(to: wanted, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter, completionHandler: completionHandler)
        }
        if let onSeek { Task { @MainActor in onSeek() } }
    }
}
#endif
