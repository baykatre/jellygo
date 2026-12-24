import Combine
import SwiftUI

struct OfflineView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var dm: DownloadManager
    @EnvironmentObject private var networkMonitor: NetworkMonitor
    @State private var heroPlayItem: JellyfinItem?
    @State private var heroPullDown: CGFloat = 0
    @StateObject private var navigator = StackNavigator()
    @State private var showOverlay = true
    @State private var scrolledPastHero = false
    @ObservedObject private var reconnection = Reconnection.shared

    // MARK: - Page Data

    /// What the page shows. Every title's details are read from a file, so this is worked out when
    /// the downloads or a watched position change, not on every redraw (each step of a pull was one).
    private struct PageData {
        var featured: [JellyfinItem] = []
        var continueWatching: [JellyfinItem] = []
        var nextUp: [JellyfinItem] = []
        var sections: [(type: String, title: String, items: [JellyfinItem])] = []
    }
    @State private var page = PageData()

    private func updatePage() {
        page = PageData(featured: featuredItems, continueWatching: continueWatching,
                        nextUp: nextUp, sections: contentSections)
    }

    /// Featured items for the hero banner: movies + one per series (with backdrop)
    private var featuredItems: [JellyfinItem] {
        var items: [JellyfinItem] = []
        var seenSeriesIds = Set<String>()
        var seenSeriesNames = Set<String>()

        // Sort by added date (most recent first)
        let sorted = dm.downloads.sorted { $0.addedDate > $1.addedDate }

        for dl in sorted {
            if dl.isMovie {
                let item = dl.offlineItem()
                items.append(item)
            } else if dl.isEpisode {
                // Dedup by seriesId first, then by seriesName as fallback
                if let sid = dl.seriesId {
                    guard !seenSeriesIds.contains(sid) else { continue }
                    seenSeriesIds.insert(sid)
                } else if let sname = dl.seriesName {
                    guard !seenSeriesNames.contains(sname) else { continue }
                    seenSeriesNames.insert(sname)
                }
                let sid = dl.seriesId ?? dl.id
                // Use series details if cached, otherwise build from episode
                if let seriesDetails = DownloadManager.loadItemDetails(itemId: sid) {
                    items.append(seriesDetails)
                } else {
                    // Build a synthetic series item
                    items.append(JellyfinItem(
                        id: sid, name: dl.seriesName ?? dl.name, type: "Series",
                        overview: dl.overview, productionYear: dl.productionYear,
                        communityRating: dl.communityRating, criticRating: nil, runTimeTicks: nil,
                        seriesName: nil, seriesId: nil,
                        seasonName: nil, indexNumber: nil, parentIndexNumber: nil,
                        userData: nil, imageBlurHashes: nil, primaryImageAspectRatio: nil,
                        genres: dl.genres, officialRating: dl.officialRating, taglines: nil, people: nil,
                        premiereDate: nil, mediaStreams: nil, mediaSources: nil,
                        childCount: nil, providerIds: nil,
                        endDate: nil, productionLocations: nil, imageTags: nil, backdropImageTags: nil,
                        channelNumber: nil, currentProgram: nil
                    ))
                }
            }
        }

        return Array(items.prefix(8))
    }

    /// Items with a saved playback position (partially watched)
    private var continueWatching: [JellyfinItem] {
        let watched = LocalPlaybackStore.watchedDates()
        return dm.downloads.compactMap { dl -> JellyfinItem? in
            let pos = LocalPlaybackStore.position(for: dl.id)
            guard pos > 2 else { return nil }
            let item = dl.offlineItem()
            // Skip if fully watched
            if item.userData?.played == true { return nil }
            return item
        }
        // Most recently watched first; those from before the dates were kept come last.
        .sorted { (watched[$0.id] ?? 0) > (watched[$1.id] ?? 0) }
    }

    /// Next unwatched episode per downloaded series
    private var nextUp: [JellyfinItem] {
        let episodes = dm.downloads.filter(\.isEpisode)
        let grouped = Dictionary(grouping: episodes) { $0.seriesId ?? $0.id }
        var results: [JellyfinItem] = []

        for (_, eps) in grouped {
            let sorted = eps.sorted {
                ($0.seasonNumber ?? 0, $0.episodeNumber ?? 0) < ($1.seasonNumber ?? 0, $1.episodeNumber ?? 0)
            }
            // Find first episode that isn't fully watched and has no saved position
            for ep in sorted {
                let item = ep.offlineItem()
                let pos = LocalPlaybackStore.position(for: ep.id)
                if item.userData?.played != true && pos <= 2 {
                    results.append(item)
                    break
                }
            }
        }
        return results
    }

    /// Dynamic content sections grouped by Jellyfin type.
    /// Episodes are collapsed into unique series entries.
    private var contentSections: [(type: String, title: String, items: [JellyfinItem])] {
        // Build unique items: standalone items + unique series from episodes
        var itemsByType: [String: [JellyfinItem]] = [:]
        var seenSeriesIds = Set<String>()
        var seenSeriesNames = Set<String>()

        for dl in dm.downloads {
            if dl.isEpisode {
                // Dedup by seriesId first, then by seriesName as fallback
                if let sid = dl.seriesId {
                    guard !seenSeriesIds.contains(sid) else { continue }
                    seenSeriesIds.insert(sid)
                } else if let sname = dl.seriesName {
                    guard !seenSeriesNames.contains(sname) else { continue }
                    seenSeriesNames.insert(sname)
                }
                let sid = dl.seriesId ?? dl.id
                let item: JellyfinItem
                if let details = DownloadManager.loadItemDetails(itemId: sid) {
                    item = details
                } else {
                    item = JellyfinItem(
                        id: sid, name: dl.seriesName ?? dl.name, type: "Series",
                        overview: dl.overview, productionYear: dl.productionYear,
                        communityRating: dl.communityRating, criticRating: nil, runTimeTicks: nil,
                        seriesName: nil, seriesId: nil,
                        seasonName: nil, indexNumber: nil, parentIndexNumber: nil,
                        userData: nil, imageBlurHashes: nil, primaryImageAspectRatio: nil,
                        genres: dl.genres, officialRating: dl.officialRating, taglines: nil, people: nil,
                        premiereDate: nil, mediaStreams: nil, mediaSources: nil,
                        childCount: nil, providerIds: nil,
                        endDate: nil, productionLocations: nil, imageTags: nil, backdropImageTags: nil,
                        channelNumber: nil, currentProgram: nil
                    )
                }
                itemsByType["Series", default: []].append(item)
            } else {
                let item = dl.offlineItem()
                itemsByType[dl.type, default: []].append(item)
            }
        }

        // Define display order for known types; unknown types appear at the end
        let typeOrder: [String] = ["Movie", "Series", "MusicVideo", "BoxSet", "Audio"]

        return itemsByType.keys
            .sorted { a, b in
                let ia = typeOrder.firstIndex(of: a) ?? Int.max
                let ib = typeOrder.firstIndex(of: b) ?? Int.max
                return ia < ib
            }
            .map { type in
                (type: type, title: Self.sectionTitle(for: type), items: itemsByType[type]!)
            }
    }

    /// Maps Jellyfin item type to a user-facing section title.
    private static func sectionTitle(for type: String) -> String {
        switch type {
        case "Movie":      return String(localized: "Movies", bundle: AppState.currentBundle)
        case "Series":     return String(localized: "TV Shows", bundle: AppState.currentBundle)
        case "MusicVideo": return String(localized: "Music Videos", bundle: AppState.currentBundle)
        case "BoxSet":     return String(localized: "Collections", bundle: AppState.currentBundle)
        case "Audio":      return String(localized: "Music", bundle: AppState.currentBundle)
        case "Book":       return String(localized: "Books", bundle: AppState.currentBundle)
        default:           return type + "s"
        }
    }

    // MARK: - Body

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedTab: Int = 0
    @State private var viewportSize: CGSize = .zero
    @State private var showIPadSettings = false

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab(String(localized: "Home", bundle: AppState.currentBundle), systemImage: "house.fill", value: 0) {
                offlineHomeTab
            }
            Tab(String(localized: "Downloads", bundle: AppState.currentBundle), systemImage: "tray.and.arrow.down.fill", value: 1) {
                DownloadsView()
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .zoomScope()
        .paywallSheet(isBlocked: showIPadSettings)
    }

    private var offlineHomeTab: some View {
        NavigationStack(path: $navigator.path) {
            Group {
                if dm.downloads.isEmpty {
                    OfflineEmptyState()
                } else {
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 0) {

                            // Hero Banner
                            if !page.featured.isEmpty {
                                HeroBannerView(
                                    items: page.featured,
                                    serverURL: appState.serverURL,
                                    pullDown: heroPullDown,
                                    viewportSize: viewportSize,
                                    onPlay: { navigator.open(AutoPlay(item: $0)) },
                                    onTap: { navigator.open($0) }
                                )
                                // Starts over when a download is gone: its slide may no longer exist.
                                .id(page.featured.map(\.id))
                            }

                            // Content sections
                            VStack(alignment: .leading, spacing: 32) {
                                if !page.continueWatching.isEmpty {
                                    continueWatchingSection
                                }
                                if !page.nextUp.isEmpty {
                                    nextUpSection
                                }
                                ForEach(page.sections, id: \.type) { section in
                                    contentSection(title: section.title, items: section.items)
                                }
                            }
                            .padding(.top, 28)
                            .padding(.bottom, 40)
                        }
                    }
                    .scrollClipDisabled() // see `PastScreen`
                    .ignoresSafeArea(edges: .top)
                    .heroTopFade(isPast: $scrolledPastHero, viewportHeight: viewportSize.height,
                                 cover: horizontalSizeClass == .regular ? .bar : .clock)
                    // With the bottom inset, so the hero keeps its height when a pushed page hides the tab bar.
                    .onGeometryChange(for: CGSize.self) {
                        CGSize(width: $0.size.width, height: $0.size.height + $0.safeAreaInsets.bottom)
                    } action: { newSize in
                        if newSize.width > 0, newSize.height > 0,
                           abs(newSize.width - viewportSize.width) > 1 || abs(newSize.height - viewportSize.height) > 1 {
                            viewportSize = newSize
                        }
                    }
                    .onScrollGeometryChange(for: CGFloat.self) { geo in
                        geo.contentOffset.y + geo.contentInsets.top
                    } action: { old, offset in
                        heroPullDown = max(0, -offset)
                        let delta = offset - old
                        if delta > 4 && offset > 50 {
                            withAnimation(.easeOut(duration: 0.25)) { showOverlay = false }
                        } else if delta < -4 || offset < 50 {
                            withAnimation(.easeOut(duration: 0.25)) { showOverlay = true }
                        }
                    }
                    .coordinateSpace(name: "homeScroll")
                }
            }
            .ambientPage()
            .navigationBarHidden(horizontalSizeClass != .regular)
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationTitle("")
            .largeScreenPageTitle(String(localized: "Home", bundle: AppState.currentBundle))
            // On iPad next to the tab bar, as on the online Home.
            .toolbar {
                if horizontalSizeClass == .regular {
                    ToolbarItem(placement: .topBarTrailing) {
                        HStack(spacing: 10) {
                            offlineMark
                            ProfileMenu(isInToolbar: true) { showIPadSettings = true }
                        }
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            .settlesTabBar()
            .overlay(alignment: .top) {
                if horizontalSizeClass != .regular {
                    HeroPageTitle(title: String(localized: "Home", bundle: AppState.currentBundle),
                                  isPastHero: scrolledPastHero, isShown: showOverlay) {
                        offlineMark
                        ProfileMenu(showsName: false) { navigator.open(SettingsRoute.settings) }
                    }
                }
            }
            .onAppear { updatePage() }
            .onChange(of: dm.downloads.map(\.id)) { updatePage() }
            .onReceive(NotificationCenter.default.publisher(for: .playbackStopped)) { _ in
                // The player saves the position right after.
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    updatePage()
                }
            }
            .sheet(isPresented: $showIPadSettings) {
                IPadSettingsSheetView()
                    .environmentObject(appState)
                    .environmentObject(dm)
            }
            .settingsPages()
            .navigationDestination(for: JellyfinItem.self) { item in
                ItemDetailView(item: item, isFromDownloads: true)
            }
            .navigationDestination(for: AutoPlay.self) { request in
                ItemDetailView(item: request.item, isFromDownloads: true, autoPlay: true, fromStart: request.fromStart)
            }
            .fullScreenCover(item: $heroPlayItem, onDismiss: {
                appState.isPlayerActive = false
                AppDelegate.orientationLock = .portrait
                PlayerContainerView.rotate(to: .portrait)
            }) { item in
                let localURL = dm.downloads.first(where: { $0.id == item.id })
                    .flatMap { dl -> URL? in
                        guard let url = dl.localURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
                        return url
                    }
                PlayerContainerView(item: item, localURL: localURL)
                    .environmentObject(appState)
                    .onAppear { appState.isPlayerActive = true }
            }
        }
        .environment(\.navigator, navigator)
    }

    /// Says why the page is a small one, and is the way back: tapped, it goes online again
    /// (offline by hand) or asks the server once more.
    private var offlineMark: some View {
        Button { reconnection.start(appState) } label: {
            HStack(spacing: 5) {
                if reconnection.isRunning {
                    ProgressView().controlSize(.mini).tint(JGColor.warning)
                } else {
                    Image(systemName: "wifi.slash").font(.caption2.weight(.bold))
                }
                Text(String(localized: "Offline", bundle: AppState.currentBundle))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(JGColor.warning)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(.black.opacity(0.45), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reconnection.isRunning || !networkMonitor.isConnected)
        .accessibilityHint(networkMonitor.isConnected ? Text(reconnection.title(appState)) : Text(verbatim: ""))
    }

    // MARK: - Sections

    private var continueWatchingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "\(String(localized: "Continue Watching", bundle: AppState.currentBundle))")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(page.continueWatching) { item in
                        Button {
                            navigator.open(AutoPlay(item: item), itemId: item.id, from: "resume-" + item.id)
                        } label: {
                            BackdropCardView(item: item, serverURL: appState.serverURL, showPlayOverlay: true, zoomId: "resume-" + item.id)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, PosterGrid.inset(isRegular: horizontalSizeClass == .regular))
            }
            .scrollClipDisabled()
        }
    }

    private var nextUpSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "\(String(localized: "Next Up", bundle: AppState.currentBundle))")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(page.nextUp) { item in
                        Button {
                            navigator.open(AutoPlay(item: item), itemId: item.id, from: "next-" + item.id)
                        } label: {
                            BackdropCardView(item: item, serverURL: appState.serverURL, showPlayOverlay: true, zoomId: "next-" + item.id)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, PosterGrid.inset(isRegular: horizontalSizeClass == .regular))
            }
            .scrollClipDisabled()
        }
    }

    private func contentSection(title: String, items: [JellyfinItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: LocalizedStringKey(title))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(items) { item in
                        NavigationLink(value: item) {
                            PosterCardView(item: item, serverURL: appState.serverURL, zoomId: "offline-\(title)-" + item.id)
                        }
                        .buttonStyle(.plain)
                        .zoomLink(itemId: item.id, sourceId: "offline-\(title)-" + item.id)
                    }
                }
                .padding(.horizontal, PosterGrid.inset(isRegular: horizontalSizeClass == .regular))
            }
            .scrollClipDisabled()
        }
    }
}

