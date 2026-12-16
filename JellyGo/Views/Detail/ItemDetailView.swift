import SwiftUI
import UIKit

private enum DownloadPopoverStep: Identifiable {
    case scope, quality, audio, progress
    var id: Int { hashValue }
}

struct ItemDetailView: View {
    let item: JellyfinItem
    @State var isFromDownloads: Bool = false
    var autoPlay: Bool = false

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var dm: DownloadManager
    @StateObject private var vm = ItemDetailViewModel()
    @State private var activeItem: JellyfinItem
    /// What the player cover shows. The quality travels inside it: the cover's content was
    /// built from a stale snapshot of a separate `playQualityOverride` state (nil), so the
    /// long-press quality choice reached the player only after it had started loading.
    private struct PlayRequest: Identifiable {
        let item: JellyfinItem
        let quality: VideoQuality?
        var id: String { item.id }
    }
    @State private var playRequest: PlayRequest?
    @State private var selectedSeason: JellyfinItem?
    @State private var downloadPopoverStep: DownloadPopoverStep? = nil
    @State private var pendingDownloadSeason = false
    @State private var showDeleteConfirm = false
    @State private var downloadedEpisodeTarget: String? = nil
    @State private var showDeleteAllDownloads = false
    /// "Downloads" chip beside the season picker: only the episodes on this device.
    @State private var downloadsOnly = false
    @Environment(\.dismiss) private var dismiss
    @State private var overviewExpanded = false
    @State private var episodeDeleteTarget: JellyfinItem? = nil
    @State private var pendingQuality: (label: String, bitrate: Int?)? = nil
    @State private var selectedAudioStreamIndex: Int? = nil
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var viewportSize: CGSize = .zero
    private var isWide: Bool { horizontalSizeClass == .regular }
    private var sectionInset: CGFloat { isWide ? 36 : 16 }
    private var backdropHeight: CGFloat {
        if isWide {
            let width = viewportSize.width > 0 ? viewportSize.width : 820
            let widthBased = min(max(width * 0.50, 480), 620)
            let heightCap = viewportSize.height > 0 ? viewportSize.height * 0.58 : 600
            return max(min(widthBased, heightCap), 460)
        }
        // Standard iPhone (874pt+) stays at 680pt; shorter foldable outer screens (e.g. iPhone Duo 678pt)
        // scale down so seasons/episodes peek cleanly below the hero.
        return viewportSize.height > 0 ? min(680, max((viewportSize.height * 0.80).rounded(), 480)) : 680
    }
    private var imageHeight: CGFloat {
        isWide ? backdropHeight : (backdropHeight * (520.0 / 680.0)).rounded()
    }
    @State private var backdropDominantColor: Color = JGColor.placeholder
    @State private var ambientPalette: AmbientPalette?
    @State private var ambientOwner = UUID()
    /// Set when the page was opened from a view that announced itself as the zoom source.
    @State private var zoomSourceId: String?
    @State private var showPlayQualityDialog = false
    /// The current press on the play button turned into a long press (menu).
    @State private var playLongPressed = false
    @State private var isStartingPlayback = false
    private let qualities: [(label: String, bitrate: Int?)] = [
        ("Direct",  nil),
        ("1080p",   8_000_000),
        ("720p",    4_000_000),
        ("480p",    2_000_000),
    ]

    init(item: JellyfinItem, isFromDownloads: Bool = false, autoPlay: Bool = false) {
        self.item = item
        self.isFromDownloads = isFromDownloads
        _downloadsOnly = State(initialValue: isFromDownloads)
        self.autoPlay = autoPlay
        _activeItem = State(initialValue: item)
        _zoomSourceId = State(initialValue: ZoomContext.sourceId(for: item.id))
    }

    private var displayItem: JellyfinItem { vm.fullItem ?? activeItem }

    /// Tracks read from the downloaded file of `activeItem` (see `DownloadedMediaProbe`).
    @State private var downloadedMedia: DownloadedMediaProbe.Info?
    private var localMedia: DownloadedMediaProbe.Info? {
        downloadedMedia?.itemId == activeItem.id ? downloadedMedia : nil
    }
    /// Changes when `activeItem` changes or its download appears, is replaced or removed.
    private var localMediaKey: String {
        let dl = dm.downloads.first { $0.id == activeItem.id }
        return "\(activeItem.id)|" + (dl.map { "\($0.quality)|\($0.fileSize ?? 0)" } ?? "-")
    }

    @State private var detailScrollProxy: ScrollViewProxy?
    /// The hero has scrolled away: from here the bar area softens what passes under it.
    @State private var scrolledPastHero = false
    /// Season chosen while prefetching (see `DetailPrefetchStore`).
    @State private var prefetchedSeasonId: String?
    @State private var backdropUIImage: UIImage?

    var body: some View {
        ScrollViewReader { scrollProxy in
        detailScrollView
        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            if newSize.width > 0, newSize.height > 0,
               abs(newSize.width - viewportSize.width) > 1 || abs(newSize.height - viewportSize.height) > 1 {
                viewportSize = newSize
            }
        }
        .overlay {
            if overviewExpanded, let overview = activeItem.overview ?? displayItem.overview {
                overviewPopup(overview)
                    .transition(.opacity)
            }
        }
        .fullScreenCover(item: $playRequest, onDismiss: {
            appState.isPlayerActive = false
            AppDelegate.orientationLock = .portrait
            PlayerContainerView.rotate(to: .portrait)
            Task { await vm.load(item: item, appState: appState) }
        }) { request in
            let ep = request.item
            let localURL = dm.downloads.first(where: { $0.id == ep.id })
                .flatMap { item -> URL? in
                    guard let url = item.localURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
                    return url
                }
            PlayerContainerView(item: ep, localURL: localURL, qualityOverride: request.quality)
                .environmentObject(appState)
                .onAppear { appState.isPlayerActive = true }
        }
        .task {
            // From Downloads with a connection: the normal page, the chip keeps it to what's downloaded.
            // Only without a connection is the page built from the downloads alone.
            if isFromDownloads, NetworkMonitor.shared.isConnected,
               !appState.manualOffline, !appState.serverUnreachable {
                isFromDownloads = false
            }
            let isOffline = isFromDownloads || appState.manualOffline || appState.serverUnreachable

            if isOffline {
                // Offline / Downloads: skip API, build from local downloads immediately
                if item.isSeries {
                    vm.buildOfflineData(from: dm.downloads, seriesId: item.id)
                } else if item.isEpisode, let seriesId = item.seriesId {
                    vm.buildOfflineData(from: dm.downloads, seriesId: seriesId)
                }
                // Still load cached details for movies/episodes
                if let cached = DownloadManager.loadItemDetails(itemId: item.id) {
                    vm.fullItem = cached
                }
            } else if let snap = DetailPrefetchStore.shared.snapshot(for: item.id, appState: appState) {
                // Fetched ahead on Home: show it now, refresh quietly in the background.
                vm.apply(snap, item: item)
                prefetchedSeasonId = snap.bestSeasonId
                Task { await vm.load(item: item, appState: appState) }
            } else {
                await vm.load(item: item, appState: appState)
                if item.isSeries && vm.seasons.isEmpty {
                    vm.buildOfflineData(from: dm.downloads, seriesId: item.id)
                }
            }

            if item.isSeries {
                // Downloaded episodes: the one stopped halfway, else the first not yet watched,
                // else the last one — the same pick the Downloads list shows as "Continue"/"Up Next".
                let downloaded = dm.downloads
                    .filter { ($0.seriesId ?? $0.id) == item.id && $0.isEpisode }
                    .sorted {
                        ($0.seasonNumber ?? 0, $0.episodeNumber ?? 0) < ($1.seasonNumber ?? 0, $1.episodeNumber ?? 0)
                    }
                @MainActor func progress(_ dl: DownloadedItem) -> (position: Double, played: Bool) {
                    let details = DownloadManager.loadItemDetails(itemId: dl.id)
                    let total = Double(dl.runTimeTicks ?? details?.runTimeTicks ?? 0) / 10_000_000
                    let position = max(Double(details?.userData?.playbackPositionTicks ?? 0) / 10_000_000,
                                       LocalPlaybackStore.position(for: dl.id))
                    return (position, details?.userData?.played == true || (total > 0 && position >= total * 0.95))
                }
                let latestDownload = downloaded.first { let p = progress($0); return !p.played && p.position > 30 }
                    ?? downloaded.first { !progress($0).played }
                    ?? downloaded.last

                // The saved season number may not match the server's (a re-numbered season): then
                // find the season whose episode list holds the downloaded file.
                var targetSeason: JellyfinItem? = nil
                if let dl = latestDownload {
                    targetSeason = vm.seasons.first(where: { $0.indexNumber == dl.seasonNumber })
                    if targetSeason == nil, !isOffline {
                        for season in vm.seasons {
                            await vm.loadEpisodes(seasonId: season.id, appState: appState)
                            if vm.episodes[season.id]?.contains(where: { $0.id == dl.id }) == true {
                                targetSeason = season
                                break
                            }
                        }
                    }
                }
                if let dl = latestDownload, let targetSeason {
                    downloadedEpisodeTarget = dl.id
                    selectedSeason = targetSeason
                } else if !isOffline {
                    // Show first season immediately so the page isn't blank while bestSeasonToOpen searches
                    // (or the season prefetching already picked).
                    selectedSeason = vm.seasons.first(where: { $0.id == prefetchedSeasonId }) ?? vm.seasons.first
                    let season = await vm.bestSeasonToOpen(appState: appState)
                    if let season, season.id != selectedSeason?.id {
                        selectedSeason = season
                    }
                    if let sid = selectedSeason?.id, let ep = vm.resumeEpisode(seasonId: sid) {
                        activeItem = ep
                    }
                } else {
                    selectedSeason = vm.seasons.first
                }
            } else {
                selectedSeason = vm.seasons.first(where: { $0.indexNumber == item.parentIndexNumber })
                    ?? vm.seasons.first
                if let sid = selectedSeason?.id, !isOffline {
                    await vm.loadEpisodes(seasonId: sid, appState: appState)
                }
            }

            if autoPlay {
                await startPlayback()
            }
        }
        .onChange(of: selectedSeason) { _, newSeason in
            guard let sid = newSeason?.id else { return }
            Task {
                await vm.loadEpisodes(seasonId: sid, appState: appState)
                if let dlId = downloadedEpisodeTarget,
                   let ep = vm.episodes[sid]?.first(where: { $0.id == dlId }) {
                    activeItem = ep
                    downloadedEpisodeTarget = nil
                } else if item.isEpisode && newSeason?.indexNumber == item.parentIndexNumber {
                    activeItem = item
                } else if let ep = vm.resumeEpisode(seasonId: sid) {
                    activeItem = ep
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playbackStopped)) { _ in
            Task {
                guard NetworkMonitor.shared.isConnected else { return }

                // Invalidate cache so we get fresh data
                APICache.shared.invalidate(itemId: activeItem.id)
                if item.isSeries { APICache.shared.invalidate(itemId: item.id) }

                // Refresh current item details
                if let updated = try? await JellyfinAPI.shared.getItemDetails(
                    serverURL: appState.serverURL,
                    itemId: activeItem.id,
                    userId: appState.userId,
                    token: appState.token
                ) {
                    activeItem = updated
                    vm.fullItem = nil // force displayItem to use updated activeItem
                }

                // Refresh episodes list (progress bars)
                if let sid = selectedSeason?.id {
                    await vm.loadEpisodes(seasonId: sid, appState: appState, forceRefresh: true)
                }

                // Refresh series-level data (play button state)
                if item.isSeries {
                    await vm.load(item: item, appState: appState)
                }
            }
        }
        .task(id: localMediaKey) {
            guard let dl = dm.downloads.first(where: { $0.id == activeItem.id }),
                  DownloadedMediaProbe.needsProbe(dl) else {
                downloadedMedia = nil
                return
            }
            downloadedMedia = await DownloadedMediaProbe.info(for: dl)
        }
        .onAppear { detailScrollProxy = scrollProxy }
        }
    }

