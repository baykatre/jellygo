import Foundation
import Combine

/// What comes next for a downloaded series: its episodes in order, the next one to download,
/// and (when turned on) swapping a finished downloaded episode for the next one on Wi-Fi.
@MainActor
final class EpisodeLineup: ObservableObject {
    static let shared = EpisodeLineup()

    /// Settings key: delete a watched downloaded episode and download the next one.
    static let autoKey = "autoDownloadNext"

    /// Every episode of a series, in season/episode order, keyed by series id.
    @Published private(set) var episodes: [String: [JellyfinItem]] = [:]

    private var observer: AnyCancellable?

    private init() {
        observer = NotificationCenter.default.publisher(for: .playbackStopped)
            .sink { [weak self] note in
                guard let id = note.object as? String else { return }
                Task { await self?.playbackStopped(itemId: id) }
            }
    }

    // MARK: - Episodes

    func load(seriesId: String, appState: AppState, force: Bool = false) async {
        guard force || episodes[seriesId] == nil,
              NetworkMonitor.shared.isConnected, !appState.manualOffline else { return }
        guard let response = try? await JellyfinAPI.shared.getItems(
            serverURL: appState.serverURL, userId: appState.userId, token: appState.token,
            parentId: seriesId, itemTypes: ["Episode"],
            sortBy: "ParentIndexNumber,IndexNumber", limit: 1000, recursive: true
        ) else { return }
        episodes[seriesId] = response.items.filter { ($0.parentIndexNumber ?? 0) > 0 }
    }

    /// Where the user is in the series: the episode after the last one watched (anywhere).
    /// Watched means played on the server, or watched near its end on this device.
    func watchPoint(seriesId: String) -> Int? {
        guard let all = episodes[seriesId], !all.isEmpty else { return nil }
        let lastWatched = all.lastIndex { ep in
            if ep.userData?.played == true { return true }
            let total = Double(ep.runTimeTicks ?? 0) / 10_000_000
            return total > 0 && LocalPlaybackStore.position(for: ep.id) >= total * 0.95
        }
        return (lastWatched ?? -1) + 1
    }

    /// The first episode from the user's watch point on that isn't on the device or on its way —
    /// so the suggestion follows where the user is, not the last file downloaded.
    func nextToDownload(seriesId: String, dm: DownloadManager) -> JellyfinItem? {
        guard let all = episodes[seriesId], let start = watchPoint(seriesId: seriesId),
              start < all.count else { return nil }
        return all[start...].first {
            !dm.isDownloaded($0.id) && !dm.isDownloading($0.id) && !dm.isQueued($0.id) && !dm.isPaused($0.id)
        }
    }

    /// The server's current watch data for an episode, when the series has been loaded.
    func episode(_ id: String, seriesId: String) -> JellyfinItem? {
        episodes[seriesId]?.first { $0.id == id }
    }

    /// Downloads an episode in the quality the series' other downloads use.
    func download(_ episode: JellyfinItem, likeSeries seriesId: String, dm: DownloadManager, appState: AppState) {
        let quality = dm.downloads
            .filter { $0.seriesId == seriesId }
            .max { $0.addedDate < $1.addedDate }?.quality ?? "Direct"
        let url: URL?
        if let bitrate = Self.bitrate(for: quality) {
            url = DownloadManager.transcodedURL(itemId: episode.id, serverURL: appState.serverURL,
                                                token: appState.token, maxBitrate: bitrate)
        } else {
            url = DownloadManager.directURL(itemId: episode.id, item: episode,
                                            serverURL: appState.serverURL, token: appState.token)
        }
        guard let url else { return }
        DownloadManager.saveItemDetails(episode)
        dm.startDownload(item: episode, qualityLabel: quality, downloadURL: url, appState: appState)
        guard dm.isDownloading(episode.id) || dm.isQueued(episode.id) else { return }   // the paywall came up instead
        // What the detail page saves with a download: all details, and the subtitles.
        let server = appState.serverURL, user = appState.userId, token = appState.token
        Task {
            if let seriesId = episode.seriesId, DownloadManager.loadItemDetails(itemId: seriesId) == nil,
               let series = try? await JellyfinAPI.shared.getItemDetails(
                   serverURL: server, itemId: seriesId, userId: user, token: token) {
                DownloadManager.saveItemDetails(series)
            }
            guard let full = try? await JellyfinAPI.shared.getItemDetails(
                serverURL: server, itemId: episode.id, userId: user, token: token) else { return }
            DownloadManager.saveItemDetails(full)
            let subtitles = full.mediaStreams?.filter(\.canDownloadAsSRT) ?? []
            if !subtitles.isEmpty {
                dm.downloadSubtitles(itemId: full.id, mediaSourceId: full.mediaSources?.first?.id ?? full.id,
                                     streams: subtitles, serverURL: server, token: token)
            }
        }
    }

    private static func bitrate(for label: String) -> Int? {
        switch label {
        case "1080p": 8_000_000
        case "720p":  4_000_000
        case "480p":  2_000_000
        case "360p":  1_000_000
        default:      nil
        }
    }

    // MARK: - Automatic

    /// A downloaded episode finished: on Wi-Fi, fetch the next one and remove the watched one.
    private func playbackStopped(itemId: String) async {
        guard UserDefaults.standard.bool(forKey: Self.autoKey),
              let appState = AppState.shared,
              NetworkMonitor.shared.isConnected, NetworkMonitor.shared.isWiFi, !appState.manualOffline
        else { return }
        let dm = DownloadManager.shared
        guard let dl = dm.downloads.first(where: { $0.id == itemId }), dl.isEpisode,
              let seriesId = dl.seriesId else { return }
        // The server decides "watched" (it marks an episode played near its end).
        guard let fresh = try? await JellyfinAPI.shared.getItemDetails(
            serverURL: appState.serverURL, itemId: itemId, userId: appState.userId, token: appState.token),
              fresh.userData?.played == true else { return }
        // …and this playback must have reached the end too: re-watching a few minutes of an
        // episode that was already played must not delete it.
        let total = Double(fresh.runTimeTicks ?? dl.runTimeTicks ?? 0) / 10_000_000
        guard total > 0, LocalPlaybackStore.position(for: itemId) >= total * 0.88 else { return }
        await load(seriesId: seriesId, appState: appState, force: true)
        if let next = nextToDownload(seriesId: seriesId, dm: dm) {
            download(next, likeSeries: seriesId, dm: dm, appState: appState)
        }
        dm.deleteDownload(itemId)
    }
}
