import Combine
import SwiftUI

/// Wraps a downloaded item so its link never resolves through the host stack's generic
/// `JellyfinItem` destination (which would open the online detail).
struct DownloadedItemNav: Hashable {
    let item: JellyfinItem
}

/// Downloads: one list. Running downloads on top, then every downloaded movie and series.
/// A row opens the normal detail page in its downloads mode; swipe left to delete.
struct DownloadsView: View {
    /// true when pushed onto the Home stack (Settings → Downloads)
    /// instead of owning its own NavigationStack as a tab.
    var embedded = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var dm: DownloadManager
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    @State private var filter: Filter = .all
    @State private var deleteTarget: Entry? = nil
    @State private var cancelTarget: [String]? = nil
    @State private var showQueue = false
    @State private var freeSpace: Int64 = 0
    @State private var appearCount = 0
    @State private var pageHeight: CGFloat = 0
    @StateObject private var lineup = EpisodeLineup.shared
    @StateObject private var suggestions = DownloadSuggestions()
    @AppStorage(EpisodeLineup.autoKey) private var autoNext = false

    enum Filter: Hashable { case all, movies, series }

    /// One list row: a movie, or a series with its downloaded episodes.
    struct Entry: Identifiable {
        let id: String
        let isSeries: Bool
        let items: [DownloadedItem]
        var first: DownloadedItem { items[0] }
        var name: String { isSeries ? (first.seriesName ?? first.name) : first.name }
        var size: Int64 { items.compactMap(\.fileSize).reduce(0, +) }
        var latest: Date { items.map(\.addedDate).max() ?? .distantPast }
    }

    private var entries: [Entry] {
        let movies = dm.downloads.filter { !$0.isEpisode }
            .map { Entry(id: $0.id, isSeries: false, items: [$0]) }
        let series = Dictionary(grouping: dm.downloads.filter(\.isEpisode)) { $0.seriesId ?? $0.id }
            .map { Entry(id: $0.key, isSeries: true, items: $0.value) }
        return (movies + series).sorted { $0.latest > $1.latest }
    }

    /// A download that is running, paused or waiting.
    struct Pending: Identifiable {
        let id: String
        let name: String
        let seriesId: String?
        let seriesName: String?
        let season: Int?
        let episode: Int?
        /// Its row: the series, or the movie itself.
        var groupId: String { seriesId ?? id }
    }

    private var pending: [Pending] {
        dm.downloadOrder.compactMap { id in
            let meta = dm.pausedItems.first { $0.id == id }?.meta ?? dm.downloadQueue.first { $0.id == id }?.meta
            if let meta {
                return Pending(id: id, name: meta.name, seriesId: meta.isEpisode ? meta.seriesId : nil,
                               seriesName: meta.seriesName, season: meta.seasonNumber, episode: meta.episodeNumber)
            }
            guard let task = dm.activeTasks[id] else { return nil }
            return Pending(id: id, name: task.name, seriesId: task.seriesId, seriesName: task.seriesName,
                           season: nil, episode: nil)
        }
    }

    /// The picture at the top of the list, which colours the page background.
    private var tintURLs: [URL?] {
        let listed = Set(entries.map(\.id))
        if let p = pending.first(where: { !listed.contains($0.groupId) }) {
            return [DownloadManager.localPosterURL(itemId: p.groupId), remoteImage(itemId: p.groupId, type: "Primary")]
        }
        let top = entries.first {
            switch filter {
            case .all: true
            case .movies: !$0.isSeries
            case .series: $0.isSeries
            }
        }
        guard let top else { return [] }
        return [DownloadManager.localPosterURL(itemId: top.id),
                remoteImage(itemId: top.id, type: "Primary", serverURL: top.first.serverURL)]
    }

    private var isOffline: Bool {
        !networkMonitor.isConnected || appState.manualOffline || appState.serverUnreachable
    }

