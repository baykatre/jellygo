import UIKit
import AVFoundation
import MobileVLCKit

class AppDelegate: NSObject, UIApplicationDelegate {
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    static var orientationLock: UIInterfaceOrientationMask = UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait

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
        let enginePref = PlayerEngine(rawValue: UserDefaults.standard.string(forKey: "jellygo.playerEngine") ?? "") ?? .vlc
        DispatchQueue.global(qos: .utility).async {
            switch enginePref {
            case .vlc:
                let _ = VLCMediaPlayer()
            case .ksplayer:
                // KSPlayer initializes lazily; no pre-warm needed
                break
            }
        }
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        if Self.isPad { return .all }
        if Self.allowsFreeRotation(for: window) { return .allButUpsideDown }
        return AppDelegate.orientationLock
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        DownloadManager.shared.backgroundCompletionHandler = completionHandler
    }
}