    // MARK: - Toolbar Content

    @ToolbarContentBuilder
    private var detailToolbarContent: some ToolbarContent {
        if isFromDownloads {
            if pageDownloads.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(role: .destructive) { showDeleteAllDownloads = true } label: {
                            Label(String(localized: "Delete All Downloads", bundle: AppState.currentBundle), systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .foregroundStyle(.white)
                    }
                }
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Task { await vm.toggleWatched(item: activeItem, appState: appState) }
                } label: {
                    Image(systemName: vm.isWatched ? "eye.fill" : "eye")
                        .foregroundStyle(.white)
                }
                Button {
                    Task { await vm.toggleFavorite(item: activeItem, appState: appState) }
                } label: {
                    Image(systemName: vm.isFavorite ? "heart.fill" : "heart")
                        .foregroundStyle(vm.isFavorite ? JGColor.brand : .white)
                }
            }
        }
    }

    /// Back, watched and favourite for a page opened from a Home card, drawn like the
    /// navigation bar's own glass buttons but as part of the page.
    private var cardTopBar: some View {
        GlassEffectContainer {
            HStack(alignment: .top) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(Text(String(localized: "Back", bundle: AppState.currentBundle)))

                Spacer()

                if isFromDownloads {
                    if pageDownloads.count > 1 {
                        Menu {
                            Button(role: .destructive) { showDeleteAllDownloads = true } label: {
                                Label(String(localized: "Delete All Downloads", bundle: AppState.currentBundle), systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .contentShape(.circle)
                        }
                        .glassEffect(.regular.interactive(), in: .circle)
                    }
                } else {
                    HStack(spacing: 0) {
                        Button {
                            Task { await vm.toggleWatched(item: activeItem, appState: appState) }
                        } label: {
                            Image(systemName: vm.isWatched ? "eye.fill" : "eye")
                                .foregroundStyle(.white)
                                .frame(width: 52, height: 44)
                                .contentShape(.rect)
                        }
                        Button {
                            Task { await vm.toggleFavorite(item: activeItem, appState: appState) }
                        } label: {
                            Image(systemName: vm.isFavorite ? "heart.fill" : "heart")
                                .foregroundStyle(vm.isFavorite ? JGColor.brand : .white)
                                .frame(width: 52, height: 44)
                                .contentShape(.rect)
                        }
                    }
                    .font(.system(size: 19, weight: .medium))
                    .buttonStyle(.plain)
                    .padding(.horizontal, 6)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
            }
        }
        .padding(.horizontal, 16)
    }

    // MARK: - Detail Scroll View

    private var detailScrollView: some View {
        ScrollView(showsIndicators: false) {
            scrollContent
        }
        .coordinateSpace(name: "detailScroll")
        .ignoresSafeArea(edges: .top)
        // Over the hero the picture stays clean; once text and buttons reach the top, a soft
        // fade keeps them from running under the clock and the buttons. Our own, not the bar's
        // edge effect: with the bar's background hidden iOS 26 draws none.
        .scrollEdgeEffectHidden(true, for: .top)
        .overlay(alignment: .top) {
            if scrolledPastHero {
                DetailTopFade().transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: scrolledPastHero)
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentOffset.y > max(220, viewportSize.height * 0.38)
        } action: { _, past in
            scrolledPastHero = past
        }
        .ambientPage()
        // On a page that grew out of a Home card the buttons sit on the page itself, not in
        // the navigation bar: dragged down, the card carries them along, while the bar would
        // switch to Home's (hidden) one and leave the card without them.
        .overlay(alignment: .top) {
            if zoomSourceId != nil { cardTopBar }
        }
        // A page that grew out of a Home card closes like one: dragged down from the top, the
        // whole page follows the finger as a card and, let go, zooms back into the card.
        .modifier(PullDownToClose(enabled: zoomSourceId != nil))
        .zoomDestination(zoomSourceId)
        .onAppear {
            AmbientStore.shared.detailDidAppear()
            if let ambientPalette { AmbientStore.shared.push(ambientPalette, owner: ambientOwner) }
        }
        .onDisappear {
            AmbientStore.shared.detailDidDisappear()
            AmbientStore.shared.pop(owner: ambientOwner)
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        // Home hides the bar. A page pushed from a list keeps it shown (a drag-to-close that is
        // taken back would otherwise leave it hidden); a card page draws its own buttons.
        .toolbarVisibility(zoomSourceId != nil ? .hidden : .visible, for: .navigationBar)
        .navigationTitle("")
        .toolbar { detailToolbarContent }
        .alert(String(localized: "Delete All Downloads", bundle: AppState.currentBundle), isPresented: $showDeleteAllDownloads) {
            Button(String(localized: "Delete All", bundle: AppState.currentBundle), role: .destructive) {
                for dl in pageDownloads { dm.deleteDownload(dl.id) }
                dismiss()
            }
            Button(String(localized: "Cancel", bundle: AppState.currentBundle), role: .cancel) {}
        } message: {
            let size = pageDownloads.compactMap(\.fileSize).reduce(0, +)
            Text(String(format: String(localized: "Remove %lld downloads (%@)?", bundle: AppState.currentBundle),
                        Int64(pageDownloads.count), size.sizeText))
        }
    }

    // MARK: - Scroll Content

    private var scrollContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 0).id("detailTop")
            ZStack(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                if isWide {
                    // Full-bleed widescreen backdrop on iPad (no mirrored reflection strip)
                    GeometryReader { geo in
                        backdropImage
                            .frame(width: geo.size.width, height: backdropHeight)
                            .clipped()
                    }
                    .frame(height: backdropHeight)
                } else {
                    // Reflection (behind original, bottom area)
                    GeometryReader { geo in
                        backdropImage
                            .frame(width: geo.size.width, height: imageHeight)
                            .clipped()
                            .scaleEffect(y: -1)
                            .offset(y: imageHeight)
                    }
                    .frame(height: backdropHeight)
                    .clipped()

                    // Original
                    GeometryReader { geo in
                        backdropImage
                            .frame(width: geo.size.width, height: imageHeight)
                            .clipped()
                    }
                    .frame(height: imageHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                }
                .frame(height: backdropHeight)
                // The picture lags behind as the page scrolls up. The pull-down stretch (below) is only
                // for pages pushed without a zoom: on one that grew out of a card, pulling down closes it.
                .modifier(HeroScrollEffect(kind: .parallax, enabled: true))

                backdropScrim
                }
                .frame(height: backdropHeight)
                .mask {
                    // Same recipe as the Home hero: picture, mirrored strip, blur and dark
                    // fade dissolve into the page background together (title/buttons stay solid).
                    LinearGradient(
                        stops: [.init(color: .white, location: 0), .init(color: .white, location: isWide ? 0.72 : 0.66),
                                .init(color: .clear, location: 1)],
                        startPoint: .top, endPoint: .bottom
                    )
                }
                .backgroundExtensionEffect()
                // Outside the mask, so the stretched picture is not cut at the hero's top edge.
                .modifier(HeroScrollEffect(kind: .stretch, enabled: zoomSourceId == nil))

                // Title + buttons overlay
                backdropOverlayContent
            }
            .frame(height: backdropHeight)
            Color.clear.frame(height: isWide ? 28 : 24)
            mainContent
            Color.clear.frame(height: 100)
        }
    }

    // MARK: - Backdrop Image

    private var backdropImage: some View {
        let backdropId = activeItem.isEpisode ? (activeItem.seriesId ?? activeItem.id) : activeItem.id
        let maxW = isWide ? 1920 : 1280
        let url = DownloadManager.localBackdropURL(itemId: backdropId)
            ?? JellyfinAPI.shared.backdropURL(serverURL: appState.serverURL, itemId: backdropId, maxWidth: maxW)
        return Group {
            if let backdropUIImage {
                Image(uiImage: backdropUIImage).resizable().aspectRatio(contentMode: .fill)
            } else {
                JGColor.placeholder
            }
        }
        .frame(maxWidth: .infinity)
        // Same URL as the Home hero, through the same ImageCache: the hero already has it in
        // memory, so the page opens with the picture instead of downloading it again.
        .task(id: url) { await loadBackdrop(url) }
    }

    private func loadBackdrop(_ url: URL?) async {
        guard let url else { backdropUIImage = nil; return }
        let image: UIImage?
        if let cached = ImageCache.shared.memoryCachedImage(for: url) {
            image = cached
        } else if url.isFileURL {
            image = await Task.detached(priority: .userInitiated) {
                (try? Data(contentsOf: url)).flatMap(UIImage.init(data:))
            }.value
        } else {
            image = await ImageCache.shared.fetch(url: url)
        }
        guard let image else { return }
        backdropUIImage = image
        extractDominantColor(from: image)
    }

    /// Colours come from the image already on screen (it used to be downloaded a third time).
    private func extractDominantColor(from uiImage: UIImage) {
        Task.detached(priority: .utility) {
            let color = uiImage.averageBottomColor()
            let palette = uiImage.ambientPalette()
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.4)) {
                    backdropDominantColor = Color(color)
                }
                // Tint the shared background with this item's artwork while it is on screen.
                if let palette {
                    ambientPalette = palette
                    AmbientStore.shared.push(palette, owner: ambientOwner)
                }
            }
        }
    }

    // MARK: - Backdrop Overlay (gradient + title + buttons, scrolls with content)

    /// Progressive blur + dark fade over the lower part of the artwork (Home hero values).
    private var backdropScrim: some View {
        ZStack(alignment: .bottom) {
            if isWide {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.55), location: 0.0),
                        .init(color: .black.opacity(0.22), location: 0.45),
                        .init(color: .black.opacity(0.48), location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )

                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.40),
                        .init(color: .black.opacity(0.68), location: 0.72),
                        .init(color: .black.opacity(0.92), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.48),
                                .init(color: .white, location: 0.75),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.65),
                        .init(color: .black.opacity(0.4), location: 0.82),
                        .init(color: .black.opacity(0.6), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .frame(height: backdropHeight)
        .allowsHitTesting(false)
    }

    private var backdropOverlayContent: some View {
        let logoItemId = activeItem.isEpisode ? (activeItem.seriesId ?? activeItem.id) : activeItem.id
        let logoTitle = activeItem.isEpisode ? (activeItem.seriesName ?? activeItem.name) : activeItem.name
        let logoURL = DownloadManager.localLogoURL(itemId: logoItemId)
            ?? JellyfinAPI.shared.logoURL(serverURL: appState.serverURL, itemId: logoItemId)

        return ZStack(alignment: .bottom) {
            if isWide {
                // Apple TV+ / Infuse editorial 2-column bottom header on iPad
                HStack(alignment: .bottom, spacing: 44) {
                    VStack(alignment: .leading, spacing: 12) {
                        LogoTitleView(
                            title: logoTitle,
                            logoURL: logoURL,
                            alignment: .leading
                        )
                        .multilineTextAlignment(.leading)

                        if activeItem.isEpisode {
                            Text(verbatim: "\(EpisodeLabel.tag(season: activeItem.parentIndexNumber, episode: activeItem.indexNumber)) - \(activeItem.name)")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.88))
                        }

                        overlayGenreLine

                        wideMetaBadges

                        actionButtons
                            .padding(.top, 6)

                    }
                    .frame(maxWidth: 480, alignment: .leading)

                    Spacer(minLength: 16)

                    VStack(alignment: .leading, spacing: 10) {
                        if let overview = activeItem.overview ?? displayItem.overview, !overview.isEmpty {
                            let needsExpand = overview.count > 220
                            VStack(alignment: .leading, spacing: 6) {
                                Text(overview)
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineSpacing(4)
                                    .lineLimit(4)
                                    .multilineTextAlignment(.leading)
                                    .shadow(color: .black.opacity(0.6), radius: 4, y: 1)
                                if needsExpand {
                                    Text(String(localized: "MORE", bundle: AppState.currentBundle))
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 3)
                                        .background(.ultraThinMaterial, in: Capsule())
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    overviewExpanded = true
                                }
                            }
                        }

                        if let director = displayItem.people?.first(where: { $0.type == "Director" })?.name {
                            HStack(spacing: 6) {
                                Text(String(localized: "Director", bundle: AppState.currentBundle))
                                    .foregroundStyle(.white.opacity(0.65))
                                Text(director)
                                    .foregroundStyle(.white.opacity(0.95))
                            }
                            .font(.caption.weight(.semibold))
                            .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                        }
                    }
                    .frame(maxWidth: 440, alignment: .leading)
                    .padding(.bottom, 6)
                }
                .padding(.top, 76)
                .padding(.horizontal, sectionInset)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .center, spacing: 10) {
                    LogoTitleView(
                        title: logoTitle,
                        logoURL: logoURL
                    )

                    if activeItem.isEpisode {
                        Text(verbatim: "\(EpisodeLabel.tag(season: activeItem.parentIndexNumber, episode: activeItem.indexNumber)) - \(activeItem.name)")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                    }

                    // Genre line: Type · Genre1 · Genre2
                    overlayGenreLine

                    actionButtons
                        .padding(.vertical, 6)


                    // Overview (moved from mainContent)
                    overlayOverview

                    // Compact meta + badge line
                    overlayMetaBadgeLine
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        // Pinned to the bottom of the artwork block. (The blur layers that used to fill this
        // stack moved to backdropScrim; without an explicit alignment the text floated up
        // to the middle.)
        .frame(maxWidth: .infinity)
        .frame(height: backdropHeight, alignment: .bottom)
    }

    @ViewBuilder
    private var wideMetaBadges: some View {
        let parts = buildCompactMetaParts()
        if !parts.isEmpty {
            FlowLayout(spacing: 6) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    let isTech = ["4K", "FHD", "HD", "HDR10", "HLG", "HDR", "TrueHD", "DD+", "DD", "DTS"].contains(part)
                    Text(part)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isTech ? .white : .white.opacity(0.85))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isTech ? Color.white.opacity(0.18) : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(.white.opacity(isTech ? 0.22 : 0.1), lineWidth: 0.5)
                        )
                }
            }
        }
    }

    // MARK: - Overlay Genre Line

    @ViewBuilder
    private var overlayGenreLine: some View {
        let genres = (displayItem.genres ?? item.genres ?? activeItem.genres)?.prefix(3).map { $0 } ?? []
        if !genres.isEmpty {
            Text(genres.joined(separator: " \u{00B7} "))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - Overlay Overview

    @ViewBuilder
    private var overlayOverview: some View {
        if let overview = activeItem.overview ?? displayItem.overview, !overview.isEmpty {
            let needsExpand = overview.count > 100
            let moreLabel = String(localized: "MORE", bundle: AppState.currentBundle)
            Text(overview)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .lineSpacing(4)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
                .mask {
                    if needsExpand {
                        VStack(spacing: 0) {
                            Rectangle()
                            HStack(spacing: 0) {
                                Rectangle()
                                LinearGradient(stops: [
                                    .init(color: .white, location: 0),
                                    .init(color: .white.opacity(0.15), location: 0.25),
                                    .init(color: .clear, location: 0.5)
                                ], startPoint: .leading, endPoint: .trailing)
                                    .frame(width: 180)
                            }
                            .frame(height: 20)
                        }
                    } else {
                        Rectangle()
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if needsExpand {
                        Text(moreLabel)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                            .offset(y: 4)
                    }
                }
                .onTapGesture {
                    guard needsExpand else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        overviewExpanded = true
                    }
                }
        }
    }

    // MARK: - Overlay Meta+Badge Line

    @ViewBuilder
    private var overlayMetaBadgeLine: some View {
        let parts = buildCompactMetaParts()
        if !parts.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { idx, part in
                        if idx > 0 {
                            Text(" \u{00B7} ")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        Text(part)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
            }
            .scrollDisabled(true)
        }
    }

    private func buildCompactMetaParts() -> [String] {
        var parts: [String] = []

        // Year
        if let year = activeItem.productionYear ?? displayItem.productionYear {
            parts.append(String(year))
        }

        // Runtime
        if activeItem.isSeries {
            let count = (displayItem.childCount ?? activeItem.childCount) ?? vm.seasons.count
            if count > 0 {
                parts.append(count == 1 ? String(localized: "1 Season", bundle: AppState.currentBundle) : String(format: String(localized: "%lld Seasons", bundle: AppState.currentBundle), Int64(count)))
            }
        } else if let mins = activeItem.runtimeMinutes, mins > 0 {
            let h = mins / 60
            let m = mins % 60
            if h > 0 && m > 0 {
                parts.append(String(format: String(localized: "%lld h %lld m", bundle: AppState.currentBundle), Int64(h), Int64(m)))
            } else if h > 0 {
                parts.append(String(format: String(localized: "%lld h", bundle: AppState.currentBundle), Int64(h)))
            } else {
                parts.append(String(format: String(localized: "%lld m", bundle: AppState.currentBundle), Int64(m)))
            }
        }

        // Ratings
        let mediaItem: JellyfinItem = {
            if activeItem.isEpisode {
                if let cached = DownloadManager.loadItemDetails(itemId: activeItem.id),
                   cached.mediaStreams != nil { return cached }
                if activeItem.mediaStreams != nil { return activeItem }
            }
            if let full = vm.fullItem, full.mediaStreams != nil { return full }
            if activeItem.mediaStreams != nil { return activeItem }
            return displayItem
        }()

        if let rating = displayItem.communityRating {
            parts.append(String(format: "TMDb %.1f", rating))
        }
        if let critic = displayItem.criticRating {
            parts.append("\(Int(critic))%")
        }

        // Official rating (age)
        if let rating = displayItem.officialRating ?? activeItem.officialRating {
            parts.append(rating)
        }

        // Media badges: a reduced-quality download is described by its own file.
        let streams = localMedia?.streams ?? mediaItem.mediaStreams
        let videoStream = streams?.first(where: { $0.isVideo })
        let audioStream = streams?.first(where: { $0.isAudio })

        if let video = videoStream {
            if let w = video.width {
                if w >= 3840 { parts.append("4K") }
                else if w >= 1920 { parts.append("FHD") }
                else if w >= 1280 { parts.append("HD") }
            }
            let rangeType = video.videoRangeType ?? video.videoRange ?? ""
            // Formats with per-frame metadata share one badge.
            if rangeType.contains("DOVI") || rangeType.contains("HDR10Plus") { parts.append("HDR") }
            else if rangeType.contains("HDR10") { parts.append("HDR10") }
            else if rangeType.contains("HLG") { parts.append("HLG") }
            else if rangeType == "HDR" { parts.append("HDR") }
        }
        if let audio = audioStream {
            let aCodec = (audio.codec ?? "").lowercased()
            if aCodec.contains("truehd") { parts.append("TrueHD") }
            else if aCodec.contains("eac3") { parts.append("DD+") }
            else if aCodec == "ac3" { parts.append("DD") }
            else if aCodec.contains("dts") { parts.append("DTS") }
        }

        return parts
    }

    // MARK: - Main Content

    private var mainContent: some View {
        LazyVStack(alignment: .leading, spacing: 20) {
            if item.isSeries || item.isEpisode, !vm.seasons.isEmpty {
                episodeSection
            }
            if let people = displayItem.people, !people.isEmpty {
                castSection(people: people)
            }
            if !isFromDownloads, item.isMovie, !vm.similarItems.isEmpty {
                similarSection
            }
            mediaInfoSection
        }
        .padding(.bottom, 40)
    }

    // MARK: - Downloads Mode

    /// Everything downloaded for this page: the movie itself, or every episode of the series.
    private var pageDownloads: [DownloadedItem] {
        let key = item.isSeries ? item.id : (item.seriesId ?? item.id)
        return dm.downloads.filter { ($0.seriesId ?? $0.id) == key }
    }

    // MARK: - Action Buttons

    private var actionButtons: some View {
        HStack(spacing: 10) {
            Button {
                // A long press opens the quality menu; the tap that ends it must not also
                // start plain playback (that raced the menu choice and won, dropping it).
                if playLongPressed { playLongPressed = false; return }
                guard !showPlayQualityDialog else { return }
                Task { await startPlayback() }
            } label: {
                playButtonContent
            }
            .buttonStyle(.plain)
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                    playLongPressed = true
                    showPlayQualityDialog = true
                }
            )
            .onChange(of: showPlayQualityDialog) { _, shown in
                // Menu closed without a choice: the next tap must play normally again.
                if !shown { playLongPressed = false }
            }
            .popover(isPresented: $showPlayQualityDialog, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(String(localized: "Playback Quality", bundle: AppState.currentBundle),
                          systemImage: "play.circle.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.bottom, 2)

                    ForEach(Array(VideoQuality.allCases.enumerated()), id: \.element.id) { idx, q in
                        if idx > 0 { Divider() }
                        let isDirect = q == .direct
                        let isAuto = q == .auto
                        Button {
                            showPlayQualityDialog = false
                            playLongPressed = false
                            Task { await startPlayback(quality: q) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isAuto ? "wand.and.stars" : (isDirect ? "bolt.fill" : "play.rectangle.fill"))
                                    .font(.system(size: 15))
                                    .foregroundStyle(isAuto ? Color.accentColor : (isDirect ? JGColor.success : .secondary))
                                    .frame(width: 24)
                                Text(isDirect ? String(localized: "Direct Stream", bundle: AppState.currentBundle) : q.displayName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(isDirect ? JGColor.success : .primary)
                                Spacer()
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
                .frame(minWidth: 200)
                .presentationCompactAdaptation(.popover)
            }

            downloadTriggerButton
        }
    }

    @ViewBuilder
    private func glassButton(systemImage: String, label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : .white)
                .frame(width: 52, height: 52)
                .glassEffect(in: Circle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Download Trigger Button

    @ViewBuilder
    private var downloadTriggerButton: some View {
        let downloadedItem = dm.downloads.first { $0.id == activeItem.id }
        let isDownloaded = downloadedItem != nil
        let activeDownload = dm.activeTasks[activeItem.id]
        let isDownloading = activeDownload != nil
        let isQueued = dm.isQueued(activeItem.id)
        let isPaused = activeDownload?.isPaused == true || (!isDownloading && dm.isPaused(activeItem.id))
        let anySeriesDownloaded = activeItem.isSeries &&
            dm.downloads.contains { $0.seriesId == activeItem.id }

        if isDownloaded, let dl = downloadedItem, activeItem.isEpisode || activeItem.isMovie {
            // Downloaded: circle with checkmark; its menu shows the size and deletes.
            Menu {
                Section(String(format: String(localized: "Downloaded · %@", bundle: AppState.currentBundle),
                               (dl.fileSize ?? 0).sizeText)) {
                    Button(role: .destructive) { showDeleteConfirm = true } label: {
                        Label(String(localized: "Delete Download", bundle: AppState.currentBundle), systemImage: "trash")
                    }
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                    Image(systemName: "checkmark")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 44, height: 44)
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .alert(String(localized: "Delete Download", bundle: AppState.currentBundle), isPresented: $showDeleteConfirm) {
                Button(String(localized: "Delete", bundle: AppState.currentBundle), role: .destructive) { dm.deleteDownload(dl.id) }
                Button(String(localized: "Cancel", bundle: AppState.currentBundle), role: .cancel) {}
            } message: {
                Text(String(format: String(localized: "Remove \"%@\" from your downloads?", bundle: AppState.currentBundle), dl.name))
            }
        } else {
            Button {
                if isDownloading || isQueued || isPaused {
                    downloadPopoverStep = .progress
                    return
                }
                if anySeriesDownloaded { return }
                let hasSeasonContext = !activeItem.isMovie && selectedSeason != nil
                if hasSeasonContext {
                    downloadPopoverStep = .scope
                } else {
                    pendingDownloadSeason = false
                    downloadPopoverStep = .quality
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)

                    if isDownloading, let dl = activeDownload {
                        let progress = dl.progress
                        if progress > 0 {
                            ZStack {
                                Circle()
                                    .stroke(Color.white.opacity(0.2), lineWidth: 3)
                                Circle()
                                    .trim(from: 0, to: progress)
                                    .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(.linear(duration: 0.3), value: progress)
                            }
                            .frame(width: 22, height: 22)
                        } else {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(0.85)
                        }
                    } else if isQueued {
                        Image(systemName: "clock")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.6))
                    } else if isPaused {
                        Image(systemName: "pause.circle.fill")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.white)
                    } else {
                        Image(systemName: anySeriesDownloaded ? "arrow.down.circle.fill" : "arrow.down.to.line")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 44, height: 44)
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .popover(item: $downloadPopoverStep, arrowEdge: .bottom) { step in
                Group {
                    if step == .progress {
                        let paused = !dm.isDownloading(activeItem.id) && dm.isPaused(activeItem.id)
                        downloadProgressPopover(
                            itemId: activeItem.id,
                            task: dm.activeTasks[activeItem.id],
                            isQueued: dm.isQueued(activeItem.id),
                            isPaused: dm.activeTasks[activeItem.id]?.isPaused == true || paused,
                            pausedItem: paused ? dm.pausedItems.first(where: { $0.id == activeItem.id }) : nil
                        )
                    } else {
                        downloadStepPopover(step: step)
                    }
                }
                .frame(width: 280)
                .presentationCompactAdaptation(.popover)
            }
            .alert(String(localized: "Delete Download", bundle: AppState.currentBundle), isPresented: $showDeleteConfirm) {
                Button(String(localized: "Delete", bundle: AppState.currentBundle), role: .destructive) { dm.deleteDownload(activeItem.id) }
                Button(String(localized: "Cancel", bundle: AppState.currentBundle), role: .cancel) {}
            } message: {
                Text(String(format: String(localized: "Remove \"%@\" from your downloads?", bundle: AppState.currentBundle), activeItem.name))
            }
        }
    }

    @ViewBuilder
    private func downloadProgressPopover(itemId: String, task: ActiveDownload?, isQueued: Bool, isPaused: Bool = false, pausedItem: PausedDownload? = nil) -> some View {
        let isTranscoding = task?.isTranscoding ?? pausedItem?.isTranscoding ?? false
        let isDirect = task?.isDirect ?? pausedItem?.isDirect ?? false
        let progress: Double = {
            if let task { return task.progress }
            guard let p = pausedItem, p.bytesExpected > 0 else { return 0 }
            return Double(p.bytesReceived) / Double(p.bytesExpected)
        }()
        let progressText: String = task?.formattedProgress ?? pausedItem?.formattedProgress ?? ""
        // An original-quality download fetched in an MP4 box (AV1) is made on the fly like a
        // conversion (no pause, no size up front), but the picture is the original: say "Direct".
        let isConverted = isTranscoding && !isDirect
        let tintColor: Color = isConverted ? JGColor.warning : (isDirect ? JGColor.success : .accentColor)

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                if isConverted {
                    Label(String(localized: "Transcoding", bundle: AppState.currentBundle), systemImage: "gearshape.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(JGColor.warning)
                } else if isDirect {
                    Label(String(localized: "Direct", bundle: AppState.currentBundle), systemImage: "bolt.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(JGColor.success)
                } else if isQueued {
                    Label(String(localized: "Queued", bundle: AppState.currentBundle), systemImage: "clock")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if isPaused {
                    Text("·").foregroundStyle(.tertiary)
                    Text(isTranscoding ? String(localized: "Interrupted", bundle: AppState.currentBundle)
                         : String(localized: "Paused", bundle: AppState.currentBundle))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(JGColor.warning)
                }
                Spacer(minLength: 4)
                if !progressText.isEmpty {
                    Text(progressText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let task, !task.formattedSpeed.isEmpty, !isPaused {
                    Text("·").foregroundStyle(.tertiary)
                    Text(task.formattedSpeed)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)

            if task != nil || pausedItem != nil {
                if progress > 0 {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(tintColor)
                } else if !isPaused {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(tintColor)
                }
            }

            HStack(spacing: 8) {
                if isPaused {
                    Button {
                        dm.resumeDownload(itemId, appState: appState)
                    } label: {
                        Label(isTranscoding ? String(localized: "Restart Download", bundle: AppState.currentBundle)
                              : String(localized: "Resume", bundle: AppState.currentBundle),
                              systemImage: isTranscoding ? "arrow.clockwise" : "play.fill")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                } else if let task, !task.isFailed, !task.isTranscoding {
                    Button {
                        dm.pauseDownload(itemId)
                    } label: {
                        Label(String(localized: "Pause", bundle: AppState.currentBundle), systemImage: "pause.fill")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                Button(role: .destructive) {
                    dm.deleteDownload(itemId)
                    downloadPopoverStep = nil
                } label: {
                    Label(String(localized: "Cancel", bundle: AppState.currentBundle), systemImage: "xmark")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
    }


    @ViewBuilder
    private func downloadStepPopover(step: DownloadPopoverStep) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch step {
            case .scope:
                Label(activeItem.isMovie
                      ? String(localized: "Download", bundle: AppState.currentBundle)
                      : String(localized: "Download Details", bundle: AppState.currentBundle),
                      systemImage: "arrow.down.circle.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.bottom, 2)

                Button {
                    pendingDownloadSeason = false
                    downloadPopoverStep = .quality
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "film")
                            .font(.system(size: 15))
                            .frame(width: 24)
                        Text(String(localized: "Download This Episode", bundle: AppState.currentBundle))
                            .font(.subheadline.weight(.medium))
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let sid = selectedSeason?.id, vm.episodes[sid] != nil {
                    Divider()
                    Button {
                        pendingDownloadSeason = true
                        downloadPopoverStep = .quality
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "rectangle.stack.fill")
                                .font(.system(size: 15))
                                .frame(width: 24)
                            Text(String(localized: "Download Entire Season", bundle: AppState.currentBundle))
                                .font(.subheadline.weight(.medium))
                            Spacer()
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

            case .quality:
                Label(String(localized: "Resolution", bundle: AppState.currentBundle),
                      systemImage: "slider.horizontal.3")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.bottom, 2)

                ForEach(Array(qualities.enumerated()), id: \.offset) { idx, quality in
                    if idx > 0 { Divider() }
                    let isDirect = quality.bitrate == nil
                    Button {
                        if isDirect {
                            downloadPopoverStep = nil
                            if pendingDownloadSeason {
                                startSeasonDownload(quality: quality)
                            } else {
                                startDownload(quality: quality)
                            }
                            return
                        }
                        let audioStreams = downloadAudioStreams
                        let uniqueLangs = Set(audioStreams.map { $0.language ?? "und" })
                        if uniqueLangs.count > 1 {
                            pendingQuality = quality
                            downloadPopoverStep = .audio
                        } else {
                            downloadPopoverStep = nil
                            if pendingDownloadSeason {
                                startSeasonDownload(quality: quality)
                            } else {
                                startDownload(quality: quality)
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isDirect ? "bolt.fill" : "arrow.down.circle")
                                .font(.system(size: 15))
                                .foregroundStyle(isDirect ? JGColor.success : .secondary)
                                .frame(width: 24)
                            Text(isDirect ? String(localized: "Original (Direct)", bundle: AppState.currentBundle) : VideoQuality.displayName(for: quality.label))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(isDirect ? JGColor.success : .primary)
                            Spacer()
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

            case .audio:
                Label(String(localized: "Audio Language", bundle: AppState.currentBundle),
                      systemImage: "waveform")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.bottom, 2)

                ForEach(Array(downloadAudioStreams.enumerated()), id: \.element.index) { idx, stream in
                    if idx > 0 { Divider() }
                    Button {
                        selectedAudioStreamIndex = stream.index
                        downloadPopoverStep = nil
                        guard let quality = pendingQuality else { return }
                        if pendingDownloadSeason {
                            startSeasonDownload(quality: quality)
                        } else {
                            startDownload(quality: quality)
                        }
                        pendingQuality = nil
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                                .frame(width: 24)
                            Text(stream.audioLabel)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            case .progress:
                EmptyView()
            }
        }
        .padding(16)
    }

    /// Audio streams from the active item's details (for download audio picker).
    private var downloadAudioStreams: [JellyfinMediaStream] {
        let item = displayItem.id == activeItem.id ? displayItem : activeItem
        return item.mediaStreams?.filter(\.isAudio) ?? []
    }

    private func downloadURL(for item: JellyfinItem, quality: (label: String, bitrate: Int?), audioStreamIndex: Int? = nil) -> URL? {
        guard let bitrate = quality.bitrate else {
            return DownloadManager.directURL(itemId: item.id, item: item, serverURL: appState.serverURL, token: appState.token)
        }
        return DownloadManager.transcodedURL(itemId: item.id, serverURL: appState.serverURL, token: appState.token, maxBitrate: bitrate, audioStreamIndex: audioStreamIndex)
    }

    @ViewBuilder
    private func episodeContextMenu(episode: JellyfinItem) -> some View {
        let isPlayed = episode.userData?.played ?? false
        let isPartial = !isPlayed && (episode.userData?.playbackPositionTicks ?? 0) > 0

        if isFromDownloads {
            // A tap plays here, so the episode's own text is one step away.
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { activeItem = episode }
            } label: {
                Label(String(localized: "Details", bundle: AppState.currentBundle), systemImage: "info.circle")
            }
        }

        if !isPlayed {
            Button {
                Task {
                    try? await JellyfinAPI.shared.setPlayed(
                        serverURL: appState.serverURL, itemId: episode.id,
                        userId: appState.userId, token: appState.token, played: true)
                    if let sid = selectedSeason?.id {
                        updateEpisodeUserData(seasonId: sid, episodeId: episode.id, played: true)
                    }
                }
            } label: {
                Label(String(localized: "Watched", bundle: AppState.currentBundle), systemImage: "eye.fill")
            }
        }

        if isPlayed || isPartial {
            Button {
                Task {
                    try? await JellyfinAPI.shared.setPlayed(
                        serverURL: appState.serverURL, itemId: episode.id,
                        userId: appState.userId, token: appState.token, played: false)
                    if let sid = selectedSeason?.id {
                        updateEpisodeUserData(seasonId: sid, episodeId: episode.id, played: false)
                    }
                }
            } label: {
                Label(String(localized: "Unwatched", bundle: AppState.currentBundle), systemImage: "eye.slash.fill")
            }
        }

        if dm.isDownloaded(episode.id) {
            Button(role: .destructive) {
                episodeDeleteTarget = episode
            } label: {
                Label(String(localized: "Delete Download", bundle: AppState.currentBundle), systemImage: "trash")
            }
        } else if dm.isPaused(episode.id) {
            Button {
                dm.resumeDownload(episode.id, appState: appState)
            } label: {
                Label(dm.pausedItems.first(where: { $0.id == episode.id })?.isTranscoding == true
                      ? String(localized: "Restart Download", bundle: AppState.currentBundle)
                      : String(localized: "Resume Download", bundle: AppState.currentBundle), systemImage: "arrow.down.circle")
            }
        } else if dm.isDownloading(episode.id) || dm.isQueued(episode.id) {
            Button(role: .destructive) {
                dm.cancelDownload(episode.id)
            } label: {
                Label(String(localized: "Cancel Download", bundle: AppState.currentBundle), systemImage: "xmark.circle")
            }
        } else {
            Menu {
                ForEach(qualities, id: \.label) { quality in
                    Button(quality.bitrate == nil
                           ? String(localized: "Original (Direct)", bundle: AppState.currentBundle)
                           : VideoQuality.displayName(for: quality.label)) {
                        guard let url = downloadURL(for: episode, quality: quality) else { return }
                        dm.startDownload(item: episode, qualityLabel: quality.label, downloadURL: url, appState: appState)
                        if let people = displayItem.people, !people.isEmpty {
                            dm.downloadPeople(people, serverURL: appState.serverURL, token: appState.token)
                        }
                    }
                }
            } label: {
                Label(String(localized: "Download", bundle: AppState.currentBundle), systemImage: "arrow.down.circle")
            }
        }
    }

    private func updateEpisodeUserData(seasonId: String, episodeId: String, played: Bool) {
        if var eps = vm.episodes[seasonId],
           let idx = eps.firstIndex(where: { $0.id == episodeId }) {
            var ep = eps[idx]
            var ud = ep.userData ?? JellyfinUserData(playbackPositionTicks: 0, played: played, isFavorite: nil, playCount: nil)
            ud.played = played
            if played { ud.playbackPositionTicks = 0 }
            ep.userData = ud
            eps[idx] = ep
            vm.episodes[seasonId] = eps
        }
    }

    private func startDownload(quality: (label: String, bitrate: Int?)) {
        guard !activeItem.isSeries else { return }
        guard let url = downloadURL(for: activeItem, quality: quality, audioStreamIndex: selectedAudioStreamIndex) else { return }
        defer { selectedAudioStreamIndex = nil }
        // Use activeItem for the download metadata (correct type/name/id)
        // but enrich it with full details from displayItem when it matches
        let itemForDownload = (displayItem.id == activeItem.id) ? displayItem : activeItem
        dm.startDownload(item: itemForDownload, qualityLabel: quality.label, downloadURL: url, appState: appState)
        // Save series details if this is an episode on a series page
        if activeItem.isEpisode, let seriesId = activeItem.seriesId {
            // Save series-level details (ratings, cast, etc.)
            if displayItem.isSeries || displayItem.id == seriesId {
                DownloadManager.saveItemDetails(displayItem)
            }
        }
        // Also download people from series/movie level (displayItem)
        if let people = displayItem.people, !people.isEmpty {
            dm.downloadPeople(people, serverURL: appState.serverURL, token: appState.token)
        }
        // Fetch and cache full episode/movie details + people photos + subtitles
        Task {
            let detailItem: JellyfinItem
            if let full = try? await JellyfinAPI.shared.getItemDetails(
                serverURL: appState.serverURL, itemId: activeItem.id,
                userId: appState.userId, token: appState.token
            ) {
                DownloadManager.saveItemDetails(full)
                if let people = full.people, !people.isEmpty {
                    dm.downloadPeople(people, serverURL: appState.serverURL, token: appState.token)
                }
                detailItem = full
            } else {
                detailItem = (displayItem.id == activeItem.id) ? displayItem : activeItem
            }
            // Download subtitles using the episode's own mediaStreams (not series-level)
            let sourceId = detailItem.mediaSources?.first?.id ?? activeItem.id
            let subtitleStreams = detailItem.mediaStreams?.filter { $0.canDownloadAsSRT } ?? []
            if !subtitleStreams.isEmpty {
                dm.downloadSubtitles(itemId: activeItem.id, mediaSourceId: sourceId, streams: subtitleStreams, serverURL: appState.serverURL, token: appState.token)
            }
        }
    }

    private func startSeasonDownload(quality: (label: String, bitrate: Int?)) {
        guard let sid = selectedSeason?.id, let episodes = vm.episodes[sid] else { return }
        let audioIdx = selectedAudioStreamIndex
        selectedAudioStreamIndex = nil
        // Save series details + people photos for offline
        DownloadManager.saveItemDetails(displayItem)
        if let people = displayItem.people, !people.isEmpty {
            dm.downloadPeople(people, serverURL: appState.serverURL, token: appState.token)
        }
        for ep in episodes {
            guard !dm.isDownloaded(ep.id), !dm.isDownloading(ep.id), !dm.isQueued(ep.id) else { continue }
            guard let url = downloadURL(for: ep, quality: quality, audioStreamIndex: audioIdx) else { continue }
            dm.startDownload(item: ep, qualityLabel: quality.label, downloadURL: url, appState: appState)
        }
        // Fetch full details per episode to download subtitles + cache details
        Task {
            for ep in episodes {
                guard let details = try? await JellyfinAPI.shared.getItemDetails(
                    serverURL: appState.serverURL, itemId: ep.id,
                    userId: appState.userId, token: appState.token
                ) else { continue }
                DownloadManager.saveItemDetails(details)
                let sourceId = details.mediaSources?.first?.id ?? ep.id
                let subs = details.mediaStreams?.filter { $0.canDownloadAsSRT } ?? []
                if !subs.isEmpty {
                    dm.downloadSubtitles(itemId: ep.id, mediaSourceId: sourceId, streams: subs,
                                         serverURL: appState.serverURL, token: appState.token)
                }
            }
        }
    }

    // MARK: - Overview Popup

    private func overviewPopup(_ text: String) -> some View {
        GeometryReader { geo in
            Color.black.opacity(0.6)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        overviewExpanded = false
                    }
                }
                .overlay {
                    ScrollView {
                        Text(text)
                            .font(.subheadline)
                            .foregroundStyle(Color(.label))
                            .lineSpacing(5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .padding(18)
                    .background(JGColor.canvas.opacity(0.95), in: RoundedRectangle(cornerRadius: 16))
                    .frame(maxWidth: 620, maxHeight: geo.size.height * 0.45)
                    .padding(.horizontal, 24)
                }
        }
    }

    /// Ids of this series' episodes that are on the device.
    private var seriesDownloadIds: Set<String> {
        guard let sid = item.isSeries ? item.id : item.seriesId else { return [] }
        return Set(dm.downloads.filter { $0.isEpisode && $0.seriesId == sid }.map(\.id))
    }

    /// This series' downloaded episodes as page items, from what was saved with each file.
    /// Prefers the given season; if it holds none, every downloaded episode of the series.
    private func localDownloadedEpisodes(season: Int?) -> [JellyfinItem] {
        guard let sid = item.isSeries ? item.id : item.seriesId else { return [] }
        let all = dm.downloads.filter { $0.isEpisode && $0.seriesId == sid }
            .sorted { ($0.seasonNumber ?? 0, $0.episodeNumber ?? 0) < ($1.seasonNumber ?? 0, $1.episodeNumber ?? 0) }
        let inSeason = all.filter { $0.seasonNumber == season }
        return (inSeason.isEmpty ? all : inSeason).map {
            DownloadManager.loadItemDetails(itemId: $0.id) ?? $0.toJellyfinItem()
        }
    }

    private var downloadsChip: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { downloadsOnly.toggle() }
        } label: {
            Label(String(localized: "Downloads", bundle: AppState.currentBundle), systemImage: "arrow.down.circle.fill")
                .font(.caption.weight(.semibold))
                .labelStyle(CompactLabelStyle())
                .foregroundStyle(downloadsOnly ? .black : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background {
                    if downloadsOnly { Capsule().fill(.white) } else { Capsule().fill(.regularMaterial) }
                }
        }
        .buttonStyle(.plain)
        .padding(.trailing, sectionInset)
    }

    // MARK: - Episodes

    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
          HStack(spacing: 8) {
            // Season selector: horizontal pill strip on iPad (up to 8 seasons), dropdown Menu on iPhone / many seasons
            if vm.seasons.count > 1 && horizontalSizeClass == .regular && vm.seasons.count <= 8 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(vm.seasons) { season in
                            let selected = selectedSeason?.id == season.id
                            Button {
                                withAnimation(.spring(duration: 0.25)) { selectedSeason = season }
                            } label: {
                                Text(season.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(selected ? .white : .secondary)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(selected ? JGColor.brand : Color.white.opacity(0.08), in: Capsule())
                                    .overlay(Capsule().strokeBorder(Color.white.opacity(selected ? 0 : 0.12), lineWidth: 0.5))
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                        }
                    }
                    .padding(.horizontal, sectionInset)
                }
            } else if vm.seasons.count > 1 {
                Menu {
                    ForEach(vm.seasons) { season in
                        Button { selectedSeason = season } label: {
                            if selectedSeason?.id == season.id {
                                Label(season.name, systemImage: "checkmark")
                            } else {
                                Text(season.name)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(selectedSeason?.name ?? String(localized: "Season", bundle: AppState.currentBundle))
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                }
                .padding(.horizontal, sectionInset)
            } else if let name = selectedSeason?.name {
                Text(name)
                    .font(.title3.bold())
                    .padding(.horizontal, sectionInset)
            }
            if !isFromDownloads && !seriesDownloadIds.isEmpty {
                Spacer(minLength: 0)
                downloadsChip
            }
          }

            // Episode horizontal scroll
            if let seasonId = selectedSeason?.id, let seasonEps = vm.episodes[seasonId] {
                let downloaded = seriesDownloadIds
                let eps: [JellyfinItem] = {
                    guard downloadsOnly && !isFromDownloads else { return seasonEps }
                    let onServer = seasonEps.filter { downloaded.contains($0.id) }
                    // The server's list doesn't hold the files on the device (season numbers differ,
                    // the series was re-added…): show the downloads themselves rather than "No Downloads".
                    return onServer.isEmpty ? localDownloadedEpisodes(season: selectedSeason?.indexNumber) : onServer
                }()
                let highlightId = currentHighlightId(seasonId: seasonId)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: horizontalSizeClass == .regular ? 18 : 12) {
                            ForEach(eps) { episode in
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        activeItem = episode
                                    }
                                    // Downloads: the episode is on the device, so a tap plays it.
                                    if isFromDownloads { Task { await startPlayback() } }
                                } label: {
                                    EpisodeThumbnailView(
                                        episode: episode,
                                        serverURL: appState.serverURL,
                                        isCurrent: episode.id == highlightId,
                                        isDownloaded: !isFromDownloads && downloaded.contains(episode.id)
                                    )
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    episodeContextMenu(episode: episode)
                                } preview: {
                                    EpisodeThumbnailView(
                                        episode: episode,
                                        serverURL: appState.serverURL,
                                        isCurrent: false
                                    )
                                    .padding()
                                }
                                .id(episode.id)
                            }
                        }
                        .padding(.horizontal, sectionInset)
                        .padding(.vertical, 6)
                    }
                    .scrollClipDisabled()
                    .onAppear {
                        if let hid = highlightId {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                withAnimation { proxy.scrollTo(hid, anchor: .center) }
                            }
                        }
                    }
                    .onChange(of: activeItem.id) { _, _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            withAnimation { proxy.scrollTo(activeItem.id, anchor: .center) }
                        }
                    }
                    .onChange(of: downloadsOnly) { _, _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            withAnimation { proxy.scrollTo(activeItem.id, anchor: .center) }
                        }
                    }
                }
                if eps.isEmpty {
                    Text(String(localized: "No Downloads", bundle: AppState.currentBundle))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, sectionInset)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding()
            }
        }
        .alert(String(localized: "Delete Download?", bundle: AppState.currentBundle), isPresented: Binding(
            get: { episodeDeleteTarget != nil },
            set: { if !$0 { episodeDeleteTarget = nil } }
        )) {
            Button(String(localized: "Delete", bundle: AppState.currentBundle), role: .destructive) {
                if let ep = episodeDeleteTarget {
                    dm.deleteDownload(ep.id)
                    if isFromDownloads, let sid = selectedSeason?.id {
                        // Pick adjacent episode before removing
                        if let eps = vm.episodes[sid],
                           let idx = eps.firstIndex(where: { $0.id == ep.id }) {
                            let neighbor = idx + 1 < eps.count ? eps[idx + 1]
                                         : idx > 0 ? eps[idx - 1] : nil
                            if let neighbor { activeItem = neighbor }
                        }
                        vm.episodes[sid]?.removeAll { $0.id == ep.id }
                    }
                }
                episodeDeleteTarget = nil
            }
            Button(String(localized: "Cancel", bundle: AppState.currentBundle), role: .cancel) { episodeDeleteTarget = nil }
        } message: {
            if let ep = episodeDeleteTarget {
                Text(String(format: String(localized: "Remove \"%@\" from your downloads?", bundle: AppState.currentBundle), ep.name))
            }
        }
    }

    // MARK: - Media Info

    @ViewBuilder
    private var mediaInfoSection: some View {
        let mediaItem: JellyfinItem = {
            if activeItem.isEpisode {
                if let cached = DownloadManager.loadItemDetails(itemId: activeItem.id),
                   cached.mediaSources != nil || cached.mediaStreams != nil { return cached }
                if activeItem.mediaStreams != nil || activeItem.mediaSources != nil { return activeItem }
            }
            if let full = vm.fullItem, full.mediaStreams != nil || full.mediaSources != nil { return full }
            if activeItem.mediaStreams != nil || activeItem.mediaSources != nil { return activeItem }
            return displayItem
        }()
        // A reduced-quality download: its own tracks and size, not the server file's.
        let local = localMedia
        let source = local == nil ? mediaItem.mediaSources?.first : nil
        let streams = local?.streams ?? mediaItem.mediaStreams
        let videoStream = streams?.first(where: { $0.isVideo })
        let audioStream = streams?.first(where: { $0.isAudio })
        let fileSize = local?.fileSize ?? source?.size
        let fileLabel = local?.qualityLabel ?? source?.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""

        if source != nil || local != nil || videoStream != nil || audioStream != nil {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "Media Info", bundle: AppState.currentBundle))
                    .font(.title3.bold())
                    .padding(.horizontal, sectionInset)

                if horizontalSizeClass == .regular {
                    // Structured glass spec cards on iPad
                    HStack(alignment: .top, spacing: 12) {
                        if let video = videoStream {
                            let res = video.height.map { "\($0)p" } ?? ""
                            let codec = (video.codec ?? "").uppercased()
                            let brStr = (video.bitRate ?? 0) > 0 ? String(format: "%.1f Mbps", Double(video.bitRate ?? 0) / 1_000_000) : nil
                            let parts = ([codec, res] + [brStr].compactMap { $0 }).filter { !$0.isEmpty }
                            if !parts.isEmpty {
                                mediaSpecCard(icon: "film",
                                              title: String(localized: "Video", bundle: AppState.currentBundle),
                                              detail: parts.joined(separator: " · "))
                            }
                        }
                        if let audio = audioStream {
                            let parts = [audio.codec?.uppercased(), audio.displayTitle]
                                .compactMap { s -> String? in (s?.isEmpty == false) ? s : nil }
                            if !parts.isEmpty {
                                mediaSpecCard(icon: "speaker.wave.2",
                                              title: String(localized: "Audio", bundle: AppState.currentBundle),
                                              detail: parts.joined(separator: " · "))
                            }
                        }
                        if source != nil || local != nil {
                            let sizeStr: String? = fileSize.map { size in
                                let gb = Double(size) / 1_073_741_824
                                return gb >= 1 ? String(format: "%.2f GB", gb) : String(format: "%.0f MB", Double(size) / 1_048_576)
                            }
                            let detail = [sizeStr, fileLabel.isEmpty ? nil : fileLabel].compactMap { $0 }.joined(separator: " · ")
                            if !detail.isEmpty {
                                mediaSpecCard(icon: "doc",
                                              title: String(localized: "File", bundle: AppState.currentBundle),
                                              detail: detail)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, sectionInset)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        if !fileLabel.isEmpty {
                            Text(fileLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        if let size = fileSize {
                            let gb = Double(size) / 1_073_741_824
                            let sizeStr = gb >= 1
                                ? String(format: "%.2f GB", gb)
                                : String(format: "%.0f MB", Double(size) / 1_048_576)
                            Text(sizeStr)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let video = videoStream {
                            let res = video.height.map { "\($0)p" } ?? ""
                            let codec = (video.codec ?? "").uppercased()
                            let brStr = (video.bitRate ?? 0) > 0 ? String(format: "%.1f Mbps", Double(video.bitRate ?? 0) / 1_000_000) : nil
                            let parts = ([codec, res] + [brStr].compactMap { $0 }).filter { !$0.isEmpty }
                            if !parts.isEmpty {
                                Text(parts.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let audio = audioStream {
                            let parts = [audio.codec?.uppercased(), audio.displayTitle]
                                .compactMap { s -> String? in
                                    guard let s, !s.isEmpty else { return nil }
                                    return s
                                }
                            if !parts.isEmpty {
                                Text(parts.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, sectionInset)
                }
            }
        }
    }

    private func mediaSpecCard(icon: String, title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(detail)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
        .glassCard(cornerRadius: 16, bordered: false)
    }

    // MARK: - Playback

    /// `quality`: chosen in the play button's long-press menu (nil = default setting).
    private func startPlayback(quality: VideoQuality? = nil) async {
        // One start at a time: a second request while one is in flight is ignored.
        guard !isStartingPlayback, playRequest == nil else { return }
        isStartingPlayback = true
        defer { isStartingPlayback = false }
        let target: JellyfinItem?
        if activeItem.isMovie || activeItem.isEpisode {
            target = activeItem
        } else if activeItem.isSeries {
            target = await vm.resumeEpisodeForSeries(appState: appState)
        } else {
            target = nil
        }
        guard let target else { return }
        if !AppDelegate.allowsFreeRotation() {
            // Scroll to top before rotating so content isn't mid-scroll when landscape kicks in
            withAnimation(.easeOut(duration: 0.2)) {
                detailScrollProxy?.scrollTo("detailTop", anchor: .top)
            }
            try? await Task.sleep(for: .milliseconds(250))
            // Rotate to landscape BEFORE presenting the fullScreenCover
            // to avoid visible portrait→landscape jank during presentation.
            AppDelegate.orientationLock = .landscape
            PlayerContainerView.rotate(to: .landscapeRight)
            try? await Task.sleep(for: .milliseconds(300))
        }
        playRequest = PlayRequest(item: target, quality: quality)
    }

    @ViewBuilder
    private var playButtonContent: some View {
        let resumePos = activeItem.userData?.resumePositionSeconds
        let totalSecs = activeItem.runTimeTicks.map { Double($0) / 10_000_000 }
        let hasResume = (resumePos ?? 0) > 60

        if hasResume, let pos = resumePos, let total = totalSecs, total > 0 {
            // Resume style: play icon + progress bar + remaining time
            let progress = min(pos / total, 1)
            let remainingSecs = total - pos
            HStack(spacing: 12) {
                Image(systemName: "play.fill")
                    .font(.title2.weight(.semibold))

                // Capsule progress bar
                Capsule()
                    .fill(.black.opacity(0.15))
                    .frame(width: 80, height: 9)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(.black)
                            .frame(width: 80 * progress, height: 9)
                    }

                Text(playRemainingTimeString(remainingSecs))
                    .font(.callout.weight(.semibold))
                    .fixedSize()
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 28)
            .frame(height: 50)
            .background { Capsule().fill(.white) }
        } else {
            // Normal play button
            HStack(spacing: 8) {
                Image(systemName: "play.fill")
                playButtonLabel
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 48)
            .frame(height: 48)
            .background { Capsule().fill(.white) }
        }
    }

    private func playRemainingTimeString(_ seconds: Double) -> String {
        let totalMinutes = Int(seconds) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return String(format: AppState.currentBundle.localizedString(forKey: "%lld h %lld m", value: nil, table: nil), Int64(hours), Int64(minutes))
        } else {
            return String(format: AppState.currentBundle.localizedString(forKey: "%lld min", value: nil, table: nil), Int64(minutes))
        }
    }

    @ViewBuilder
    private var playButtonLabel: some View {
        if activeItem.isSeries {
            let ep = selectedSeason.flatMap { vm.resumeEpisode(seasonId: $0.id) }
            if let ep, let epNum = ep.indexNumber {
                Text(verbatim: String(format: String(localized: "Play  S%lldE%lld", bundle: AppState.currentBundle), Int64(ep.parentIndexNumber ?? 1), Int64(epNum)))
            } else {
                Text(String(localized: "Play", bundle: AppState.currentBundle))
            }
        } else {
            Text(String(localized: "Play", bundle: AppState.currentBundle))
        }
    }

    // MARK: - Helpers

    private func currentHighlightId(seasonId: String) -> String? {
        if activeItem.isEpisode { return activeItem.id }
        return vm.resumeEpisode(seasonId: seasonId)?.id
    }

    // MARK: - Similar / Recommendations

    private var similarSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "Recommendations", bundle: AppState.currentBundle))
                .font(.title3.bold())
                .padding(.horizontal, sectionInset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(vm.similarItems) { similar in
                        VStack(alignment: .leading, spacing: 4) {
                            NavigationLink(value: similar) {
                                PosterCardView(item: similar, serverURL: appState.serverURL, showYear: false,
                                               zoomId: "similar-" + similar.id)
                            }
                            .buttonStyle(.plain)
                            .zoomLink(itemId: similar.id, sourceId: "similar-" + similar.id)
                            HStack {
                                if let year = similar.productionYear {
                                    Text(String(year))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let ticks = similar.runTimeTicks, ticks > 0 {
                                    let mins = Int(Double(ticks) / 600_000_000)
                                    Text(String(format: String(localized: "%lld min", bundle: AppState.currentBundle), Int64(mins)))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .contextMenu {
                            Button {
                            } label: {
                                Label(String(localized: "Go to Detail", bundle: AppState.currentBundle), systemImage: "arrow.right.circle")
                            }
                        } preview: {
                            VStack(alignment: .leading, spacing: 4) {
                                PosterCardView(item: similar, serverURL: appState.serverURL, showYear: false, showShadow: false)
                                HStack {
                                    if let year = similar.productionYear {
                                        Text(String(year))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let ticks = similar.runTimeTicks, ticks > 0 {
                                        let mins = Int(Double(ticks) / 600_000_000)
                                        Text(String(format: String(localized: "%lld min", bundle: AppState.currentBundle), Int64(mins)))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding()
                        }
                    }
                }
                .padding(.horizontal, sectionInset)
                .padding(.vertical, 8)
            }
        }
    }

    private func similarCard(_ item: JellyfinItem, showShadow: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            PosterCardView(item: item, serverURL: appState.serverURL, showYear: false, showShadow: showShadow)
            HStack {
                if let year = item.productionYear {
                    Text(String(year))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let ticks = item.runTimeTicks, ticks > 0 {
                    let mins = Int(Double(ticks) / 600_000_000)
                    Text(String(format: String(localized: "%lld min", bundle: AppState.currentBundle), Int64(mins)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Cast

    private func castSection(people: [JellyfinPerson]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Cast & Crew", bundle: AppState.currentBundle))
                .font(.title3.bold())
                .padding(.horizontal, sectionInset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: horizontalSizeClass == .regular ? 18 : 14) {
                    ForEach(people.prefix(15)) { person in
                        CastCardView(person: person, serverURL: appState.serverURL)
                    }
                }
                .padding(.horizontal, sectionInset)
            }
        }
    }

    private func formatTimestamp(_ seconds: Double) -> String {
        let h = Int(seconds) / 3600
        let m = (Int(seconds) % 3600) / 60
        let s = Int(seconds) % 60
        if h > 0 { return String(format: "%02d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Episode Thumbnail Card

/// Icon and title close together, for small chips.
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}

struct EpisodeThumbnailView: View {
    let episode: JellyfinItem
    let serverURL: String
    let isCurrent: Bool
    var isDownloaded = false

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var cardWidth: CGFloat { horizontalSizeClass == .regular ? 260 : 160 }
    private var cardHeight: CGFloat { cardWidth * 9 / 16 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                FallbackAsyncImage(
                    primaryURL: DownloadManager.localPosterURL(itemId: episode.id)
                        ?? DownloadManager.localBackdropURL(itemId: episode.id)
                        ?? JellyfinAPI.shared.imageURL(serverURL: serverURL, itemId: episode.id, imageType: "Primary", maxWidth: Int(cardWidth * 2)),
                    fallbackURL: episode.seriesId.flatMap { sid in
                        DownloadManager.localBackdropURL(itemId: sid)
                            ?? JellyfinAPI.shared.backdropURL(serverURL: serverURL, itemId: sid, maxWidth: 640)
                    },
                    placeholder: RoundedRectangle(cornerRadius: 10)
                        .fill(Color(.systemGray5))
                        .overlay(Image(systemName: "play.rectangle").foregroundStyle(.tertiary))
                )
                .frame(width: cardWidth, height: cardHeight)
                .clipShape(RoundedRectangle(cornerRadius: 10))

                if let pos = episode.userData?.resumePositionSeconds,
                   let ticks = episode.runTimeTicks, ticks > 0 {
                    let progress = min(pos / (Double(ticks) / 10_000_000), 1.0)
                    VStack {
                        Spacer()
                        ProgressView(value: progress)
                            .tint(.white)
                            .padding(.horizontal, 6)
                            .padding(.bottom, 4)
                    }
                    .frame(width: cardWidth, height: cardHeight)
                }

                if isDownloaded {
                    VStack {
                        HStack {
                            Image(systemName: "arrow.down.circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, JGColor.success)
                                .font(.caption)
                                .padding(5)
                            Spacer()
                        }
                        Spacer()
                    }
                    .frame(width: cardWidth, height: cardHeight)
                }

                if episode.userData?.played == true {
                    VStack {
                        HStack {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.white)
                                .background(JGColor.success, in: Circle())
                                .font(.caption)
                                .padding(5)
                        }
                        Spacer()
                    }
                    .frame(width: cardWidth, height: cardHeight)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isCurrent ? Color.accentColor : Color.clear, lineWidth: 2.5)
            )

            if let ep = episode.indexNumber {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: EpisodeLabel.numberedTitle(ep, episode.name))
                        .font((horizontalSizeClass == .regular ? Font.subheadline : Font.caption).weight(isCurrent ? .semibold : .medium))
                        .foregroundStyle(isCurrent ? .primary : .secondary)
                        .lineLimit(horizontalSizeClass == .regular ? 1 : 2)
                    if horizontalSizeClass == .regular, let mins = episode.runtimeMinutes, mins > 0 {
                        Spacer(minLength: 4)
                        Text(String(format: AppState.currentBundle.localizedString(forKey: "%lld min", value: nil, table: nil), Int64(mins)))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: cardWidth, alignment: .leading)
            }

            if horizontalSizeClass == .regular, let overview = episode.overview, !overview.isEmpty {
                Text(overview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(width: cardWidth, alignment: .leading)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .hoverEffect(.lift)
    }
}

// MARK: - Logo Title

struct LogoTitleView: View {
    let title: String
    let logoURL: URL?
    var alignment: Alignment = .center

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var logoImage: UIImage?
    @State private var logoFailed = false
    @State private var loadedURL: URL?

    var body: some View {
        let maxW: CGFloat = horizontalSizeClass == .regular ? 380 : 260
        let maxH: CGFloat = horizontalSizeClass == .regular ? 115 : 100
        Group {
            if !logoFailed, logoURL != nil {
                if let uiImage = logoImage {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: maxW, maxHeight: maxH, alignment: alignment)
                        .shadow(color: .black.opacity(0.6), radius: 6)
                } else {
                    fallbackText.opacity(0)
                        .onAppear { loadLogo() }
                }
            } else {
                fallbackText
            }
        }
        .onChange(of: logoURL) { _, newURL in
            guard newURL != loadedURL else { return }
            logoImage = nil
            logoFailed = false
            loadLogo()
        }
    }

    private func loadLogo() {
        guard let url = logoURL, url != loadedURL else { return }
        loadedURL = url
        // Remote logos go through ImageCache: Home already warms the hero items' logos there,
        // so the detail page shows them at once instead of downloading again.
        if !url.isFileURL {
            if let cached = ImageCache.shared.memoryCachedImage(for: url) {
                logoImage = cached
                return
            }
            Task {
                if let img = await ImageCache.shared.fetch(url: url) { logoImage = img } else { logoFailed = true }
            }
            return
        }
        Task.detached(priority: .utility) {
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard let img = UIImage(data: data) else {
                    await MainActor.run { logoFailed = true }
                    return
                }
                await MainActor.run { logoImage = img }
            } catch {
                await MainActor.run { logoFailed = true }
            }
        }
    }

    private var fallbackText: some View {
        Text(title)
            .font(.system(size: 30, weight: .bold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 4)
            .lineLimit(3)
    }
}

// MARK: - Cast Card

struct CastCardView: View {
    let person: JellyfinPerson
    let serverURL: String
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var appState: AppState
    @State private var showDetail = false
    @State private var imageVersion = 0

    private var hasImage: Bool { person.primaryImageTag != nil }

    private var imageURL: URL? {
        if let local = DownloadManager.localPersonURL(personId: person.id) {
            return local
        }
        var items = [URLQueryItem(name: "maxWidth", value: "200")]
        if imageVersion > 0 {
            items.append(URLQueryItem(name: "v", value: "\(imageVersion)"))
        }
        // No force-unwrap: an invalid server address now yields nil instead of a crash.
        return JellyfinMediaRequestBuilder.url(serverURL: serverURL,
                                               path: "Items/\(person.id)/Images/Primary", queryItems: items)
    }

    private var placeholder: some View {
        Circle().fill(Color(.systemGray5))
            .overlay(
                Text(String(person.name.prefix(1)))
                    .font(.title2.bold())
                    .foregroundStyle(.secondary)
            )
    }

    private var isOffline: Bool { appState.manualOffline || appState.serverUnreachable }

    var body: some View {
        Button { if !isOffline { showDetail = true } } label: {
            VStack(spacing: 8) {
                FallbackAsyncImage(
                    primaryURL: imageURL,
                    fallbackURL: nil,
                    placeholder: placeholder
                )
                .frame(width: horizontalSizeClass == .regular ? 100 : 88, height: horizontalSizeClass == .regular ? 100 : 88)
                .clipShape(Circle())

                VStack(spacing: 2) {
                    Text(person.name)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if let role = person.role, !role.isEmpty {
                        Text(role)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(width: horizontalSizeClass == .regular ? 108 : 96)
            }
        }
        .buttonStyle(.plain)
        .hoverEffect(.lift)
        .sheet(isPresented: $showDetail) {
            PersonDetailView(person: person)
                .environmentObject(appState)
        }
        .task {
            guard !hasImage, !isOffline else { return }
            // No image tag yet. Jellyfin fetches person photos lazily, when the person item itself
            // is requested; the server answers once the photo is downloaded, so reload right after.
            let fetched = await JellyfinAPI.shared.ensurePersonMetadata(
                serverURL: appState.serverURL,
                personId: person.id,
                userId: appState.userId,
                token: appState.token
            )
            guard !Task.isCancelled else { return }
            imageVersion += 1
            guard !fetched else { return }
            // Fallback for servers that only refresh on explicit request (administrator accounts).
            await JellyfinAPI.shared.refreshItemMetadata(
                serverURL: appState.serverURL,
                itemId: person.id,
                token: appState.token
            )
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            imageVersion += 1
        }
    }
}

// MARK: - Conditional modifier helper

private extension View {
    @ViewBuilder
    func modify<Content: View>(@ViewBuilder _ transform: (Self) -> Content) -> some View {
        transform(self)
    }
}

/// The soft fade at the top of a detail page once it has scrolled past the picture: blur and a
/// little shade under the clock and the bar buttons, gone toward the content.
private struct DetailTopFade: View {
    var body: some View {
        GeometryReader { geo in
            let height = geo.safeAreaInsets.top + 64
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.25))
                .mask(LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.55),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom))
                .frame(height: height)
                .offset(y: -geo.safeAreaInsets.top)
        }
        .frame(height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Scroll parallax and pull-down stretch for the detail hero, applied without re-rendering the
/// page. Parallax: scrolling up, the picture moves at 60% of the page's speed. Stretch: pulled
/// down past the top, the hero grows from its bottom edge so it stays pinned to the screen's top.
private struct HeroScrollEffect: ViewModifier {
    enum Kind { case parallax, stretch }
    let kind: Kind
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.visualEffect { [kind] view, proxy in
                let minY = proxy.frame(in: .scrollView(axis: .vertical)).minY
                let height = max(proxy.size.height, 1)
                let pull = kind == .stretch ? max(0, minY) : 0
                let lag = kind == .parallax ? -min(0, minY) * 0.4 : 0
                return view
                    .scaleEffect(1 + pull / height, anchor: .bottom)
                    .offset(y: lag)
            }
        } else {
            content
        }
    }
}

/// Lets the zoom transition's own drag-to-close work on a page opened from a Home card: the
/// page's scroll view otherwise takes every downward drag at its top as a bounce, and the
/// system's card drag (the whole page following the finger, back into the card on release)
/// starts only now and then.
private struct PullDownToClose: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.background { CardDragHook().frame(width: 0, height: 0) }
        } else {
            content
        }
    }
}

/// Finds the page's scroll view and the zoom transition's swipe-down-to-close recognizer, and
/// makes the scroll view's pan wait for that recognizer to fail. At the top a downward drag is
/// then the system's card drag; any other drag fails it at once and scrolls as before.
private struct CardDragHook: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        DispatchQueue.main.async { context.coordinator.attach(from: view) }
    }

    final class Coordinator {
        private weak var linked: UIScrollView?

        private var attempts = 0

        func attach(from view: UIView) {
            guard linked == nil else { return }
            // During the opening zoom the recognizer may not be in place yet: try again shortly.
            defer {
                if linked == nil, attempts < 10 {
                    attempts += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak view] in
                        if let view { self?.attach(from: view) }
                    }
                }
            }
            guard view.window != nil else { return }
            // The hook sits beside the page's scroll view, not in it: look up the ancestors for
            // the largest scroll view (the page), not one of the horizontal rows inside it.
            var scrollView: UIScrollView?
            var ancestor = view.superview
            var levels = 0
            while let node = ancestor, scrollView == nil, levels < 10 {
                scrollView = Self.largestScrollView(in: node)
                ancestor = node.superview
                levels += 1
            }
            guard let scrollView else { return }
            // The swipe-down-to-close sits on a view above the page (the zoomed page's host).
            var node: UIView? = scrollView.superview
            while let current = node {
                if let swipe = current.gestureRecognizers?.first(where: {
                    String(describing: type(of: $0)).contains("ContentSwipeDismiss")
                }) {
                    scrollView.panGestureRecognizer.require(toFail: swipe)
                    linked = scrollView
                    return
                }
                node = current.superview
            }
        }

        private static func largestScrollView(in root: UIView) -> UIScrollView? {
            var best: UIScrollView?
            var stack = [root]
            while let node = stack.popLast() {
                if let sv = node as? UIScrollView, sv.bounds.height > 300,
                   sv.bounds.width * sv.bounds.height > (best.map { $0.bounds.width * $0.bounds.height } ?? 0) {
                    best = sv
                }
                stack.append(contentsOf: node.subviews)
            }
            return best
        }
    }
}
