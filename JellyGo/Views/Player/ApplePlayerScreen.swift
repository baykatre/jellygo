import AVKit
import SwiftUI

/// Apple's own player screen, untouched: its controls, its menus, its subtitles.
struct ApplePlayerScreen: UIViewControllerRepresentable {
    let player: AVPlayer
    let item: JellyfinItem
    let onPictureInPicture: (Bool) -> Void
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = ClosingPlayerViewController()
        controller.delegate = context.coordinator
        controller.onClose = onClose
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.updatesNowPlayingInfoCenter = false // NowPlayingManager does
        if item.isChannel {
            controller.requiresLinearPlayback = true
            controller.speeds = []
        }
        updateUIViewController(controller, context: context)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.onPictureInPicture = onPictureInPicture
        if controller.player !== player { controller.player = player }
        guard let playing = player.currentItem else { return }
        let titles = titles
        if context.coordinator.titled !== playing || context.coordinator.titles != titles {
            context.coordinator.titled = playing
            context.coordinator.titles = titles
            playing.externalMetadata = zip([AVMetadataIdentifier.commonIdentifierTitle, .iTunesMetadataTrackSubTitle], titles).map {
                let entry = AVMutableMetadataItem()
                entry.identifier = $0
                entry.value = $1 as NSString
                entry.extendedLanguageTag = "und" // without a language AVKit ignores it
                return entry
            }
        }
    }

    /// Title and the line that goes with it, if there is one.
    private var titles: [String] {
        if item.isChannel { return [item.name, item.currentProgram?.name].compactMap { $0 } }
        guard item.isEpisode else { return [item.name, item.productionYear.map(String.init)].compactMap { $0 } }
        var number: String?
        if let season = item.parentIndexNumber, let episode = item.indexNumber {
            number = String(localized: "S\(season) \u{00B7} E\(episode)", bundle: AppState.currentBundle)
        }
        guard let series = item.seriesName else { return [item.name, number].compactMap { $0 } }
        return [series, [number, item.name].compactMap { $0 }.joined(separator: " \u{00B7} ")]
    }

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var onPictureInPicture: (Bool) -> Void = { _ in }
        weak var titled: AVPlayerItem?
        var titles: [String] = []

        func playerViewControllerWillStartPictureInPicture(_: AVPlayerViewController) { onPictureInPicture(true) }
        func playerViewController(_: AVPlayerViewController, failedToStartPictureInPictureWithError _: Error) { onPictureInPicture(false) }
        func playerViewControllerDidStopPictureInPicture(_: AVPlayerViewController) { onPictureInPicture(false) }
        func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_: AVPlayerViewController) -> Bool { false }
        func playerViewController(_: AVPlayerViewController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) { done(true) }
    }
}

/// Apple's close button takes the whole cover away at once. Here it closes as our own does, so that a
/// phone turns back before the page below is there again.
class ClosingPlayerViewController: AVPlayerViewController {
    var onClose: () -> Void = {}

    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        // One of its own sheets (the subtitles, the sound) is what goes first.
        guard presentedViewController == nil else { return super.dismiss(animated: flag, completion: completion) }
        onClose()
        completion?()
    }
}
