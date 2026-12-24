#if canImport(KSPlayer)
import AVFoundation
import MediaAccessibility

/// What `AppleEngine` plays. Every seek and every pick in Apple's menu ends up here, also those of the
/// system: Apple's screen and the picture in picture window send AVPlayer without asking the app.
nonisolated final class AppleEngineItem: AVPlayerItem, @unchecked Sendable {
    /// The film is repackaged on this device.
    nonisolated(unsafe) weak var localRemux: LocalRemux?
    nonisolated(unsafe) var onSeek: (@MainActor () -> Void)?

    // MARK: Apple's menu

    /// Apple's menu was used to turn a subtitle on or off.
    nonisolated(unsafe) private(set) var pickedSubtitle = false
    /// The subtitle the app or the user chose; its option is nil for none. Without one iOS chooses.
    nonisolated(unsafe) private var chosenSubtitle: (option: AVMediaSelectionOption?, group: AVMediaSelectionGroup)?
    /// iOS's setting for subtitles in all apps, before the film changed it and since.
    nonisolated(unsafe) private var captions: (before: MACaptionAppearanceDisplayType, now: MACaptionAppearanceDisplayType)?
    nonisolated(unsafe) private var matchesCaptions = false

    private var showsLines: Bool {
        chosenSubtitle?.option.map { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) } ?? false
    }

    override func select(_ option: AVMediaSelectionOption?, in group: AVMediaSelectionGroup) {
        super.select(option, in: group)
        guard group.options.first?.mediaType != .audio else { return }
        chosenSubtitle = (option, group)
        pickedSubtitle = true
        matchesCaptions = true
    }

    /// Without counting as picked.
    func start(with subtitle: AVMediaSelectionOption?, in group: AVMediaSelectionGroup) {
        chosenSubtitle = (subtitle, group)
        matchCaptions()
        super.select(subtitle, in: group)
    }

    /// Apple's screen calls this for the subtitles when the film is ready, which must not undo what was chosen, and for
    /// "Off" in its menu, after changing iOS's setting.
    override func selectMediaOptionAutomatically(in group: AVMediaSelectionGroup) {
        guard let chosenSubtitle, chosenSubtitle.group == group else { return super.selectMediaOptionAutomatically(in: group) }
        if matchesCaptions, showsLines, MACaptionAppearanceGetDisplayType(.user) != .alwaysOn {
            super.selectMediaOptionAutomatically(in: group)
            self.chosenSubtitle = (currentMediaSelection.selectedMediaOption(in: group), group)
            pickedSubtitle = true
        } else {
            super.select(chosenSubtitle.option, in: group)
        }
    }

    /// Apple's menu ticks "On" or "Off" by iOS's setting, whatever the film shows, and the ticked one does nothing.
    /// So the setting goes along with the film for as long as that is open.
    func matchCaptions() {
        matchesCaptions = chosenSubtitle != nil
        let now = MACaptionAppearanceGetDisplayType(.user)
        guard matchesCaptions, !pickedSubtitle, showsLines != (now == .alwaysOn) else { return }
        let wanted: MACaptionAppearanceDisplayType = showsLines ? .alwaysOn : .automatic
        captions = (captions?.before ?? now, wanted)
        MACaptionAppearanceSetDisplayType(.user, wanted)
    }

    /// What was picked in the menu stays: iOS keeps that for all apps.
    func restoreCaptions() {
        matchesCaptions = false
        if let captions, !pickedSubtitle, MACaptionAppearanceGetDisplayType(.user) == captions.now {
            MACaptionAppearanceSetDisplayType(.user, captions.before)
        }
        captions = nil
    }

    /// AVPlayer asks for the lines again.
    private func reloadLines(of subtitle: AVMediaSelectionOption, in group: AVMediaSelectionGroup) {
        super.select(nil, in: group)
        super.select(subtitle, in: group)
    }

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
                reloadLines(of: subtitle, in: legible) // they now come with the delay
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
