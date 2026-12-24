import SwiftUI

/// A black stage around the full-screen player. The page fades to black, the screen turns to landscape
/// while there is nothing else to be seen, and the film fades in; the same way back. Turning first made
/// the page lay itself out sideways in front of the viewer. The film is already loading meanwhile.
/// An open foldable stays as it is held, and the player just comes up.
struct PlayerStage<Content: View>: View {
    /// Gets the action that closes the player.
    @ViewBuilder let content: (_ close: @escaping () -> Void) -> Content

    @Environment(\.dismiss) private var dismiss
    @State private var turns = playerTurnsScreen
    @State private var isDark = !playerTurnsScreen
    @State private var isLit = false
    @State private var isClosing = false
    @State private var turner = Turner()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .opacity(isDark ? 1 : 0)
            content(close)
                .opacity(isLit ? 1 : 0)
        }
        .background { TurnObserver(turner: turner, onAppear: open).accessibilityHidden(true) }
        .presentationBackground(turns ? AnyShapeStyle(.clear) : AnyShapeStyle(.black))
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        // However it went away: an iPad turns freely again.
        .onDisappear { AppDelegate.padOrientations = .all }
    }

    private func open() {
        guard !isLit, !isClosing else { return }
        Task {
            if turns {
                withAnimation(.easeOut(duration: 0.2)) { isDark = true }
                try? await Task.sleep(for: .milliseconds(200))
                await turner.turnToLandscape()
            }
            guard !isClosing else { return }
            withAnimation(.easeOut(duration: 0.2)) { isLit = true }
        }
    }

    private func close() {
        guard !isClosing else { return }
        isClosing = true
        guard playerTurnsScreen else { return dismiss() }
        withAnimation(.easeIn(duration: 0.15)) { isLit = false; isDark = true }
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            await turner.turnBack()
            withAnimation(.easeOut(duration: 0.25)) { isDark = false }
            try? await Task.sleep(for: .milliseconds(250))
            withoutAnimation { dismiss() }
        }
    }
}

/// A phone and an iPad turn to landscape for the player; an open foldable does not.
@MainActor
private var playerTurnsScreen: Bool { AppDelegate.isPad || !AppDelegate.allowsFreeRotation() }

/// Shows the player: `change` sets what its cover hangs on. Where the screen turns, the stage does the fading.
@MainActor
func openPlayer(_ change: () -> Void) {
    if playerTurnsScreen { withoutAnimation(change) } else { change() }
}

private func withoutAnimation(_ change: () -> Void) {
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction, change)
}

/// Turns the screen and says when it has turned.
@MainActor
private final class Turner {
    weak var controller: UIViewController?
    private var waiting: CheckedContinuation<Void, Never>?
    /// How an iPad was held before the player.
    private var before: UIInterfaceOrientation?

    private var scene: UIWindowScene? { controller?.view.window?.windowScene }

    /// An iPad window beside others stays upright: turned, the film would lie on its side in it.
    private var fillsScreen: Bool {
        guard let window = scene?.keyWindow?.bounds.size else { return false }
        // Not the scene's own screen: that one claims to be as large as the window.
        let screen = UIScreen.main.bounds.size
        return abs(min(window.width, window.height) - min(screen.width, screen.height)) < 2
            && abs(max(window.width, window.height) - max(screen.width, screen.height)) < 2
    }

    func turnToLandscape() async {
        before = scene?.effectiveGeometry.interfaceOrientation
        if AppDelegate.isPad, !fillsScreen { return }
        if AppDelegate.isPad { AppDelegate.padOrientations = .landscape } else { AppDelegate.orientationLock = .landscape }
        await turn(to: AppDelegate.isPad ? .landscape : .landscapeRight)
    }

    func turnBack() async {
        guard AppDelegate.isPad else {
            AppDelegate.orientationLock = .portrait
            return await turn(to: .portrait)
        }
        AppDelegate.padOrientations = .all
        // Turned by hand meanwhile: it stays as it is held now.
        guard let before, before.isPortrait, !UIDevice.current.orientation.isLandscape else { return }
        await turn(to: before == .portraitUpsideDown ? .portraitUpsideDown : .portrait)
    }

    private func turn(to orientations: UIInterfaceOrientationMask) async {
        guard let scene, scene.effectiveGeometry.interfaceOrientation.isLandscape
                != !orientations.isDisjoint(with: .landscape) else { return }
        // Never wait for ever.
        let limit = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { finish() }
        }
        await withCheckedContinuation { continuation in
            waiting = continuation
            updateSupportedOrientations()
            // Refused: the film plays as the screen is held.
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { _ in
                Task { @MainActor in self.finish() }
            }
        }
        limit.cancel()
    }

    private func updateSupportedOrientations() {
        var presented = scene?.keyWindow?.rootViewController
        while let current = presented {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            presented = current.presentedViewController
        }
    }

    /// The iPad window was made smaller while the film plays.
    func windowChanged() {
        guard AppDelegate.isPad, AppDelegate.padOrientations != .all, !fillsScreen else { return }
        AppDelegate.padOrientations = .all
        updateSupportedOrientations()
    }

    func finish() {
        waiting?.resume()
        waiting = nil
    }
}

private struct TurnObserver: UIViewControllerRepresentable {
    let turner: Turner
    let onAppear: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.turner = turner
        controller.onAppear = onAppear
        turner.controller = controller
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        weak var turner: Turner?
        var onAppear: () -> Void = {}

        /// Once the player has come all the way up.
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            onAppear()
        }

        override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(alongsideTransition: nil) { [weak turner] _ in
                turner?.finish()
                turner?.windowChanged()
            }
        }
    }
}