// MARK: - No Downloads

/// Nothing downloaded and no server: why the page is empty, and the way back. The same on Home
/// and in Downloads.
struct OfflineEmptyState: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    @ObservedObject private var reconnection = Reconnection.shared

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(String(localized: "No Downloads", bundle: AppState.currentBundle))
            } icon: {
                WindowSeat(isOffline: true)
            }
        } description: {
            Text(String(localized: "You're offline. Download content while connected to browse here.", bundle: AppState.currentBundle))
        } actions: {
            // Without any network there is nothing to try; the page leaves by itself when it is back.
            if networkMonitor.isConnected { button }
        }
        // Larger, a small phone breaks the words in the middle.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private var button: some View {
        Button { reconnection.start(appState) } label: {
            Group {
                if reconnection.isRunning { ProgressView().tint(.black) } else { Text(reconnection.title(appState)) }
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 24)
            .frame(minHeight: 48)
            .background(.white, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
        .disabled(reconnection.isRunning)
    }
}

/// The way out of the offline pages: they all show the same try.
@MainActor
final class Reconnection: ObservableObject {
    static let shared = Reconnection()
    @Published private(set) var isRunning = false

    /// The button keeps its words while its page fades away.
    private var isGoingOnline = false

    func title(_ appState: AppState) -> String {
        appState.manualOffline || isGoingOnline ? String(localized: "Go Online", bundle: AppState.currentBundle)
            : String(localized: "Retry", bundle: AppState.currentBundle)
    }

    func start(_ appState: AppState) {
        guard NetworkMonitor.shared.isConnected, !isRunning else { return }
        if appState.manualOffline {
            isGoingOnline = true
            appState.manualOffline = false   // ContentView checks the server and leaves this page
            Task {
                try? await Task.sleep(for: .seconds(1))
                isGoingOnline = false
            }
            return
        }
        isRunning = true
        Task {
            await appState.validateAndFallback()
            isRunning = false
        }
    }
}
