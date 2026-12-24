//
//  JellyGoApp.swift
//  JellyGo
//
//  Created by Anıl Öztürk on 8.03.2026.
//

import SwiftUI

@main
struct JellyGoApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Default URLCache is a few MB — video streaming traffic shares this cache
        // and evicts cached poster/backdrop images, leaving them blank after playback.
        // Give it much more headroom so image caching survives alongside streaming.
        URLCache.shared = URLCache(memoryCapacity: 50 * 1024 * 1024, diskCapacity: 300 * 1024 * 1024, directory: nil)
        // Clear URLSession cache once on launch to flush any stale 404 responses
        // for images that may have been added to Jellyfin since last run.
        URLCache.shared.removeAllCachedResponses()
        // Asks iOS for its VP9 decoder; players only get it afterwards.
        _ = DeviceDecodeCapabilities.vp9
        // Initialize StoreKit on launch (loads product, refreshes entitlement)
        _ = StoreManager.shared
        // Listens for finished episodes (automatic next-episode download).
        Task { @MainActor in _ = EpisodeLineup.shared }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(appState)
                .environmentObject(DownloadManager.shared)
                .environmentObject(NetworkMonitor.shared)
                .environment(\.locale, appState.currentLocale)
                // The app is dark-only: every page sits on the black ambient background.
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { _, phase in
            // A purchase StoreKit was late to report, or one made on another device in the meantime.
            guard phase == .active, !appState.isPro else { return }
            Task { await StoreManager.shared.refreshEntitlement() }
        }
    }
}

struct SplashScreen: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShown = false

    var body: some View {
        ZStack {
            JGColor.canvas.ignoresSafeArea()
            LogoGlow()
                .opacity(isShown ? 1 : 0)
            LogoMark(size: LogoMark.splashSize)
                .scaleEffect(isShown || reduceMotion ? 1 : 0.8)
                .opacity(isShown ? 1 : 0)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.5)) { isShown = true }
        }
    }
}