    private var pageTitle: some View {
        PageHeader(loc("Downloads"))
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func loc(_ key: String) -> String {
        AppState.currentBundle.localizedString(forKey: key, value: nil, table: nil)
    }

    var body: some View {
        if embedded { content } else { ItemStack { content } }
    }

    private var content: some View {
        let all = entries
        let shown = all.filter {
            switch filter {
            case .all: true
            case .movies: !$0.isSeries
            case .series: $0.isSeries
            }
        }
        let running = pending
        let isEmpty = all.isEmpty && running.isEmpty
        let listed = Set(all.map(\.id))
        // Downloads whose movie or series has nothing on the device yet get a row of their own.
        let newRows = Dictionary(grouping: running.filter { !listed.contains($0.groupId) }, by: \.groupId)
            .values.map { $0 }
            .filter { group in
                switch filter {
                case .all: true
                case .movies: group[0].seriesId == nil
                case .series: group[0].seriesId != nil
                }
            }
        // As a tab on iPhone the page draws its own title, at the same height as Home,
        // Explore and Live TV (the system's large title sits lower).
        let ownTitle = !embedded && horizontalSizeClass != .regular
        return List {
            if ownTitle { pageTitle }
            if isEmpty {
                if isOffline { offlineState(belowTitle: ownTitle) } else { emptyState }
            } else {
                if !running.isEmpty { queueRow(running.count) }
                if all.contains(where: \.isSeries) && all.contains(where: { !$0.isSeries }) {
                    filterBar
                }
                ForEach(newRows, id: \.first!.groupId) { pendingRow($0) }
                ForEach(shown) { entry in
                    entryRow(entry, running: running.filter { $0.groupId == entry.id })
                }
                if !all.isEmpty { storageFooter(all) }
                if all.contains(where: \.isSeries) { autoCard }
            }
        }
        .animation(.smooth(duration: 0.25), value: shown.map(\.id) + running.map(\.id))
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        // As a wide-screen tab the title is the tab bar's (iPad) or the toolbar one
        // `largeScreenPageTitle` adds (wide iPhone), as on the other tabs: no second title.
        .navigationTitle(ownTitle || !embedded ? "" : loc("Downloads"))
        .navigationBarTitleDisplayMode(ownTitle || !embedded ? .inline : .large)
        .navigationBarHidden(ownTitle)
        .modifier(OptionalLargeScreenTitle(enabled: !embedded, title: loc("Downloads")))
        .navigationDestination(for: DownloadedItemNav.self) { nav in
            ItemDetailView(item: nav.item, isFromDownloads: true)
        }
        .modifier(OwnItemDestination(enabled: !embedded))
        .alert(deleteTitle, isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )) {
            Button(loc("Delete"), role: .destructive) {
                deleteTarget?.items.forEach { dm.deleteDownload($0.id) }
                deleteTarget = nil
            }
            Button(loc("Cancel"), role: .cancel) { deleteTarget = nil }
        } message: {
            if let t = deleteTarget {
                Text(t.isSeries
                     ? String(format: loc("Remove all downloaded episodes of \"%@\"?"), t.name)
                     : String(format: loc("Remove \"%@\" from your downloads?"), t.name))
            }
        }
        .alert(loc("Cancel Download?"), isPresented: Binding(
            get: { cancelTarget != nil },
            set: { if !$0 { cancelTarget = nil } }
        )) {
            Button(loc("Cancel Download"), role: .destructive) {
                cancelTarget?.forEach { dm.cancelDownload($0) }
                cancelTarget = nil
            }
            Button(loc("Keep Downloading"), role: .cancel) { cancelTarget = nil }
        } message: {
            Text(loc("The part already downloaded will be removed."))
        }
        .task(id: "\(dm.downloads.count)|\(appearCount)") {
            freeSpace = Self.deviceFreeSpace()
            // Every visit: the user may have watched further on another device.
            for id in Set(dm.downloads.compactMap(\.seriesId)) {
                await lineup.load(seriesId: id, appState: appState, force: true)
            }
        }
        // A tool list like Settings: plain black, so grey secondary text keeps its contrast.
        .onAppear { appearCount += 1 }
        .contentTintPage(tintURLs)
        .sheet(isPresented: $showQueue) { DownloadQueueView() }
    }

