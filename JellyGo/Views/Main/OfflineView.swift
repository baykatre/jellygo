import SwiftUI

struct OfflineView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var dm: DownloadManager
    @State private var heroPlayItem: JellyfinItem?
    @State private var autoPlayItem: JellyfinItem?
    @State private var showSettings = false
    @State private var heroPullDown: CGFloat = 0
    @State private var offlinePath = NavigationPath()
    @State private var showOverlay = true

    // MARK: - Computed Data

    private var allItems: [JellyfinItem] {
        dm.downloads.map { dl in
            DownloadManager.loadItemDetails(itemId: dl.id) ?? dl.toJellyfinItem()
        }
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
                let item = DownloadManager.loadItemDetails(itemId: dl.id) ?? dl.toJellyfinItem()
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
        dm.downloads.compactMap { dl -> JellyfinItem? in
            let pos = LocalPlaybackStore.position(for: dl.id)
            guard pos > 2 else { return nil }
            let item = DownloadManager.loadItemDetails(itemId: dl.id) ?? dl.toJellyfinItem()
            // Skip if fully watched
            if item.userData?.played == true { return nil }
            return item
        }
        .sorted { a, b in
            // Most recently watched first (higher position = more recent activity, rough heuristic)
            (a.userData?.playbackPositionTicks ?? 0) > (b.userData?.playbackPositionTicks ?? 0)
        }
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
                let item = DownloadManager.loadItemDetails(itemId: ep.id) ?? ep.toJellyfinItem()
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
                let item = DownloadManager.loadItemDetails(itemId: dl.id) ?? dl.toJellyfinItem()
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
    }

    private var offlineHomeTab: some View {
        NavigationStack(path: $offlinePath) {
            Group {
                if dm.downloads.isEmpty {
                    ContentUnavailableView {
                        Label(String(localized: "No Downloads", bundle: AppState.currentBundle), systemImage: "wifi.slash")
                    } description: {
                        Text(String(localized: "You're offline. Download content while connected to browse here.", bundle: AppState.currentBundle))
                    }
                } else {
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 0) {

                            // Hero Banner
                            if !featuredItems.isEmpty {
                                HeroBannerView(
                                    items: featuredItems,
                                    serverURL: appState.serverURL,
                                    pullDown: heroPullDown,
                                    viewportSize: viewportSize,
                                    onPlay: { item in
                                        offlinePath.append(item)
                                    },
                                )
                            }

                            // Content sections
                            VStack(alignment: .leading, spacing: 32) {
                                if !continueWatching.isEmpty {
                                    continueWatchingSection
                                }
                                if !nextUp.isEmpty {
                                    nextUpSection
                                }
                                ForEach(contentSections, id: \.type) { section in
                                    contentSection(title: section.title, items: section.items)
                                }
                            }
                            .padding(.top, 28)
                            .padding(.bottom, 40)
                        }
                    }
                    .ignoresSafeArea(edges: .top)
                    .scrollEdgeEffectHidden(true, for: .top)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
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
            .navigationBarHidden(true)
            .overlay(alignment: .top) {
                HStack {
                    if horizontalSizeClass != .regular {
                        Text(String(localized: "Home", bundle: AppState.currentBundle))
                            .font(.largeTitle.bold())
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.6), radius: 3, x: 0, y: 1)
                    }

                    Spacer()

                    offlineBadge
                        .onTapGesture {
                            if horizontalSizeClass == .regular { showIPadSettings = true } else { showSettings = true }
                        }
                }
                .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 20)
                .padding(.top, horizontalSizeClass == .regular ? 8 : 4)
                .frame(minHeight: 44)
                .opacity(showOverlay ? 1 : 0)
                .offset(y: showOverlay ? 0 : -20)
            }
            .sheet(isPresented: $showIPadSettings) {
                IPadSettingsSheetView()
                    .environmentObject(appState)
                    .environmentObject(dm)
            }
            .navigationDestination(isPresented: $showSettings) {
                SettingsView()
            }
            .navigationDestination(for: JellyfinItem.self) { item in
                ItemDetailView(item: item, isFromDownloads: true)
            }
            .navigationDestination(item: $autoPlayItem) { item in
                ItemDetailView(item: item, isFromDownloads: true, autoPlay: true)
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
    }

    // MARK: - User Profile Badge

    private var offlineBadge: some View {
        HStack(spacing: 10) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(appState.username)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 3, x: 0, y: 1)

                HStack(spacing: 5) {
                    Image(systemName: "wifi.slash")
                        .font(.system(size: 9, weight: .bold))
                    Text(String(localized: "Offline", bundle: AppState.currentBundle))
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(JGColor.warning)
                .shadow(color: .black.opacity(0.6), radius: 3, x: 0, y: 1)
            }

            avatarCircle
        }
        .fixedSize()
    }

    private var avatarCircle: some View {
        Group {
            if let localURL = DownloadManager.localUserAvatarURL(userId: appState.userId) {
                AsyncImage(url: localURL) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable()
                            .scaledToFill()
                            .frame(width: 48, height: 48)
                            .clipShape(Circle())
                    default:
                        avatarFallback
                    }
                }
            } else {
                avatarFallback
            }
        }
    }

    private var avatarFallback: some View {
        Circle()
            .fill(.white.opacity(0.25))
            .frame(width: 48, height: 48)
            .overlay {
                Text(appState.username.prefix(1).uppercased())
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
            }
    }

    // MARK: - Sections

    private var continueWatchingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "\(String(localized: "Continue Watching", bundle: AppState.currentBundle))")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(continueWatching) { item in
                        Button {
                            autoPlayItem = item
                        } label: {
                            BackdropCardView(item: item, serverURL: appState.serverURL, showPlayOverlay: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private var nextUpSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "\(String(localized: "Next Up", bundle: AppState.currentBundle))")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(nextUp) { item in
                        Button {
                            autoPlayItem = item
                        } label: {
                            BackdropCardView(item: item, serverURL: appState.serverURL, showPlayOverlay: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func contentSection(title: String, items: [JellyfinItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: LocalizedStringKey(title))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(items) { item in
                        NavigationLink(value: item) {
                            PosterCardView(item: item, serverURL: appState.serverURL)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }
}
