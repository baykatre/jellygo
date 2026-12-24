import SwiftUI

/// Settings pages that live on the Home stack's *path*. They must be value-based: a page
/// pushed with `isPresented`/destination links stays on top of later path pushes, so item
/// links opened from Downloads would land underneath it.
enum SettingsRoute: Hashable {
    case settings, downloadSettings, downloads
}

extension View {
    /// The pages of `SettingsRoute`, on the root of a stack that opens them.
    func settingsPages() -> some View {
        navigationDestination(for: SettingsRoute.self) { route in
            switch route {
            case .settings: SettingsView(pathBased: true)
            case .downloadSettings: StorageSettingsView(pathBased: true)
            case .downloads: DownloadsView(embedded: true)
            }
        }
    }
}

private enum MainTab: Hashable {
    case home, explore, libraries, liveTv, downloads, search
    case library(String)
}

struct HomeView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var isUnfoldedDisplay: Bool? = nil
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var dm: DownloadManager
    @StateObject private var vm = HomeViewModel()
    @StateObject private var exploreVM = ExploreViewModel()
    @StateObject private var liveTvVM = LiveTvViewModel()
    @StateObject private var liveTvPlayerVM = PlayerViewModel()
    @State private var heroPlayItem: JellyfinItem?
    @State private var downloadBanner: PausedDownload?
    @State private var bannerTask: Task<Void, Never>?
    @State private var selectedTab: MainTab = .home
    @StateObject private var navigator = StackNavigator()
    @State private var heroPullDown: CGFloat = 0
    @State private var heroScrollOffset: CGFloat = 0
    @State private var homeViewportSize: CGSize = .zero
    /// The row of "Home" and the profile, which floats over the page on iPhone.
    @ScaledMetric(relativeTo: .largeTitle) private var titleRowHeight: CGFloat = 48
    @State private var showOverlay = true
    @State private var scrolledPastHero = false
    @State private var showIPadSettings = false

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab(String(localized: "Home", bundle: AppState.currentBundle), systemImage: "house.fill", value: MainTab.home) {
                mainTab
            }

            // iPad reaches its libraries from the sidebar and keeps Explore. On iPhone the Library
            // tab stands in its place: Explore's top rated, favourites and genres are in there.
            if AppDelegate.isPad {
                Tab(String(localized: "Explore", bundle: AppState.currentBundle), systemImage: "safari.fill", value: MainTab.explore) {
                    ExploreView(vm: exploreVM)
                }
            } else {
                Tab(String(localized: "Library", bundle: AppState.currentBundle), systemImage: "rectangle.stack.fill", value: MainTab.libraries) {
                    LibraryBrowseView()
                }
            }

            if appState.experimentalLiveTv {
                Tab(String(localized: "Live TV", bundle: AppState.currentBundle), systemImage: "tv", value: MainTab.liveTv) {
                    LiveTvView(vm: liveTvVM, playerVM: liveTvPlayerVM)
                }
            }

            if appState.showDownloadsTab {
                Tab(String(localized: "Downloads", bundle: AppState.currentBundle), systemImage: "tray.and.arrow.down.fill", value: MainTab.downloads) {
                    DownloadsView()
                }
            }

            // System search tab: separate round button that expands into the search field.
            Tab(String(localized: "Search", bundle: AppState.currentBundle), systemImage: "magnifyingglass", value: MainTab.search, role: searchTabRole) {
                SearchView(isTab: true, liveTv: appState.experimentalLiveTv ? liveTvVM : nil) { channel in
                    liveTvVM.channelToOpen = channel
                    selectedTab = .liveTv
                }
            }

            // Expandable iPad sidebar section with direct 1-tap access to each Jellyfin library.
            // Gated to iPad regular width so iPhone and iPhone Duo (which show tabs in a bottom/side
            // bar rather than a collapsible sidebar) keep a clean, non-truncated tab bar.
            if AppDelegate.isPad && horizontalSizeClass == .regular && !sidebarLibraries.isEmpty {
                TabSection(String(localized: "Libraries", bundle: AppState.currentBundle)) {
                    ForEach(sidebarLibraries) { library in
                        Tab(library.name, systemImage: libraryIcon(for: library), value: MainTab.library(library.id)) {
                            ItemStack {
                                LibraryView(library: library)
                            }
                        }
                    }
                }
                .tabPlacement(.sidebarOnly)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .zoomScope()
        .overlay(alignment: .top) {
            if let banner = downloadBanner {
                downloadBannerView(banner)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(100)
            }
        }
        .animation(.spring(duration: 0.35), value: downloadBanner?.id)
        .sheet(isPresented: Binding(
            get: { appState.showPaywall && !showIPadSettings },
            set: { appState.showPaywall = $0 }
        )) {
            PaywallView()
                .environmentObject(appState)
        }
        .onChange(of: appState.playerEngine) { liveTvPlayerVM.engineSettingChanged() }
        .onChange(of: appState.showDownloadsTab) { _, shown in
            if !shown && selectedTab == .downloads { selectedTab = .home }
        }
        .onChange(of: appState.experimentalLiveTv) { _, shown in
            if !shown && selectedTab == .liveTv { selectedTab = .home }
        }
        .onChange(of: horizontalSizeClass) { _, newClass in
            // Narrowing into compact Split View removes the sidebar-only library tabs:
            // fall back to Home so the user never sees an empty tab.
            if newClass != .regular, case .library = selectedTab {
                selectedTab = .home
            }
        }
        .onGeometryChange(for: Bool.self) { proxy in
            min(proxy.size.width, proxy.size.height) >= 600
        } action: { unfolded in
            if let previous = isUnfoldedDisplay, previous != unfolded, !appState.isPlayerActive {
                PlayerContainerView.syncOrientationSupport(
                    isPlayerActive: false,
                    isUnfolded: unfolded
                )
            }
            isUnfoldedDisplay = unfolded
        }
        .onChange(of: sidebarLibraries.map(\.id)) { _, ids in
            if case .library(let id) = selectedTab, !ids.contains(id) {
                selectedTab = .home
            }
        }
        .onChange(of: selectedTab) { oldTab, newTab in
            // Leaving Live TV → start PiP if playing
            if oldTab == .liveTv && newTab != .liveTv && liveTvPlayerVM.isPlaying && liveTvPlayerVM.isPipSupported {
                liveTvPlayerVM.togglePip()
            }
            // Returning to Live TV → stop PiP, video returns to inline
            if newTab == .liveTv && liveTvPlayerVM.isPipActive {
                liveTvPlayerVM.togglePip()
            }
        }
        // One task for both: signing in changes them together, and two would load everything twice.
        .task(id: appState.serverValidated ? appState.sessionId : nil) {
            guard appState.serverValidated else { return }
            await vm.load(appState: appState)
            if AppDelegate.isPad { Task { await exploreVM.load(appState: appState) } }
            Task { await liveTvVM.load(appState: appState) }
        }
        .onReceive(dm.downloadStarted) { started in
            bannerTask?.cancel()
            // The Downloads page shows it itself.
            guard selectedTab != .downloads else { return }
            withAnimation { downloadBanner = started }
            bannerTask = Task {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                withAnimation { downloadBanner = nil }
            }
        }
    }

    private func downloadBannerView(_ entry: PausedDownload) -> some View {
        Button {
            withAnimation { downloadBanner = nil }
            bannerTask?.cancel()
            if appState.showDownloadsTab { selectedTab = .downloads } else { selectedTab = .home; navigator.open(SettingsRoute.downloads) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Download Started", bundle: AppState.currentBundle))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(entry.seriesName.map { "\($0) · " + entry.name } ?? entry.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
            .frame(maxWidth: 480)
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Main Tab

    /// Nothing wide at the top (the server has no backdrops): the page starts under its title
    /// instead of at the edge of the screen.
    private var hasNoHero: Bool { !vm.isLoading && vm.featuredItems.isEmpty }

    private var mainTab: some View {
        NavigationStack(path: $navigator.path) {
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 0) {

                    // Hero Banner. In one place, to fade from the one to the other.
                    ZStack(alignment: .top) {
                    if vm.isLoading {
                        HeroBannerPlaceholder(viewportSize: homeViewportSize)
                    } else if !vm.featuredItems.isEmpty {
                        HeroBannerView(
                            items: vm.featuredItems,
                            serverURL: vm.serverURL,
                            pullDown: heroPullDown,
                            scrollOffset: heroScrollOffset,
                            viewportSize: homeViewportSize,
                            // Like the cards below: the page opens and playback starts, for a
                            // series with the episode it is at.
                            onPlay: { navigator.open(AutoPlay(item: $0)) },
                            onTap: { navigator.open($0) }
                        )
                        .id(vm.featuredItems.map(\.id)) // it counts places in the list
                    }
                    }

                    // Content
                    VStack(alignment: .leading, spacing: 32) {
                        ForEach(appState.homeSectionOrder) { homeSection($0) }
                        if vm.isLoading && vm.continueWatching.isEmpty && vm.latestMovies.isEmpty { CardRowPlaceholder() }
                        if !vm.isLoading && vm.continueWatching.isEmpty && vm.nextUp.isEmpty &&
                           vm.latestMovies.isEmpty && vm.latestShows.isEmpty {
                            emptyView
                        }
                    }
                    .padding(.top, !hasNoHero ? 28 : horizontalSizeClass == .regular ? 14 : titleRowHeight + 14)
                    .padding(.bottom, 40)
                }
            }
            .scrollClipDisabled(!hasNoHero) // see `PastScreen`
            .ignoresSafeArea(edges: hasNoHero ? [] : .top)
            .heroTopFade(isPast: $scrolledPastHero, viewportHeight: homeViewportSize.height,
                         cover: horizontalSizeClass == .regular ? .bar : .clock)
            // With the bottom inset, so the hero keeps its height when a pushed page hides the tab bar.
            .onGeometryChange(for: CGSize.self) {
                CGSize(width: $0.size.width, height: $0.size.height + $0.safeAreaInsets.bottom)
            } action: { newSize in
                if newSize.width > 0, newSize.height > 0,
                   abs(newSize.width - homeViewportSize.width) > 1 || abs(newSize.height - homeViewportSize.height) > 1 {
                    homeViewportSize = newSize
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentOffset.y + geo.contentInsets.top
            } action: { old, offset in
                heroPullDown = max(0, -offset)
                heroScrollOffset = max(0, offset)
                let delta = offset - old
                if delta > 4 && offset > 50 {
                    withAnimation(.easeOut(duration: 0.25)) { showOverlay = false }
                } else if delta < -4 || offset < 50 {
                    withAnimation(.easeOut(duration: 0.25)) { showOverlay = true }
                }
            }
            // Black canvas + drifting mesh tinted by the featured artwork, owned by the
            // navigation container so it stays put while pages slide.
            .ambientPage()
            .coordinateSpace(name: "homeScroll")
            .navigationBarHidden(horizontalSizeClass != .regular)
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationTitle("")
            .largeScreenPageTitle(String(localized: "Home", bundle: AppState.currentBundle))
            .toolbar {
                if horizontalSizeClass == .regular {
                    ToolbarItem(placement: .topBarTrailing) {
                        ProfileMenu(isInToolbar: true) { showIPadSettings = true }
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            .settlesTabBar()
            .overlay(alignment: .top) {
                if horizontalSizeClass != .regular {
                    HeroPageTitle(title: String(localized: "Home", bundle: AppState.currentBundle),
                                  isPastHero: scrolledPastHero, isShown: showOverlay) {
                        ProfileMenu { navigator.open(SettingsRoute.settings) }
                    }
                }
            }
            .sheet(isPresented: $showIPadSettings) {
                IPadSettingsSheetView()
                    .environmentObject(appState)
                    .environmentObject(dm)
            }
            .settingsPages()
            .navigationDestination(for: JellyfinItem.self) { item in
                ItemDetailView(item: item)
            }
            .navigationDestination(for: AutoPlay.self) { request in
                ItemDetailView(item: request.item, autoPlay: true, fromStart: request.fromStart)
            }
            .navigationDestination(for: JellyfinLibrary.self) { library in
                LibraryView(library: library)
            }
            .overlay(alignment: .bottom) {
                if let error = vm.error {
                    errorBanner(message: error)
                }
            }
            .fullScreenCover(item: $heroPlayItem, onDismiss: {
                appState.isPlayerActive = false
                AppDelegate.orientationLock = .portrait
                PlayerContainerView.rotate(to: .portrait)
            }) { item in
                PlayerContainerView(item: item)
                    .environmentObject(appState)
                    .onAppear { appState.isPlayerActive = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: .playbackStopped)) { _ in
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    await vm.load(appState: appState)
                }
            }
        }
        .environment(\.navigator, navigator)
    }

    private var sidebarLibraries: [JellyfinLibrary] {
        vm.libraries.filter { $0.collectionType != "livetv" }
    }

    private func libraryIcon(for library: JellyfinLibrary) -> String {
        switch library.collectionType {
        case "movies":  return "film.stack"
        case "tvshows": return "tv"
        case "music":   return "music.note"
        case "photos":  return "photo.on.rectangle"
        case "books":   return "book"
        default:        return "folder"
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private func homeSection(_ section: HomeSection) -> some View {
        switch section {
        case .continueWatching:
            if appState.showContinueWatching && !vm.continueWatching.isEmpty { continueWatchingSection }
        case .nextUp:
            if appState.showNextUp && !vm.nextUp.isEmpty { nextUpSection }
        case .latestMovies:
            if appState.showLatestMovies && !vm.latestMovies.isEmpty { latestMoviesSection }
        case .latestShows:
            if appState.showLatestShows && !vm.latestShows.isEmpty { latestShowsSection }
        }
    }

    private var continueWatchingSection: some View {
        playCardRow(title: "Continue Watching", items: vm.continueWatching, zoomPrefix: "resume-")
    }

    private var nextUpSection: some View {
        playCardRow(title: "Next Up", items: vm.nextUp, zoomPrefix: "next-")
    }

    /// Wide cards that start playing. The page behind the player grows out of the card, as it does
    /// from a poster, and shrinks back into it.
    private func playCardRow(title: String.LocalizationValue, items: [JellyfinItem], zoomPrefix: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "\(String(localized: title, bundle: AppState.currentBundle))")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: horizontalSizeClass == .regular ? 18 : 14) {
                    ForEach(items) { item in
                        let zoomId = zoomPrefix + item.id
                        Button {
                            navigator.open(AutoPlay(item: item), itemId: item.id, from: zoomId)
                        } label: {
                            BackdropCardView(item: item, serverURL: vm.serverURL, showPlayOverlay: true, zoomId: zoomId,
                                             overlayMenu: { cardContextMenu(item: item, zoomId: zoomId) })
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            cardContextMenu(item: item, zoomId: zoomId)
                        } preview: {
                            BackdropCardView(item: item, serverURL: vm.serverURL, showPlayOverlay: true)
                                .padding()
                        }
                    }
                }
                .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 20)
            }
            .scrollClipDisabled()
        }
    }

    @ViewBuilder
    private func cardContextMenu(item: JellyfinItem, zoomId: String) -> some View {
        let isPlayed = item.userData?.played ?? false
        let isPartial = !isPlayed && (item.userData?.playbackPositionTicks ?? 0) > 0

        // Navigate to detail page — episode goes to its series with correct season
        Button {
            navigator.open(item, itemId: item.id, from: zoomId)
        } label: {
            Label(String(localized: "Go to Detail", bundle: AppState.currentBundle), systemImage: "arrow.right.circle")
        }

        if isPartial {
            Button {
                navigator.open(AutoPlay(item: item, fromStart: true), itemId: item.id, from: zoomId)
            } label: {
                Label(String(localized: "Play from Beginning", bundle: AppState.currentBundle), systemImage: "arrow.counterclockwise")
            }
        }

        if !isPlayed {
            Button {
                Task {
                    try? await JellyfinAPI.shared.setPlayed(
                        serverURL: appState.serverURL, itemId: item.id,
                        userId: appState.userId, token: appState.token, played: true)
                    await vm.load(appState: appState)
                }
            } label: {
                Label(String(localized: "Watched", bundle: AppState.currentBundle), systemImage: "eye.fill")
            }
        }

        if isPlayed || isPartial {
            Button(role: isPlayed ? .destructive : .none) {
                Task {
                    try? await JellyfinAPI.shared.setPlayed(
                        serverURL: appState.serverURL, itemId: item.id,
                        userId: appState.userId, token: appState.token, played: false)
                    await vm.load(appState: appState)
                }
            } label: {
                Label(
                    isPlayed
                        ? String(localized: "Remove", bundle: AppState.currentBundle)
                        : String(localized: "Unwatched", bundle: AppState.currentBundle),
                    systemImage: isPlayed ? "xmark.circle" : "eye.slash.fill"
                )
            }
        }
    }

    private var latestMoviesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "\(String(localized: "Latest Movies", bundle: AppState.currentBundle))")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: horizontalSizeClass == .regular ? 16 : 12) {
                    ForEach(vm.latestMovies) { item in
                        // The detail page grows out of the poster and, pulled down, shrinks back into it.
                        Button {
                            navigator.open(item, itemId: item.id, from: "latest-movie-" + item.id)
                        } label: {
                            PosterCardView(item: item, serverURL: vm.serverURL, zoomId: "latest-movie-" + item.id)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 20)
            }
            .scrollClipDisabled()
        }
    }

    private var latestShowsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "\(String(localized: "Latest TV Shows", bundle: AppState.currentBundle))")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: horizontalSizeClass == .regular ? 16 : 12) {
                    ForEach(vm.latestShows) { item in
                        // The detail page grows out of the poster and, pulled down, shrinks back into it.
                        Button {
                            navigator.open(item, itemId: item.id, from: "latest-show-" + item.id)
                        } label: {
                            PosterCardView(item: item, serverURL: vm.serverURL, zoomId: "latest-show-" + item.id)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 20)
            }
            .scrollClipDisabled()
        }
    }

    private var librariesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "\(String(localized: "Libraries", bundle: AppState.currentBundle))")
            VStack(spacing: 8) {
                ForEach(vm.libraries) { library in
                    NavigationLink(value: library) {
                        LibraryCardView(library: library)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    // MARK: - States

    private var emptyView: some View {
        VStack(spacing: 16) {
            Image(systemName: "film.stack")
                .font(.system(size: 48))
                .foregroundStyle(.tertiary)
            Text(String(localized: "No Content Found", bundle: AppState.currentBundle))
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private func errorBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(JGColor.warning)
            Text(message)
                .font(.caption)
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding()
    }
}

// MARK: - Shimmer Placeholder

struct ShimmerRowView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RoundedRectangle(cornerRadius: 6)
                .fill(.quaternary)
                .frame(width: 140, height: 18)
                .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(0..<5, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 10)
                            .fill(.quaternary)
                            .frame(width: 120, height: 180)
                    }
                }
                .padding(.horizontal, 20)
            }
            .disabled(true)
        }
    }
}

