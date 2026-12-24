import SwiftUI

/// Single entry point for playback — always uses JellyGoPlayerView.
struct PlayerContainerView: View {
    let item: JellyfinItem
    var localURL: URL? = nil
    var qualityOverride: VideoQuality? = nil
    /// "Play from Beginning" instead of going on from the saved place.
    var fromStart = false
    @EnvironmentObject private var appState: AppState
    @StateObject private var vm = PlayerViewModel()

    var body: some View {
        PlayerStage { close in
            JellyGoPlayerView(item: item, localURL: localURL, qualityOverride: qualityOverride, fromStart: fromStart,
                              vm: vm, onClose: close)
                .environmentObject(appState)
        }
    }

    /// Requests a device orientation change on compact phones (iPad and unfolded iPhone Duo
    /// respect user orientation, multitasking, and fold postures).
    static func rotate(to orientation: UIInterfaceOrientation) {
        guard !AppDelegate.allowsFreeRotation() else { return }
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return }
        let mask: UIInterfaceOrientationMask = orientation == .portrait ? .portrait : .landscapeRight
        notifyOrientationChange(in: windowScene)
        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }

    /// Re-evaluates supported orientations ONLY when a foldable device (iPhone Duo) actually
    /// switches between its folded outer display (`minSide < 600`) and unfolded inner display
    /// (`minSide >= 600`), including mid-playback.
    static func syncOrientationSupport(isPlayerActive: Bool, isUnfolded: Bool) {
        guard !AppDelegate.isPad else { return }
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return }

        if isUnfolded {
            // Release any prior portrait/landscape geometry pin from the folded outer display
            // so the unfolded inner display follows the physical posture freely without flipping.
            notifyOrientationChange(in: windowScene)
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .allButUpsideDown)) { _ in }
        } else if isPlayerActive {
            // Folded onto compact outer display while playing video → allow both landscape sides
            // (never hardcode .landscapeRight, which flips .landscapeLeft 180° upside down).
            AppDelegate.orientationLock = .landscape
            notifyOrientationChange(in: windowScene)
            let current = windowScene.effectiveGeometry.interfaceOrientation
            if !current.isLandscape {
                windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
            }
        } else {
            // Folded onto compact outer display while browsing → restore portrait browsing.
            AppDelegate.orientationLock = .portrait
            notifyOrientationChange(in: windowScene)
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        }
    }

    /// Walks the full view controller presentation chain (including `fullScreenCover` player)
    /// so UIKit immediately re-queries `supportedInterfaceOrientations`.
    private static func notifyOrientationChange(in windowScene: UIWindowScene) {
        var vc = windowScene.keyWindow?.rootViewController
        while let current = vc {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            vc = current.presentedViewController
        }
    }
}
