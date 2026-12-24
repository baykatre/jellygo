import SwiftUI

/// The splash screen and, under it, the app. It goes once the page under it can be looked at: with its
/// content and the first picture in place, not as a skeleton that fills up afterwards.
struct RootView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var networkMonitor: NetworkMonitor
    @State private var showSplash = true
    @State private var start = Date.now

    /// Long enough to be seen, and no longer than a person waits for a server that is slow to answer.
    private static let shortest = 0.9
    private static let longest = 3.5

    private var isPageReady: Bool {
        !appState.isAuthenticated || appState.isHomeReady || appState.serverUnreachable
            || appState.manualOffline || !networkMonitor.isConnected
    }

    var body: some View {
        ZStack {
            ContentView()
                .environment(\.isSplashOver, !showSplash)

            if showSplash {
                SplashScreen()
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .task(id: isPageReady) {
            guard showSplash else { return }
            let end = start.addingTimeInterval(isPageReady ? Self.shortest : Self.longest)
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            // The entry screen starts as the splash screen's own picture and goes on from there;
            // fading between the two would show the logo twice.
            withAnimation(appState.isAuthenticated ? .easeOut(duration: 0.4) : nil) { showSplash = false }
        }
    }
}
