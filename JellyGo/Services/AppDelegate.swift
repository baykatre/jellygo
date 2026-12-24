import UIKit
import AVFoundation
import MobileVLCKit

class AppDelegate: NSObject, UIApplicationDelegate {
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    static var orientationLock: UIInterfaceOrientationMask = UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait

    /// What an iPad may turn to: everything, but only landscape while the full-screen player is there.
    static var padOrientations: UIInterfaceOrientationMask = .all

    /// True on iPad or on foldable devices (iPhone Duo) when unfolded onto the large inner
    /// display (`min(width, height) >= 600pt`, which is `669pt` on Duo inner vs `466pt` on Duo
    /// outer and `<= 440pt` on standard iPhones). Because it uses the short dimension, it is
    /// invariant to portrait/landscape rotation and only changes when physically folding/unfolding.
    @MainActor
    static func allowsFreeRotation(for window: UIWindow? = nil) -> Bool {
        if isPad { return true }
        let resolved = window ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.keyWindow
        guard let size = resolved?.bounds.size else { return false }
        return min(size.width, size.height) >= 600
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Configure audio session for background playback
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("AVAudioSession setup failed: \(error)")
        }

        // Pre-warm the selected player engine on a background thread
        let enginePref = AppState.storedEngine
        DispatchQueue.global(qos: .utility).async {
            // KSPlayer initializes lazily; no pre-warm needed
            if enginePref == .vlc { let _ = VLCMediaPlayer() }
        }
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        if Self.isPad { return Self.padOrientations }
        if Self.allowsFreeRotation(for: window) { return .allButUpsideDown }
        return AppDelegate.orientationLock
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        DownloadManager.shared.backgroundCompletionHandler = completionHandler
    }
}
