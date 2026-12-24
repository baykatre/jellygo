import Foundation

/// Persists playback positions for locally downloaded files using UserDefaults.
enum LocalPlaybackStore {
    private static func key(for itemId: String) -> String { "localPos.\(itemId)" }
    private static let pendingKey = "localPos.pendingSync"
    private static let pendingDatesKey = "localPos.pendingSyncDates"
    private static let watchedDatesKey = "localPos.watchedDates"

    static func savePosition(_ seconds: Double, for itemId: String) {
        guard seconds > 0 else { return }
        UserDefaults.standard.set(seconds, forKey: key(for: itemId))
        // Mark this item as needing sync to server
        var pending = pendingSyncItems()
        pending[itemId] = seconds
        UserDefaults.standard.set(pending, forKey: pendingKey)
        var dates = pendingDates()
        dates[itemId] = Date().timeIntervalSince1970
        UserDefaults.standard.set(dates, forKey: pendingDatesKey)
        var watched = watchedDates()
        watched[itemId] = Date().timeIntervalSince1970
        UserDefaults.standard.set(watched, forKey: watchedDatesKey)
    }

    /// When each title was last played on this device. Unlike `pendingDates` they stay after the sync.
    static func watchedDates() -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: watchedDatesKey) as? [String: Double] ?? [:]
    }

    static func position(for itemId: String) -> Double {
        UserDefaults.standard.double(forKey: key(for: itemId))
    }

    static func clear(for itemId: String) {
        UserDefaults.standard.removeObject(forKey: key(for: itemId))
        var watched = watchedDates()
        watched.removeValue(forKey: itemId)
        UserDefaults.standard.set(watched, forKey: watchedDatesKey)
        markSynced(itemId)
    }

    // MARK: - Pending Sync

    /// Returns items whose playback positions haven't been synced to the server yet.
    static func pendingSyncItems() -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: pendingKey) as? [String: Double] ?? [:]
    }

    /// When each pending position was saved (missing for those saved by older versions).
    private static func pendingDates() -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: pendingDatesKey) as? [String: Double] ?? [:]
    }

    /// Marks an item as synced (removes from pending). With `seconds`, only if that is still the
    /// saved position: a newer one may have been saved while the report was on its way.
    static func markSynced(_ itemId: String, seconds: Double? = nil) {
        var pending = pendingSyncItems()
        if let seconds, pending[itemId] != seconds { return }
        pending.removeValue(forKey: itemId)
        UserDefaults.standard.set(pending, forKey: pendingKey)
        var dates = pendingDates()
        dates.removeValue(forKey: itemId)
        UserDefaults.standard.set(dates, forKey: pendingDatesKey)
    }

    /// Whether a position that never reached the server should still be sent. The server stores
    /// whatever it is told, so an old position would undo what was watched since on another device.
    static func shouldSend(seconds: Double, savedAt: Date?, server: JellyfinUserData?) -> Bool {
        guard let server else { return true }
        guard let savedAt else {
            return server.played != true && seconds > (server.resumePositionSeconds ?? 0)
        }
        guard let lastPlayed = server.lastPlayed else { return true }
        return savedAt > lastPlayed
    }

    /// Sends the positions the server has not got yet (watched offline, or the report was lost).
    /// What cannot be sent now stays pending.
    static func syncPendingPositions(serverURL: String, userId: String, token: String) async {
        let pending = pendingSyncItems()
        let dates = pendingDates()
        for (itemId, seconds) in pending {
            guard let item = try? await JellyfinAPI.shared.getItemDetails(
                serverURL: serverURL, itemId: itemId, userId: userId, token: token) else { continue }
            let savedAt = dates[itemId].map { Date(timeIntervalSince1970: $0) }
            if shouldSend(seconds: seconds, savedAt: savedAt, server: item.userData) {
                let reported = await JellyfinAPI.shared.reportPlaybackStopped(
                    serverURL: serverURL, itemId: itemId,
                    positionTicks: Int64(seconds * 10_000_000), token: token)
                guard reported else { continue }
            }
            markSynced(itemId, seconds: seconds)
        }
    }
}