    // MARK: - Queue

    /// "3 in Queue · 4.2 MB/s": opens the full list of running and waiting downloads.
    private func queueRow(_ count: Int) -> some View {
        let speed = dm.activeTasks.values.filter { !$0.isFailed }.reduce(0) { $0 + $1.speedBytesPerSec }
        return Button { showQueue = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .scaledFont(22, upTo: 32)
                    .foregroundStyle(JGColor.success)
                    .symbolEffect(.pulse, options: .repeating, isActive: speed > 0)
                Text(String(format: loc("%lld in Queue"), Int64(count)))
                    .font(.subheadline.weight(.semibold))
                if speed > 0 {
                    Text(DownloadQueueView.speedText(speed))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color(red: 0.11, green: 0.11, blue: 0.118), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 10, trailing: 20))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private var deleteTitle: String {
        deleteTarget?.isSeries == true ? loc("Delete All Episodes?") : loc("Delete Download?")
    }

    // MARK: - Automatic Download

    private var autoCard: some View {
        Toggle(isOn: $autoNext) {
            VStack(alignment: .leading, spacing: 2) {
                Text(loc("Download Next Automatically"))
                    .font(.subheadline.weight(.semibold))
                Text(loc("A watched episode is removed and the next one downloads. Wi-Fi only."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .tint(JGColor.success)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(red: 0.11, green: 0.11, blue: 0.118), in: RoundedRectangle(cornerRadius: 12))
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 20, trailing: 20))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    // MARK: - Storage

    private func storageFooter(_ all: [Entry]) -> some View {
        let total = all.reduce(Int64(0)) { $0 + $1.size }
        let parts = [total.sizeText, freeSpace > 0 ? String(format: loc("%@ free"), freeSpace.sizeText) : nil]
        return Text(parts.compactMap { $0 }.joined(separator: " · "))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .listRowInsets(EdgeInsets(top: 16, leading: 20, bottom: 12, trailing: 20))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    nonisolated static func deviceFreeSpace() -> Int64 {
        let values = try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            chip(loc("All"), .all)
            chip(loc("Movies"), .movies)
            chip(loc("Series"), .series)
            Spacer()
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 10, trailing: 20))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private func chip(_ title: String, _ value: Filter) -> some View {
        let selected = filter == value
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) { filter = value }
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? .black : .white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(selected ? Color.white : Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Nothing can be downloaded now, so the page says that instead of asking for it. In the middle
    /// of the page, as on the offline Home; with large text it grows and scrolls.
    private func offlineState(belowTitle: Bool) -> some View {
        OfflineEmptyState()
            .frame(maxWidth: .infinity, minHeight: max(0, pageHeight - (belowTitle ? 120 : 0)))
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    /// What to do here, and what the person is watching anyway, one tap away.
    @ViewBuilder
    private var emptyState: some View {
        // On a wide page a list would hang at the left edge, far from the words in the middle.
        let isWide = horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize
        VStack(spacing: 8) {
            WindowSeat()
                .padding(.bottom, 8)
            Text(loc("No Downloads"))
                .font(.headline)
            Text(loc("Download movies and episodes to watch them without a connection."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .padding(.top, isWide ? 56 : 12)
        .padding(.bottom, isWide ? 40 : 24)
        .listRowInsets(EdgeInsets(top: 0, leading: 32, bottom: 0, trailing: 32))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .task { await suggestions.load(appState: appState) }

        if !suggestions.items.isEmpty {
            Text(loc(suggestions.areLatest ? "Latest Movies" : "Recommendations"))
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: isWide ? .center : .leading)
                .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 6, trailing: 20))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            if isWide {
                HStack(alignment: .top, spacing: 20) {
                    ForEach(suggestions.items) { suggestionCard($0) }
                }
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets(top: 8, leading: 36, bottom: 40, trailing: 36))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else {
                ForEach(suggestions.items) { suggestionRow($0) }
            }
        }
    }

    private func suggestionRow(_ item: JellyfinItem) -> some View {
        HStack(spacing: 12) {
            suggestionPoster(item)
                .frame(width: 64, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 3) {
                suggestionWords(item)
            }
            Spacer(minLength: 4)
        }
        .listRowInsets(EdgeInsets(top: 7, leading: 20, bottom: 7, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    /// The same on a wide page, where they stand side by side.
    private func suggestionCard(_ item: JellyfinItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Color.clear
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay { suggestionPoster(item) }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.bottom, 7)
            suggestionWords(item)
        }
        .frame(maxWidth: 156)
    }

    private func suggestionPoster(_ item: JellyfinItem) -> some View {
        FallbackAsyncImage(
            primaryURL: remoteImage(itemId: item.seriesId ?? item.id, type: "Primary"),
            fallbackURL: nil,
            placeholder: Color(.systemGray5)
                .overlay(Image(systemName: item.isEpisode ? "tv" : "film").foregroundStyle(.secondary).font(.caption))
        )
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func suggestionWords(_ item: JellyfinItem) -> some View {
        let details = item.isEpisode
            ? [EpisodeLabel.tag(season: item.parentIndexNumber, episode: item.indexNumber), item.name]
            : [item.productionYear.map(String.init) ?? "",
               item.runtimeMinutes.map { String(format: loc("%lld min"), Int64($0)) } ?? ""]
        // The original file, as the button after a finished episode does; its size says what to expect.
        let size = item.mediaSources?.first?.size.map { " · " + $0.sizeText } ?? ""
        Text(item.seriesName ?? item.name)
            .font(.body.weight(.semibold))
            .lineLimit(2)
        Text(details.filter { !$0.isEmpty }.joined(separator: " · "))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        Button {
            appState.withPro { lineup.download(item, likeSeries: item.seriesId ?? item.id, dm: dm, appState: appState) }
        } label: {
            downloadCapsule(loc("Download") + size)
        }
        .buttonStyle(.borderless)
        .padding(.top, 3)
    }

    private func downloadCapsule(_ title: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.down.circle.fill")
            Text(title)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.12), in: Capsule())
    }

    // MARK: - Downloaded Rows

    private func entryRow(_ entry: Entry, running: [Pending]) -> some View {
        let status = watchStatus(entry)
        let nav = DownloadedItemNav(item: entry.isSeries ? seriesItem(entry.first) : (DownloadManager.loadItemDetails(itemId: entry.id) ?? entry.first.toJellyfinItem()))
        // The link sits behind the row so the "download next" button keeps its own tap.
        return HStack(spacing: 12) {
                poster(entry, progress: status.progress)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(2)
                    Text(subtitle(entry))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let text = status.text {
                        Text(text)
                            .font(.subheadline)
                            .foregroundStyle(status.done ? JGColor.success : .secondary)
                            .lineLimit(1)
                    }
                    if !running.isEmpty {
                        pendingLine(running)
                    } else if entry.isSeries {
                        nextButton(entry)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        .background { NavigationLink(value: nav) { EmptyView() }.opacity(0) }
        .listRowInsets(EdgeInsets(top: 7, leading: 20, bottom: 7, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { deleteTarget = entry } label: {
                Label(loc("Delete"), systemImage: "trash")
            }
        }
        .contextMenu {
            if !running.isEmpty {
                Button(role: .destructive) { cancelTarget = running.map(\.id) } label: {
                    Label(loc("Cancel Download"), systemImage: "xmark")
                }
            }
            Button(role: .destructive) { deleteTarget = entry } label: {
                Label(entry.isSeries ? loc("Delete All Downloads") : loc("Delete Download"), systemImage: "trash")
            }
        }
    }

    /// Where the user is with a movie or a downloaded series.
    struct WatchStatus {
        var text: String? = nil
        var done = false
        var progress: Double = 0
    }

    private func watchStatus(_ entry: Entry) -> WatchStatus {
        let ordered = entry.items.sorted {
            ($0.seasonNumber ?? 0, $0.episodeNumber ?? 0) < ($1.seasonNumber ?? 0, $1.episodeNumber ?? 0)
        }
        var firstUnwatched: DownloadedItem?
        for dl in ordered {
            // Fresh watch data from the server when there is some; else what was saved with the file.
            let fresh = dl.seriesId.flatMap { lineup.episode(dl.id, seriesId: $0) }
            let details = fresh ?? DownloadManager.loadItemDetails(itemId: dl.id)
            let total = Double(dl.runTimeTicks ?? details?.runTimeTicks ?? 0) / 10_000_000
            let position = max(Double(details?.userData?.playbackPositionTicks ?? 0) / 10_000_000,
                               LocalPlaybackStore.position(for: dl.id))
            let played = details?.userData?.played == true || (total > 0 && position >= total * 0.95)
            if played { continue }
            if position > 30, total > 0 {
                let left = String(format: loc("%@ left"),
                                  String(format: loc("%lld min"), Int64(max(1, Int((total - position) / 60)))))
                let text = entry.isSeries
                    ? String(format: loc("Continue: %@"),
                             "\(EpisodeLabel.tag(season: dl.seasonNumber, episode: dl.episodeNumber)) · \(left)")
                    : left
                return WatchStatus(text: text, progress: position / total)
            }
            if firstUnwatched == nil { firstUnwatched = dl }
        }
        if let next = firstUnwatched {
            guard entry.isSeries else { return WatchStatus() }
            return WatchStatus(text: String(format: loc("Up Next: %@"),
                                            EpisodeLabel.tag(season: next.seasonNumber, episode: next.episodeNumber)))
        }
        return WatchStatus(text: "✓ " + loc("Watched · can be removed"), done: true)
    }

    /// One tap: the episode after the last downloaded one, in the same quality.
    @ViewBuilder
    private func nextButton(_ entry: Entry) -> some View {
        if let next = lineup.nextToDownload(seriesId: entry.id, dm: dm) {
            Button {
                appState.withPro { lineup.download(next, likeSeries: entry.id, dm: dm, appState: appState) }
            } label: {
                downloadCapsule(String(format: loc("Download %@"),
                                       EpisodeLabel.tag(season: next.parentIndexNumber, episode: next.indexNumber)))
            }
            .buttonStyle(.borderless)
            .padding(.top, 3)
        }
    }

    /// 2:3 poster with the watched part under it.
    private func poster(_ entry: Entry, progress: Double) -> some View {
        FallbackAsyncImage(
            primaryURL: DownloadManager.localPosterURL(itemId: entry.id)
                ?? remoteImage(itemId: entry.id, type: "Primary", serverURL: entry.first.serverURL),
            fallbackURL: DownloadManager.localBackdropURL(itemId: entry.id),
            placeholder: Color(.systemGray5)
                .overlay(Image(systemName: entry.isSeries ? "tv" : "film").foregroundStyle(.secondary).font(.caption))
        )
        .frame(width: 64, height: 96)
        .overlay(alignment: .bottom) {
            if progress > 0.01 {
                ProgressView(value: progress)
                    .tint(.white)
                    .padding(.horizontal, 5)
                    .padding(.bottom, 4)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private func subtitle(_ entry: Entry) -> String {
        var parts: [String] = []
        if entry.isSeries {
            let n = entry.items.count
            parts.append(n == 1 ? loc("1 Episode") : String(format: loc("%lld Episodes"), Int64(n)))
        } else {
            if let year = entry.first.productionYear { parts.append("\(year)") }
            if let ticks = entry.first.runTimeTicks, ticks > 0 {
                let minutes = Int(ticks / 10_000_000 / 60)
                parts.append(minutes >= 60
                    ? String(format: loc("%lld h %lld m"), Int64(minutes / 60), Int64(minutes % 60))
                    : String(format: loc("%lld min"), Int64(minutes)))
            }
        }
        if entry.size > 0 { parts.append(entry.size.sizeText) }
        // A converted copy says so; the original file needs no label.
        let qualities = Set(entry.items.map(\.quality))
        if qualities.count == 1, let q = qualities.first, q != "Direct" { parts.append(entry.first.qualityDisplayName) }
        return parts.joined(separator: " · ")
    }

    private func seriesItem(_ first: DownloadedItem) -> JellyfinItem {
        JellyfinItem(
            id: first.seriesId ?? first.id,
            name: first.seriesName ?? first.name,
            type: "Series",
            overview: nil, productionYear: nil,
            communityRating: nil, criticRating: nil,
            runTimeTicks: nil, seriesName: nil, seriesId: nil,
            seasonName: nil, indexNumber: nil, parentIndexNumber: nil,
            userData: nil, imageBlurHashes: nil,
            primaryImageAspectRatio: nil, genres: nil,
            officialRating: nil, taglines: nil, people: nil,
            premiereDate: nil, mediaStreams: nil, mediaSources: nil,
            childCount: nil, providerIds: nil,
            endDate: nil, productionLocations: nil, imageTags: nil, backdropImageTags: nil,
            channelNumber: nil, currentProgram: nil
        )
    }

    /// AsyncImage cannot send headers → token as `ApiKey` query.
    private func remoteImage(itemId: String, type: String, serverURL: String? = nil) -> URL? {
        JellyfinMediaRequestBuilder.mediaURL(
            serverURL: serverURL ?? appState.serverURL, path: "Items/\(itemId)/Images/\(type)",
            queryItems: [URLQueryItem(name: "maxWidth", value: "240")],
            token: appState.token)
    }

    // MARK: - Running Downloads

    /// A movie or series with nothing on the device yet, while its download runs.
    private func pendingRow(_ group: [Pending]) -> some View {
        let first = group[0]
        return HStack(spacing: 12) {
            FallbackAsyncImage(
                primaryURL: DownloadManager.localPosterURL(itemId: first.groupId)
                    ?? remoteImage(itemId: first.groupId, type: "Primary"),
                fallbackURL: nil,
                placeholder: Color(.systemGray5)
            )
            .frame(width: 64, height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .opacity(0.6)
            VStack(alignment: .leading, spacing: 3) {
                Text(first.seriesName ?? first.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(2)
                pendingLine(group)
            }
            Spacer(minLength: 0)
        }
        .listRowInsets(EdgeInsets(top: 7, leading: 20, bottom: 7, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { cancelTarget = group.map(\.id) } label: {
                Label(loc("Cancel"), systemImage: "xmark")
            }
        }
    }

    /// "S1 · E22 · Downloading · 38%" with the one control it needs; more waiting ones as "+2".
    private func pendingLine(_ group: [Pending]) -> some View {
        let shown = group.first { dm.activeTasks[$0.id] != nil } ?? group[0]
        let id = shown.id
        let task = dm.activeTasks[id]
        let paused = task == nil ? dm.pausedItems.first { $0.id == id } : nil
        let progress = task?.progress ?? paused?.progress ?? 0
        let state: String = if let task {
            task.isFailed ? loc("Failed")
                // An original file fetched in an MP4 box (AV1) is not converted: no "Transcoding".
                : task.isTranscoding && !task.isDirect ? loc("Transcoding") : loc("Downloading")
        } else if paused != nil {
            loc("Paused")
        } else {
            loc("Waiting")
        }
        let tag = shown.seriesId != nil
            ? (shown.season != nil ? EpisodeLabel.tag(season: shown.season, episode: shown.episode) : shown.name)
            : nil
        return HStack(spacing: 8) {
            Group {
                if let task {
                    if task.isFailed {
                        controlIcon("exclamationmark.circle.fill", color: JGColor.danger)
                    } else if task.isTranscoding {
                        // Transcoding can't be paused: the control stops it (with a question).
                        Button { cancelTarget = [id] } label: {
                            ring(task.progress, color: JGColor.warning, symbol: "stop.fill")
                        }
                    } else {
                        Button { dm.pauseDownload(id) } label: {
                            ring(task.progress, color: task.isDirect ? JGColor.success : .white, symbol: "pause.fill")
                        }
                    }
                } else if let paused {
                    Button { dm.resumeDownload(id, appState: appState) } label: {
                        if paused.isTranscoding {
                            controlIcon("arrow.clockwise.circle", color: .white)
                        } else {
                            ring(paused.progress, color: .secondary, symbol: "arrow.down")
                        }
                    }
                } else {
                    controlIcon("clock", color: .secondary)
                }
            }
            .buttonStyle(.borderless)
            HStack(spacing: 0) {
                Text([tag, state].compactMap { $0 }.joined(separator: " · "))
                if task != nil || paused != nil, !(task?.isFailed ?? false) {
                    Text(verbatim: " · ")
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                }
                if group.count > 1 { Text(verbatim: " · +\(group.count - 1)") }
            }
            .font(.caption)
            .foregroundStyle(task?.isFailed == true ? JGColor.danger : .secondary)
            .lineLimit(1)
            .monospacedDigit()
        }
        .padding(.top, 3)
    }

    /// Progress ring with a small symbol inside — the symbol says what a tap does.
    private func ring(_ progress: Double, color: Color, symbol: String) -> some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.18), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(0.02, progress))
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.3), value: progress)
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: 32, height: 32)
        .contentShape(Circle())
    }

    private func controlIcon(_ name: String, color: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 24))
            .foregroundStyle(color)
            .frame(width: 32, height: 32)
    }

}

/// Registers the `JellyfinItem` destination only when DownloadsView owns its stack;
/// when pushed, the host stack already provides one.
private struct OwnItemDestination: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.navigationDestination(for: JellyfinItem.self) { item in
                ItemDetailView(item: item, isFromDownloads: true)
            }
        } else {
            content
        }
    }
}

/// The page name in the navigation bar on an unfolded iPhone Duo (see `LargeScreenPageTitle`),
/// only where Downloads is a tab of its own.
private struct OptionalLargeScreenTitle: ViewModifier {
    let enabled: Bool
    let title: String

    func body(content: Content) -> some View {
        if enabled { content.largeScreenPageTitle(title) } else { content }
    }
}

// MARK: - Suggestions

/// What to download first: what the person is in the middle of, then the episodes that come next.
/// Whoever has watched nothing yet gets the newest movies.
@MainActor
private final class DownloadSuggestions: ObservableObject {
    @Published private(set) var items: [JellyfinItem] = []
    private(set) var areLatest = false
    private var loadedFor: String?

    func load(appState: AppState) async {
        let server = appState.serverURL, user = appState.userId, token = appState.token
        guard NetworkMonitor.shared.isConnected, !appState.manualOffline, !appState.serverUnreachable,
              loadedFor != server + user else { return }
        async let started = try? JellyfinAPI.shared.getContinueWatching(serverURL: server, userId: user, token: token)
        async let next = try? JellyfinAPI.shared.getNextUp(serverURL: server, userId: user, token: token)
        let (startedItems, nextItems) = await (started, next)
        guard !Task.isCancelled, startedItems != nil || nextItems != nil else { return }
        var seen = Set<String>()
        var found = Array(((startedItems ?? []) + (nextItems ?? []))
            .filter { ($0.isMovie || $0.isEpisode) && seen.insert($0.seriesId ?? $0.id).inserted }
            .prefix(4))
        let isNew = found.isEmpty
        if isNew {
            guard let latest = try? await JellyfinAPI.shared.getItems(
                serverURL: server, userId: user, token: token, itemTypes: ["Movie"],
                sortBy: "DateCreated", sortOrder: "Descending", limit: 4, recursive: true,
                filters: "IsUnplayed") else { return }
            guard !Task.isCancelled else { return }
            found = latest.items
        }
        areLatest = isNew
        items = found
        loadedFor = server + user
    }
}