// MARK: - iPad Split-View Settings Sheet

private enum IPadSettingsPane: String, Identifiable, Hashable {
    case playback, audioSubtitles, quality, downloads, liveTv, homeScreen, appLanguage, about
    var id: String { rawValue }
}

struct IPadSettingsSheetView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var dm: DownloadManager
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPane: IPadSettingsPane? = .playback
    /// Where the switch was just put, until it takes effect.
    @State private var offlineSwitch: Bool?
    @State private var showAddAccountSheet = false
    @State private var showLocalPaywall = false
    @State private var showQuickConnect = false
    @State private var showQuickConnectOff = false
    @State private var quickConnectAvailable = false
    @State private var showLogoutAlert = false
    @State private var showClearCacheAlert = false
    @State private var cacheSize = ""

    private func loc(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: AppState.currentBundle)
    }

    /// The switch finishes moving, this page closes, and then Home changes to the one with or without a server:
    /// changed first, it took the page over it away in one frame.
    private func setOffline(_ isOffline: Bool) {
        let appState = appState
        offlineSwitch = isOffline
        Task {
            try? await Task.sleep(for: .seconds(0.3))
            dismiss()
            try? await Task.sleep(for: .seconds(0.4))
            appState.manualOffline = isOffline
        }
    }

    private func measureCache() { cacheSize = Int64(URLCache.shared.currentDiskUsage).sizeText }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: $selectedPane) {
                Section {
                    HStack(spacing: 12) {
                        Text(appState.username.prefix(1).uppercased())
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(JGColor.brandGradient, in: Circle())

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(appState.username)
                                    .font(.headline)
                                    .lineLimit(1)
                                if appState.isPro {
                                    Text("PRO")
                                        .scaledFont(11, weight: .heavy, upTo: 16)
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(JGColor.goldGradient, in: Capsule())
                                }
                            }
                            Text(appState.serverName.isEmpty
                                 ? (URL(string: appState.serverURL)?.host ?? appState.serverURL)
                                 : appState.serverName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Button {
                            if !appState.isPro && !appState.savedAccounts.isEmpty {
                                showLocalPaywall = true
                            } else {
                                showAddAccountSheet = true
                            }
                        } label: {
                            Image(systemName: "person.badge.plus")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 4)

                    if appState.savedAccounts.count > 1 {
                        ForEach(appState.savedAccounts) { account in
                            let isCurrent = account.id == "\(appState.userId)@\(appState.serverURL)"
                            Button {
                                _ = appState.switchAccount(account)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(account.username).font(.subheadline)
                                        Text(account.displayLabel).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(JGColor.brand)
                                    }
                                }
                            }
                            .foregroundStyle(.primary)
                        }
                    }

                    if !appState.isPro {
                        Button {
                            showLocalPaywall = true
                        } label: {
                            Label(loc("Upgrade to Pro"), systemImage: "crown.fill")
                                .foregroundStyle(JGColor.goldTop)
                                .fontWeight(.semibold)
                        }
                    }

                    Button {
                        if quickConnectAvailable { showQuickConnect = true } else { showQuickConnectOff = true }
                    } label: {
                        Label {
                            Text(loc("Quick Connect")).foregroundStyle(.primary)
                        } icon: {
                            sidebarBadge("qrcode", color: .cyan)
                        }
                    }
                }

                Section(loc("Watching")) {
                    sidebarRow(.playback, title: "Playback", icon: "play.fill", color: .blue)
                    sidebarRow(.audioSubtitles, title: "Audio & Subtitles", icon: "captions.bubble.fill", color: .indigo)
                    sidebarRow(.quality, title: "Quality", icon: "dial.medium.fill", color: .purple)
                }

                Section(loc("Features")) {
                    sidebarRow(.downloads, title: "Downloads", icon: "arrow.down", color: .green)
                    sidebarRow(.liveTv, title: "Live TV", icon: "tv.fill", color: .mint)
                }

                Section(loc("Appearance")) {
                    sidebarRow(.homeScreen, title: "Home Screen", icon: "house.fill", color: .orange)
                    sidebarRow(.appLanguage, title: "App Language", icon: "globe", color: .orange)
                }

                Section(loc("General")) {
                    Toggle(isOn: Binding(get: { offlineSwitch ?? appState.manualOffline }, set: { setOffline($0) })) {
                        Label {
                            Text(loc("Offline"))
                        } icon: {
                            sidebarBadge("wifi.slash", color: Color(.systemGray))
                        }
                    }
                    .tint(JGColor.brand)
                    Button { showClearCacheAlert = true } label: {
                        Label {
                            HStack {
                                Text(loc("Image Cache")).foregroundStyle(.primary)
                                Spacer()
                                Text(cacheSize).foregroundStyle(.secondary)
                            }
                        } icon: {
                            sidebarBadge("photo.stack.fill", color: Color(.systemGray))
                        }
                    }
                    sidebarRow(.about, title: "About", icon: "info")
                }

                Section {
                    Button(role: .destructive) {
                        showLogoutAlert = true
                    } label: {
                        Label(loc("Sign Out"), systemImage: "rectangle.portrait.and.arrow.right")
                    }
                } footer: {
                    Text("JellyGo \(appVersion)")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle(loc("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationSplitViewColumnWidth(min: 270, ideal: 290, max: 320)
        } detail: {
            NavigationStack {
                Group {
                    switch selectedPane ?? .playback {
                    case .playback:
                        PlaybackSettingsView().environmentObject(appState)
                    case .audioSubtitles:
                        AudioSubtitleSettingsView().environmentObject(appState)
                    case .quality:
                        QualitySettingsView().environmentObject(appState)
                    case .downloads:
                        StorageSettingsView().environmentObject(appState).environmentObject(dm)
                    case .liveTv:
                        LiveTvSettingsView().environmentObject(appState)
                    case .homeScreen:
                        HomeSectionsSettingsView().environmentObject(appState)
                    case .appLanguage:
                        AppSettingsView().environmentObject(appState)
                    case .about:
                        AboutSettingsView()
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .presentationSizing(.page)
        .presentationCornerRadius(28)
        .task {
            quickConnectAvailable = (try? await JellyfinAPI.shared.quickConnectEnabled(serverURL: appState.serverURL)) ?? false
        }
        .onAppear { measureCache() }
        .alert(loc("Clear Cache"), isPresented: $showClearCacheAlert) {
            Button(loc("Clear"), role: .destructive) {
                URLCache.shared.removeAllCachedResponses()
                measureCache()
            }
            Button(loc("Cancel"), role: .cancel) {}
        } message: {
            Text(loc("Posters and backgrounds are downloaded again when they are shown."))
        }
        .sheet(isPresented: $showLocalPaywall) {
            PaywallView()
                .environmentObject(appState)
        }
        .onChange(of: appState.showPaywall) { _, shown in
            // If a child view inside this settings sheet requests the paywall, present it here
            // instead of silently failing on the already-presenting root TabView.
            if shown {
                appState.showPaywall = false
                showLocalPaywall = true
            }
        }
        .addAccountSheet(isPresented: $showAddAccountSheet)
        .sheet(isPresented: $showQuickConnect) {
            QuickConnectView(asSheet: true)
                .environmentObject(appState)
                .fittedSheet()
        }
        .alert(loc("Quick Connect"), isPresented: $showQuickConnectOff) {
            Button(loc("OK"), role: .cancel) {}
        } message: {
            Text(loc("Quick Connect is turned off on this server."))
        }
        .signOutAlert(isPresented: $showLogoutAlert) { onlyThisAddress in
            let appState = appState
            dismiss()
            Task {
                try? await Task.sleep(for: .seconds(0.4)) // once it is closed, see `setOffline`
                appState.logout(onlyThisAddress: onlyThisAddress)
            }
        }
    }

    /// Same coloured squares as the iPhone Settings page: the colour tells the group.
    private func sidebarBadge(_ icon: String, color: Color) -> some View {
        Image(systemName: icon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func sidebarRow(_ pane: IPadSettingsPane, title: String.LocalizationValue, icon: String,
                            color: Color = Color(.systemGray)) -> some View {
        Label {
            Text(loc(title))
                .foregroundStyle(.primary)
        } icon: {
            sidebarBadge(icon, color: color)
        }
        .tag(pane)
    }
}

// MARK: - Settings View

struct SettingsView: View {
    /// true on the Home stack, where settings pages are path values (see `SettingsRoute`).
    var pathBased = false
    @Environment(\.navigator) private var navigator
    @EnvironmentObject private var appState: AppState
    @State private var showAddAccountSheet = false
    @State private var showLogoutAlert = false
    @State private var accountToRemove: SavedAccount?
    /// Where the switch was just put, until it takes effect.
    @State private var offlineSwitch: Bool?
    @State private var editAliasAccount: SavedAccount?

    @State private var quickConnectAvailable = false
    @State private var showQuickConnectOff = false
    @State private var showQuickConnect = false

    private var appVersion: String {
        return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    private func loc(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: AppState.currentBundle)
    }

    @State private var showsAccounts = false
    @State private var showClearCacheAlert = false
    @State private var cacheSize = ""

    private func measureCache() { cacheSize = Int64(URLCache.shared.currentDiskUsage).sizeText }

    // MARK: Current values (each row says its value before it is opened)

    private var playbackSummary: String { appState.playerEngine.interfaceName }

    /// The chosen audio and subtitle languages by name ("Turkish · English"), not as codes.
    private var languageSummary: String {
        let locale = AppState.textLocale
        let codes = [appState.preferredAudioLanguage,
                     appState.subtitlesEnabledByDefault ? appState.preferredSubtitleLanguage : ""]
        let names = codes.filter { !$0.isEmpty && $0 != "off" }
            .compactMap { locale.localizedString(forLanguageCode: $0)?.capitalized(with: locale) }
        return names.isEmpty ? "" : (names.first == names.last ? names[0] : names.joined(separator: " · "))
    }

    /// "Auto" when both networks use the same quality, else "Auto · 4 Mbps" (Wi-Fi · mobile data).
    private var qualitySummary: String {
        let wifi = appState.defaultVideoQuality, cell = appState.cellularVideoQuality
        return wifi == cell ? wifi.displayName : "\(wifi.displayName) · \(cell.displayName)"
    }

    private var homeSummary: String {
        let on = [appState.showContinueWatching, appState.showNextUp,
                  appState.showLatestMovies, appState.showLatestShows].filter { $0 }.count
        return "\(on) / 4"
    }

    private var appLanguageSummary: String {
        let code = appState.appLanguage
        guard code.count <= 3, let name = AppState.textLocale.localizedString(forLanguageCode: code) else { return "" }
        return name.capitalized
    }

    /// Connected to the server: not switched off by hand and the server answered.
    private var isConnected: Bool { !appState.manualOffline && !appState.serverUnreachable }

    private var serverLabel: String {
        appState.serverName.isEmpty ? (URL(string: appState.serverURL)?.host ?? appState.serverURL) : appState.serverName
    }

    // MARK: Building blocks

    /// A coloured square like the system Settings: the colour tells the group, never the state
    /// (the brand colour is kept for switches and selections).
    private func icon(_ name: String, _ color: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 29, height: 29)
            .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func row(_ key: String.LocalizationValue, icon name: String, _ color: Color, value: String = "") -> some View {
        LabeledContent {
            Text(value).foregroundStyle(.secondary)   // grey also inside a button row
        } label: {
            Label { Text(loc(key)) } icon: { icon(name, color) }
        }
    }

    // MARK: Sections

    /// The signed-in user: the ring says whether the server is reachable. "Change" lists the
    /// other saved users and servers.
    private var accountRow: some View {
        HStack(spacing: 14) {
            Text(appState.username.prefix(1).uppercased())
                .font(.system(size: 22, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(Color(.systemGray3), in: Circle())
                .padding(3)
                .overlay(Circle().strokeBorder(isConnected ? Color.green : Color(.systemGray), lineWidth: 2))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(appState.username).font(.headline).lineLimit(1)
                    if appState.isPro {
                        Text("PRO")
                            .font(.caption2.weight(.heavy))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(JGColor.goldGradient, in: Capsule())
                    }
                }
                Text(serverLabel).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button { withAnimation { showsAccounts.toggle() } } label: {
                HStack(spacing: 4) {
                    Text(loc("Change"))
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .rotationEffect(.degrees(showsAccounts ? 180 : 0))
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var addAccountButton: some View {
        Button {
            if !appState.isPro && !appState.savedAccounts.isEmpty {
                appState.showPaywall = true
            } else {
                showAddAccountSheet = true
            }
        } label: {
            Label { Text(loc("Add Account")) } icon: { icon("plus", .cyan) }
        }
        .foregroundStyle(.primary)
    }

    /// Total size of what is on the phone, or that there is nothing.
    private var downloadsSummary: String {
        let total = DownloadManager.shared.downloads.reduce(Int64(0)) { $0 + ($1.fileSize ?? 0) }
        return total > 0 ? total.sizeText : loc("None")
    }

    /// The switch finishes moving, then Home takes the place of this page, with or without a server. Once it is
    /// there, this page is closed too, or it would be what comes up on the way back.
    private func setOffline(_ isOffline: Bool) {
        let appState = appState, navigator = navigator
        offlineSwitch = isOffline
        Task {
            try? await Task.sleep(for: .seconds(0.3))
            appState.manualOffline = isOffline
            try? await Task.sleep(for: .seconds(0.5))
            navigator?.closeAll()
        }
    }

    var body: some View {
        List {
            // Who is signed in, where, and the other accounts on this phone.
            Section {
                accountRow
                if showsAccounts {
                    ForEach(switchableGroups) { group in
                        userGroupRow(group)
                    }
                    addAccountButton
                }
                // Always listed so the list does not jump when the server check comes back.
                Button {
                    if quickConnectAvailable { showQuickConnect = true } else { showQuickConnectOff = true }
                } label: {
                    row("Quick Connect", icon: "qrcode", .cyan)
                }
                .foregroundStyle(.primary)
            }

            if !appState.isPro {
                Section {
                    Button { appState.showPaywall = true } label: {
                        Label {
                            Text(loc("Upgrade to Pro")).foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "crown.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.black)
                                .frame(width: 29, height: 29)
                                .background(JGColor.goldGradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }
            }

            // How things play: the colours of this group are the blues.
            Section(loc("Watching")) {
                NavigationLink {
                    PlaybackSettingsView().environmentObject(appState)
                } label: { row("Playback", icon: "play.fill", .blue, value: playbackSummary) }
                NavigationLink {
                    AudioSubtitleSettingsView().environmentObject(appState)
                } label: { row("Audio & Subtitles", icon: "captions.bubble.fill", .indigo, value: languageSummary) }
                NavigationLink {
                    QualitySettingsView().environmentObject(appState)
                } label: { row("Quality", icon: "dial.medium.fill", .purple, value: qualitySummary) }
            }

            // The two features with their own tab: each page starts with its tab switch and
            // holds everything that belongs to it.
            Section(loc("Features")) {
                if pathBased {
                    NavigationLink(value: SettingsRoute.downloadSettings) {
                        row("Downloads", icon: "arrow.down", .green, value: downloadsSummary)
                    }
                } else {
                    NavigationLink {
                        StorageSettingsView().environmentObject(appState)
                    } label: { row("Downloads", icon: "arrow.down", .green, value: downloadsSummary) }
                }
                NavigationLink {
                    LiveTvSettingsView().environmentObject(appState)
                } label: {
                    row("Live TV", icon: "tv.fill", .mint,
                        value: appState.experimentalLiveTv && appState.isPro ? loc("On") : loc("Off"))
                }
            }

            Section(loc("Appearance")) {
                NavigationLink {
                    HomeSectionsSettingsView().environmentObject(appState)
                } label: { row("Home Screen", icon: "house.fill", .orange, value: homeSummary) }
                NavigationLink {
                    AppSettingsView().environmentObject(appState)
                } label: { row("App Language", icon: "globe", .orange, value: appLanguageSummary) }
            }

            Section(loc("General")) {
                Toggle(isOn: Binding(get: { offlineSwitch ?? appState.manualOffline }, set: { setOffline($0) })) {
                    Label { Text(loc("Offline")) } icon: { icon("wifi.slash", Color(.systemGray)) }
                }
                Button { showClearCacheAlert = true } label: {
                    row("Image Cache", icon: "photo.stack.fill", Color(.systemGray), value: cacheSize)
                }
                .foregroundStyle(.primary)
                NavigationLink {
                    AboutSettingsView()
                } label: { row("About", icon: "info", Color(.systemGray), value: appVersion) }
            }

            Section {
                Button(role: .destructive) { showLogoutAlert = true } label: {
                    Text(loc("Sign Out")).frame(maxWidth: .infinity)
                }
            }
        }
        .listStyle(.insetGrouped)
        .tint(JGColor.brand)
        .settingsBackground()
        .navigationTitle(loc("Settings"))
        .navigationBarTitleDisplayMode(.large)
        .task { quickConnectAvailable = (try? await JellyfinAPI.shared.quickConnectEnabled(serverURL: appState.serverURL)) ?? false }
        .onAppear { measureCache() }
        .alert(loc("Clear Cache"), isPresented: $showClearCacheAlert) {
            Button(loc("Clear"), role: .destructive) {
                URLCache.shared.removeAllCachedResponses()
                measureCache()
            }
            Button(loc("Cancel"), role: .cancel) {}
        } message: {
            Text(loc("Posters and backgrounds are downloaded again when they are shown."))
        }
        .alert(loc("Quick Connect"), isPresented: $showQuickConnectOff) {
            Button(loc("OK"), role: .cancel) {}
        } message: {
            Text(loc("Quick Connect is turned off on this server."))
        }
        .toolbar(.hidden, for: .tabBar)
        .addAccountSheet(isPresented: $showAddAccountSheet)
        .sheet(isPresented: $showQuickConnect) {
            QuickConnectView(asSheet: true)
                .environmentObject(appState)
                .fittedSheet()
        }
        .sheet(item: $editAliasAccount) { account in
            AliasEditSheet(account: account)
                .environmentObject(appState)
        }
        .signOutAlert(isPresented: $showLogoutAlert) { onlyThisAddress in
            appState.logout(onlyThisAddress: onlyThisAddress)
            // Still signed in, at another address or as someone else: Home says which.
            if appState.isAuthenticated { navigator?.closeAll(animated: true) }
        }
        .alert(String(localized: "Remove Account", bundle: AppState.currentBundle), isPresented: Binding(
            get: { accountToRemove != nil },
            set: { if !$0 { accountToRemove = nil } })) {
            Button(String(localized: "Remove", bundle: AppState.currentBundle), role: .destructive) {
                if let account = accountToRemove { appState.removeAccount(account) }
                accountToRemove = nil
            }
            Button(String(localized: "Cancel", bundle: AppState.currentBundle), role: .cancel) { accountToRemove = nil }
        } message: {
            Text(String(format: String(localized: "Remove %@ from this device?", bundle: AppState.currentBundle), accountToRemove.map(nameToRemove) ?? ""))
        }
    }

    // MARK: Accounts (outside List — avoids row-level highlight on long press)

    /// Other servers of the signed-in user and the other saved users, right under the
    /// profile header (which already shows the active account). Hidden when there is
    /// nothing else to switch to.
    private var switchableGroups: [UserGroup] {
        userGroups.filter { $0.userId != appState.userId || $0.accounts.count > 1 }
    }

    /// One of several addresses is called by its own name: the person stays.
    private func nameToRemove(_ account: SavedAccount) -> String {
        appState.savedAccounts.filter { $0.userId == account.userId }.count > 1 ? account.displayLabel : account.username
    }

    private struct UserGroup: Identifiable {
        let userId: String
        let username: String
        let accounts: [SavedAccount]
        var id: String { userId }
    }

    private var userGroups: [UserGroup] {
        var seen = Set<String>()
        var groups: [UserGroup] = []
        for account in appState.savedAccounts {
            guard !seen.contains(account.userId) else { continue }
            seen.insert(account.userId)
            let userAccounts = appState.savedAccounts.filter { $0.userId == account.userId }
            groups.append(UserGroup(userId: account.userId, username: account.username, accounts: userAccounts))
        }
        return groups
    }

    @ViewBuilder
    private func userGroupRow(_ group: UserGroup) -> some View {
        let isCurrentUser = group.userId == appState.userId

        VStack(alignment: .leading, spacing: 0) {
            // User header (the active user is already in the profile header above)
            if !isCurrentUser {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(isCurrentUser ? AnyShapeStyle(JGColor.brandGradient) : AnyShapeStyle(Color.white.opacity(0.12)))
                        .frame(width: 36, height: 36)
                    Text(group.username.prefix(1).uppercased())
                        .font(.headline.bold())
                        .foregroundStyle(isCurrentUser ? .white : .secondary)
                }

                Text(group.username)
                    .font(.subheadline.weight(.semibold))

                if isCurrentUser {
                    Text(String(localized: "Active", bundle: AppState.currentBundle))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }

                Spacer()
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 4)
            }

            // Server rows indented under user
            VStack(spacing: 0) {
                ForEach(group.accounts) { account in
                    serverRow(account)
                }
            }
            .padding(.leading, isCurrentUser ? 0 : 52)
        }

    }

    @ViewBuilder
    private func serverRow(_ account: SavedAccount) -> some View {
        let isActive = account.id == "\(appState.userId)@\(appState.serverURL)"

        Button {
            if !isActive { _ = withAnimation { appState.switchAccount(account) } }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                    .font(.body)

                VStack(alignment: .leading, spacing: 1) {
                    Text(account.displayLabel)
                        .font(.subheadline)
                        .foregroundStyle(isActive ? .primary : .secondary)
                    Text(account.serverURL)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button { editAliasAccount = account } label: {
                Label(String(localized: "Edit Label", bundle: AppState.currentBundle), systemImage: "tag")
            }
            Button(role: .destructive) { accountToRemove = account } label: {
                Label(String(localized: "Remove", bundle: AppState.currentBundle), systemImage: "trash")
            }
        }
    }


}

// MARK: - Quick Connect View

struct QuickConnectView: View {
    /// true when shown as a compact sheet from Settings instead of a pushed page.
    var asSheet = false
    @EnvironmentObject private var appState: AppState
    @FocusState private var codeFocused: Bool
    @State private var quickConnectCode = ""
    @State private var quickConnectAuthorizing = false
    @State private var quickConnectSuccess = false
    @State private var quickConnectError: String?

    var body: some View {
        if asSheet { sheetBody } else { pageBody }
    }

    /// Same look as the server-entry form on the welcome screen (shared Auth* components).
    private var sheetBody: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "Quick Connect", bundle: AppState.currentBundle))
                    .font(.title2.bold())
                Text(String(localized: "Enter the code shown on the device you want to authorize.", bundle: AppState.currentBundle))
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.5))
            }
            .padding(.horizontal, 4)

            AuthFormCard(header: String(localized: "Quick Connect Code", bundle: AppState.currentBundle)) {
                VStack(spacing: 14) {
                    AuthInputField(icon: "bolt.fill", chip: "code", placeholder: "000000",
                                   text: $quickConnectCode, keyboard: .numberPad, monospaced: true,
                                   isError: quickConnectError != nil, isFocused: codeFocused)
                        .focused($codeFocused)
                        .onChange(of: quickConnectCode) { _, _ in quickConnectError = nil }

                    if let error = quickConnectError {
                        AuthErrorLine(message: error)
                    }

                    AuthPrimaryButton(title: String(localized: "Authorize", bundle: AppState.currentBundle),
                                      systemImage: "checkmark.shield",
                                      isLoading: quickConnectAuthorizing,
                                      isDone: quickConnectSuccess,
                                      isEnabled: !quickConnectCode.isEmpty) {
                        codeFocused = false
                        Task { await authorizeQuickConnect() }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 28)
        .padding(.bottom, 24)
        .onAppear { codeFocused = true }
    }

    private var pageBody: some View {
        List {
        Group {
            Section {
                HStack(spacing: 12) {
                    TextField(String(localized: "Quick Connect Code", bundle: AppState.currentBundle), text: $quickConnectCode)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.plain)
                        .disabled(quickConnectAuthorizing)

                    if quickConnectAuthorizing {
                        ProgressView().scaleEffect(0.8)
                    } else if quickConnectSuccess {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(JGColor.success)
                            .accessibilityLabel(Text(String(localized: "Done", bundle: AppState.currentBundle)))
                    } else {
                        Button {
                            Task { await authorizeQuickConnect() }
                        } label: {
                            Text(String(localized: "Authorize", bundle: AppState.currentBundle))
                                .font(.subheadline.weight(.medium))
                        }
                        .disabled(quickConnectCode.isEmpty)
                    }
                }

                if let error = quickConnectError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(JGColor.danger)
                }
            } footer: {
                Text(String(localized: "Enter the code shown on the device you want to authorize.", bundle: AppState.currentBundle))
            }
        }
        }
        .settingsList()
        .navigationTitle(String(localized: "Quick Connect", bundle: AppState.currentBundle))
        .toolbar(.hidden, for: .tabBar)
    }

    private func authorizeQuickConnect() async {
        quickConnectError = nil
        quickConnectSuccess = false
        quickConnectAuthorizing = true
        defer { quickConnectAuthorizing = false }

        do {
            try await JellyfinAPI.shared.quickConnectAuthorize(
                serverURL: appState.serverURL,
                code: quickConnectCode,
                token: appState.token
            )
            quickConnectSuccess = true
            quickConnectCode = ""
            Task {
                try? await Task.sleep(for: .seconds(3))
                quickConnectSuccess = false
            }
        } catch JellyfinAPIError.serverError(let status) where status == 404 || status == 400 {
            // The server answers 404 for a code it does not know (mistyped or expired).
            quickConnectError = String(localized: "Invalid or expired code. Check it and try again.",
                                       bundle: AppState.currentBundle)
        } catch let error as JellyfinAPIError {
            quickConnectError = error.errorDescription
        } catch {
            quickConnectError = error.localizedDescription
        }
    }
}

// MARK: - Playback Settings

struct PlaybackSettingsView: View {
    @EnvironmentObject private var appState: AppState

    /// A toggle, because a picker's menu shows no second line under its choices.
    private func interface(_ name: String, engine: PlayerEngine) -> some View {
        let isOn = (appState.playerEngine == .apple) == (engine == .apple)
        return Toggle(isOn: Binding { isOn } set: { _ in
            if !isOn { withAnimation { appState.playerEngine = engine } }
        }) {
            Text(name)
            if engine == .automatic { Text(String(localized: "Recommended", bundle: AppState.currentBundle)) }
        }
    }

    private var playerNote: String {
        switch appState.playerEngine {
        case .automatic, .apple: String(localized: "AVPlayer, or KSPlayer for what it can't play. The server converts some audio formats.", bundle: AppState.currentBundle)
        case .ksPlayer: String(localized: "Plays almost every audio format without conversion.", bundle: AppState.currentBundle)
        case .vlc: String(localized: "Plays almost every audio format without conversion. Some HDR formats aren't supported.", bundle: AppState.currentBundle)
        }
    }

    var body: some View {
        List {
        Group {
            Section {
                Menu {
                    interface("JellyGo", engine: .automatic)
                    interface("Apple", engine: .apple)
                } label: {
                    HStack {
                        Text(String(localized: "Interface", bundle: AppState.currentBundle)).foregroundStyle(Color.primary)
                        Spacer()
                        Text(appState.playerEngine.interfaceName)
                        Image(systemName: "chevron.up.chevron.down").font(.footnote)
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(.rect)
                }
                .tint(.secondary)
            } footer: {
                if appState.playerEngine == .apple { Text(String(localized: "The server converts what AVPlayer can't play.", bundle: AppState.currentBundle)) }
            }
            if appState.playerEngine != .apple {
                Section {
                    Picker(String(localized: "Player", bundle: AppState.currentBundle), selection: $appState.playerEngine) {
                        HStack(spacing: 8) {
                            Text(String(localized: "Auto", bundle: AppState.currentBundle))
                            Text(String(localized: "Recommended", bundle: AppState.currentBundle))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.white.opacity(0.1), in: .capsule)
                        }
                        .tag(PlayerEngine.automatic)
                        Text("KSPlayer").tag(PlayerEngine.ksPlayer)
                        Text("VLC").tag(PlayerEngine.vlc)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text(String(localized: "Player", bundle: AppState.currentBundle))
                } footer: {
                    Text(playerNote)
                }
            }
            if appState.playerEngine == .automatic || appState.playerEngine == .ksPlayer {
                Section {
                    Picker(String(localized: "Ambient Light", bundle: AppState.currentBundle),
                           selection: $appState.ambientLight) {
                        ForEach(AmbientLightMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text(String(localized: "Ambient Light", bundle: AppState.currentBundle))
                } footer: {
                    Text(String(localized: "Fills the black bars beside the video with the colours at the edges of the picture.", bundle: AppState.currentBundle))
                }
            }
        }
        }
        .settingsList()
        .navigationTitle(String(localized: "Playback", bundle: AppState.currentBundle))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Quality Settings

/// One quality on Wi-Fi, another on a metered network (mobile data, a phone's hotspot).
struct QualitySettingsView: View {
    @EnvironmentObject private var appState: AppState

    private func picker(_ selection: Binding<VideoQuality>) -> some View {
        Picker(String(localized: "Quality", bundle: AppState.currentBundle), selection: selection) {
            ForEach(VideoQuality.allCases) { Text($0.displayName).tag($0) }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    var body: some View {
        List {
            Section(String(localized: "Wi-Fi", bundle: AppState.currentBundle)) {
                picker($appState.defaultVideoQuality)
            }
            Section {
                picker($appState.cellularVideoQuality)
            } header: {
                Text(String(localized: "Mobile Data", bundle: AppState.currentBundle))
            } footer: {
                Text(String(localized: "Also used on a phone's hotspot. Auto lets the server pick what this device can play; a lower limit saves data.", bundle: AppState.currentBundle))
            }
        }
        .settingsList()
        .navigationTitle(String(localized: "Quality", bundle: AppState.currentBundle))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Audio & Subtitle Settings

struct AudioSubtitleSettingsView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        List {
        Group {
            Section(String(localized: "Audio", bundle: AppState.currentBundle)) {
                LanguagePicker(
                    label: "Preferred Language",
                    selection: $appState.preferredAudioLanguage,
                    includeOff: false
                )
            }

            Section(String(localized: "Subtitles", bundle: AppState.currentBundle)) {
                Toggle(String(localized: "Enable by Default", bundle: AppState.currentBundle), isOn: $appState.subtitlesEnabledByDefault)

                if appState.subtitlesEnabledByDefault {
                    LanguagePicker(
                        label: "Preferred Language",
                        selection: $appState.preferredSubtitleLanguage,
                        includeOff: false
                    )
                    LanguagePicker(
                        label: "Secondary Language",
                        selection: $appState.secondarySubtitleLanguage,
                        includeOff: true
                    )
                }

                NavigationLink(String(localized: "Subtitle Appearance", bundle: AppState.currentBundle)) {
                    SubtitleAppearanceView()
                        .environmentObject(appState)
                }
            }
        }
        }
        .settingsList()
        .navigationTitle(String(localized: "Audio & Subtitles", bundle: AppState.currentBundle))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - App Settings

struct AppSettingsView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        List {
        Group {
            Section(String(localized: "Language Settings", bundle: AppState.currentBundle)) {
                AppLanguagePicker(selection: $appState.appLanguage)
            }
        }
        }
        .settingsList()
        .navigationTitle(String(localized: "App Language", bundle: AppState.currentBundle))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - About Settings

struct AboutSettingsView: View {
    private var appVersion: String {
        return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    var body: some View {
        List {
        Group {
            Section {
                LabeledContent(String(localized: "Version", bundle: AppState.currentBundle), value: appVersion)
                    .foregroundStyle(.secondary)
            }
            Section {
                Link(destination: URL(string: "https://jellyfin.org")!) {
                    Label(String(localized: "Jellyfin Project", bundle: AppState.currentBundle), systemImage: "link")
                }
            }
        }
        }
        .settingsList()
        .navigationTitle(String(localized: "About", bundle: AppState.currentBundle))
        .navigationBarTitleDisplayMode(.inline)
    }
}


// MARK: - Home Sections Settings

struct HomeSectionsSettingsView: View {
    @EnvironmentObject private var appState: AppState

    private func isShown(_ section: HomeSection) -> Binding<Bool> {
        switch section {
        case .continueWatching: $appState.showContinueWatching
        case .nextUp: $appState.showNextUp
        case .latestMovies: $appState.showLatestMovies
        case .latestShows: $appState.showLatestShows
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(appState.homeSectionOrder) { section in
                    Toggle(section.title, isOn: isShown(section))
                }
                .onMove { appState.homeSectionOrder.move(fromOffsets: $0, toOffset: $1) }
            } footer: {
                Text(String(localized: "Choose which sections appear on the home screen. Drag them to change their order.", bundle: AppState.currentBundle))
            }
        }
        // Shows the handles; the switches keep working.
        .environment(\.editMode, .constant(.active))
        .settingsList()
        .navigationTitle(String(localized: "Home Screen", bundle: AppState.currentBundle))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Storage Settings

/// Settings ▸ Downloads: the tab switch first, then everything that belongs to downloads.
struct StorageSettingsView: View {
    /// true on the Home stack, where the list of downloads is a path value (see `SettingsRoute`).
    var pathBased = false
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var dm = DownloadManager.shared
    @State private var showDeleteAllAlert = false

    private func loc(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: AppState.currentBundle)
    }

    /// Total size, with a bar split into films and series.
    private var contentCard: some View {
        let films = dm.downloads.filter { !$0.isEpisode }.reduce(Int64(0)) { $0 + ($1.fileSize ?? 0) }
        let series = dm.downloads.filter(\.isEpisode).reduce(Int64(0)) { $0 + ($1.fileSize ?? 0) }
        let total = films + series
        return VStack(alignment: .leading, spacing: 10) {
            Text(total > 0 ? total.sizeText : loc("No downloads"))
            if total > 0 {
                GeometryReader { g in
                    HStack(spacing: 2) {
                        Capsule().fill(.green).frame(width: max(4, g.size.width * CGFloat(films) / CGFloat(total)))
                        Capsule().fill(.green.opacity(0.45))
                    }
                }
                .frame(height: 6)
                Text("\(loc("Movies")) \(films.sizeText) · \(loc("Series")) \(series.sizeText)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    var body: some View {
        List {
            Section {
                Toggle(loc("Downloads Tab"), isOn: $appState.showDownloadsTab)
            } footer: {
                Text(loc("Shows Downloads as a tab at the bottom of the screen."))
            }

            Section(loc("Downloaded Content")) {
                if pathBased {
                    NavigationLink(value: SettingsRoute.downloads) { contentCard }
                } else {
                    NavigationLink { DownloadsView(embedded: true) } label: { contentCard }
                }
            }

            Section {
                Toggle(loc("Download over Mobile Data"), isOn: $appState.downloadOverCellular)
            } footer: {
                Text(loc("When off, downloads wait for Wi-Fi."))
            }

            if !dm.downloads.isEmpty {
                Section {
                    Button(loc("Delete All"), role: .destructive) { showDeleteAllAlert = true }
                }
            }
        }
        .settingsList()
        .navigationTitle(loc("Downloads"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .alert(loc("Delete All"), isPresented: $showDeleteAllAlert) {
            Button(loc("Delete"), role: .destructive) { dm.deleteAllDownloads() }
            Button(loc("Cancel"), role: .cancel) {}
        }
    }
}

// MARK: - Alias Edit Sheet

struct AliasEditSheet: View {
    let account: SavedAccount
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var alias: String

    private var host: String { URL(string: account.serverURL)?.host ?? account.serverURL }

    init(account: SavedAccount) {
        self.account = account
        _alias = State(initialValue: account.alias ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(String(localized: "e.g. Home, Remote, VPN…", bundle: AppState.currentBundle), text: $alias)
                        .autocorrectionDisabled()
                } header: {
                    Text(host)
                } footer: {
                    Text(String(localized: "Shown in the account menu. Leave empty to use the server address.", bundle: AppState.currentBundle))
                }
            }
            .navigationTitle(String(localized: "Edit Label", bundle: AppState.currentBundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "Cancel", bundle: AppState.currentBundle)) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Save", bundle: AppState.currentBundle)) {
                        appState.updateAlias(alias, forAccountId: account.id)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

// MARK: - Language Picker

// MARK: - Media Language Picker (for audio/subtitle track preference)

private struct LanguagePicker: View {
    let label: LocalizedStringKey
    @Binding var selection: String
    let includeOff: Bool

    private static let codes = ["ara", "aze", "chi", "dan", "nld", "eng", "per", "fra", "deu", "ita", "jpn", "kor", "pol", "por",
                                "rus", "spa", "swe", "tur", "ukr"]

    /// "German (Deutsch)" in the app's language, in its alphabetical order.
    private var languages: [(name: String, code: String)] {
        func name(_ code: String, in locale: Locale) -> String {
            (locale.localizedString(forLanguageCode: code) ?? code).capitalized(with: locale)
        }
        let locale = AppState.textLocale
        return Self.codes.map { code in
            let here = name(code, in: locale), own = name(code, in: Locale(identifier: code))
            return (here == own ? here : "\(here) (\(own))", code)
        }.sorted { $0.0.compare($1.0, locale: locale) == .orderedAscending }
    }

    var body: some View {
        Picker(label, selection: $selection) {
            if includeOff {
                Text(String(localized: "Off", bundle: AppState.currentBundle)).tag("off")
            }
            Text(String(localized: "System Default", bundle: AppState.currentBundle)).tag("")
            ForEach(languages, id: \.code) { lang in
                Text(verbatim: lang.name).tag(lang.code)
            }
        }
        .tint(.secondary)   // values grey, like every other value in Settings
    }
}

// MARK: - App UI Language Picker

private struct AppLanguagePicker: View {
    @Binding var selection: String

    private let uiLanguages: [(name: String, code: String)] = [
        ("", ""),
        ("Azərbaycan dili", "az"),
        ("Dansk", "da"),
        ("Deutsch", "de"),
        ("English", "en"),
        ("Español", "es"),
        ("Français", "fr"),
        ("Italiano", "it"),
        ("日本語", "ja"),
        ("한국어", "ko"),
        ("Nederlands", "nl"),
        ("Português", "pt"),
        ("Русский", "ru"),
        ("Svenska", "sv"),
        ("Türkçe", "tr"),
        ("Українська", "uk"),
        ("فارسی", "fa"),
        ("العربية", "ar"),
        ("中文", "zh"),
    ]

    var body: some View {
        Picker(String(localized: "App Language", bundle: AppState.currentBundle), selection: $selection) {
            ForEach(uiLanguages, id: \.code) { lang in
                Text(verbatim: lang.code.isEmpty ? String(localized: "System Default", bundle: AppState.currentBundle) : lang.name).tag(lang.code)
            }
        }
        .tint(.secondary)
    }
}

// MARK: - Subtitle Appearance View

struct SubtitleAppearanceView: View {
    @EnvironmentObject private var appState: AppState

    private var previewFontSize: CGFloat {
        switch appState.subtitleFontSize {
        case 25: return 14
        case 15: return 22
        case 10: return 28
        default: return 18
        }
    }

    private var previewColor: Color {
        appState.subtitleColor == "yellow" ? .yellow : .white
    }

    var body: some View {
        List {
        Group {
            // Preview
            Section {
                ZStack {
                    LinearGradient(
                        colors: [Color(white: 0.35), Color(white: 0.18)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: 180)
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                    VStack(spacing: 0) {
                        Spacer()
                        VStack(spacing: previewFontSize * (appState.subtitleLineSpacing - 1.0)) {
                            subtitleLine("The quick brown fox jumps")
                            subtitleLine("over the lazy dog.")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .background(
                            appState.subtitleBackgroundEnabled
                                ? Color.black.opacity(appState.subtitleBackgroundOpacity)
                                : Color.clear
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .padding(.bottom, appState.subtitleBottomPadding * 0.4)
                    }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            } header: {
                Text(String(localized: "Preview", bundle: AppState.currentBundle))
            }

            // Font Size
            Section(String(localized: "Font Size", bundle: AppState.currentBundle)) {
                Picker(String(localized: "Size", bundle: AppState.currentBundle), selection: $appState.subtitleFontSize) {
                    Text(String(localized: "Small", bundle: AppState.currentBundle)).tag(25)
                    Text(String(localized: "Medium", bundle: AppState.currentBundle)).tag(20)
                    Text(String(localized: "Large", bundle: AppState.currentBundle)).tag(15)
                    Text(String(localized: "Extra Large", bundle: AppState.currentBundle)).tag(10)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            // Style
            Section(String(localized: "Style", bundle: AppState.currentBundle)) {
                Toggle(String(localized: "Bold", bundle: AppState.currentBundle), isOn: $appState.subtitleBold)

                Picker(String(localized: "Color", bundle: AppState.currentBundle), selection: $appState.subtitleColor) {
                    Text(String(localized: "White", bundle: AppState.currentBundle)).tag("white")
                    Text(String(localized: "Yellow", bundle: AppState.currentBundle)).tag("yellow")
                }
                .tint(.secondary)
            }

            // Background
            Section(String(localized: "Background", bundle: AppState.currentBundle)) {
                Toggle(String(localized: "Background", bundle: AppState.currentBundle), isOn: $appState.subtitleBackgroundEnabled)

                if appState.subtitleBackgroundEnabled {
                    HStack {
                        Text(String(localized: "Opacity", bundle: AppState.currentBundle))
                        Slider(value: $appState.subtitleBackgroundOpacity, in: 0.1...1.0, step: 0.05)
                        Text("\(Int(appState.subtitleBackgroundOpacity * 100))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }
            }

            // Layout
            Section(String(localized: "Layout", bundle: AppState.currentBundle)) {
                HStack {
                    Text(String(localized: "Line Spacing", bundle: AppState.currentBundle))
                    Slider(value: $appState.subtitleLineSpacing, in: 0.8...2.0, step: 0.1)
                    Text(String(format: "%.1fx", appState.subtitleLineSpacing))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }

                HStack {
                    Text(String(localized: "Bottom Offset", bundle: AppState.currentBundle))
                    Slider(value: $appState.subtitleBottomPadding, in: 10...120, step: 5)
                    Text("\(Int(appState.subtitleBottomPadding))pt")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
            }
        }
        }
        .settingsList()
        .navigationTitle(String(localized: "Subtitle Appearance", bundle: AppState.currentBundle))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
    }

    private func subtitleLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: previewFontSize, weight: appState.subtitleBold ? .bold : .medium))
            .foregroundStyle(previewColor)
            .shadow(color: .black, radius: 2, x: 0, y: 1)
            .multilineTextAlignment(.center)
    }
}

#Preview {
    HomeView()
        .environmentObject(AppState())
}


/// The search tab's role. iOS 26 gives a `.search` tab its own round slot. iOS 27 does so only
/// when selecting it also activates the field (and so brings up the keyboard); `.prominent`
/// gives it the slot without that, and the field opens only when tapped.
private var searchTabRole: TabRole {
    if #available(iOS 27, *), !AppDelegate.isPad { return .prominent }
    return .search
}
