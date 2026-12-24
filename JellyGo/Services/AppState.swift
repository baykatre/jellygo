import SwiftUI
import Combine
import Network

// MARK: - Saved Account

struct SavedAccount: Codable, Identifiable, Equatable {
    let userId: String
    let username: String
    let serverURL: String
    let serverName: String
    var serverId: String?                       // Jellyfin server UUID — nil for migrated accounts
    var alias: String?                          // user-defined label, e.g. "Home", "Remote"
    var id: String { "\(userId)@\(serverURL)" } // composite — same user, different URL = separate

    /// Keychain key shared across all URL variants of the same user+server pair.
    /// Falls back to URL-based key for accounts without serverId (migration compat).
    var tokenKey: String {
        if let sid = serverId, !sid.isEmpty { return "\(userId)@\(sid)" }
        return "\(userId)@\(serverURL)"
    }

    /// Shows alias if set, otherwise the host portion of the URL.
    var displayLabel: String {
        if let a = alias, !a.isEmpty { return a }
        return URL(string: serverURL)?.host ?? serverURL
    }
}

// MARK: - Enums

/// Stored under the names of 1.3.4.
enum PlayerEngine: String, CaseIterable, Identifiable {
    /// Our interface: AVPlayer, and KSPlayer for what it cannot play. "KSPlayer" up to 1.3.4.
    case automatic = "KSPlayer"
    /// Our interface, always with KSPlayer.
    case ksPlayer = "AlwaysKSPlayer"
    /// Our interface, with VLC.
    case vlc = "VLC"
    /// Apple's interface, which takes nothing but an `AVPlayer`.
    case apple = "Apple"
    var id: String { rawValue }
    var interfaceName: String { self == .apple ? "Apple" : "JellyGo" }
}

/// A row of Home that can be hidden and moved.
enum HomeSection: String, CaseIterable, Identifiable {
    case continueWatching, nextUp, latestMovies, latestShows
    var id: String { rawValue }

    static let orderKey = "jellygo.homeSectionOrder"

    /// The saved order. A row added by a later version comes at the end.
    static func stored() -> [HomeSection] {
        let saved = (UserDefaults.standard.stringArray(forKey: orderKey) ?? []).compactMap(HomeSection.init)
        return saved + allCases.filter { !saved.contains($0) }
    }

    var title: String {
        let bundle = AppState.currentBundle
        return switch self {
        case .continueWatching: String(localized: "Continue Watching", bundle: bundle)
        case .nextUp: String(localized: "Next Up", bundle: bundle)
        case .latestMovies: String(localized: "Latest Movies", bundle: bundle)
        case .latestShows: String(localized: "Latest TV Shows", bundle: bundle)
        }
    }
}

enum VideoQuality: String, CaseIterable, Identifiable {
    /// The server decides: direct play, container change (remux) or transcode, based on
    /// what this device and engine decode (see `JellyfinAPI.getPlaybackInfo`).
    case auto   = "Auto"
    /// The original file as-is, without asking the server anything.
    case direct = "Direct"
    case p1080  = "1080p"
    case p720   = "720p"
    case p480   = "480p"

    var id: String { rawValue }

    // Keep the stored identifiers compatible with existing preferences and downloads.
    var displayName: String { Self.displayName(for: rawValue) }

    static func displayName(for storedValue: String) -> String {
        switch storedValue {
        case "1080p": return "8 Mbps"
        case "720p": return "4 Mbps"
        case "480p": return "2 Mbps"
        case "360p": return "1 Mbps"
        case "Auto": return String(localized: "Auto", bundle: AppState.currentBundle)
        case "Direct": return String(localized: "Direct", bundle: AppState.currentBundle)
        default: return storedValue
        }
    }

    /// nil = no limit (Jellyfin decides). Direct uses the raw stream URL.
    var maxBitrate: Int? {
        switch self {
        case .auto, .direct: return nil
        case .p1080:  return 8_000_000
        case .p720:   return 4_000_000
        case .p480:   return 2_000_000
        }
    }

    /// Direct play: skip PlaybackInfo entirely, stream the file as-is.
    var forceDirectPlay: Bool { self == .direct }

    /// A bitrate cap the user picked; the server re-encodes only when the source exceeds it.
    var isManualBitrate: Bool { maxBitrate != nil }

    /// No longer needs resolution — always returns self.
    var resolved: VideoQuality { self }

    /// What can be chosen for an item. Channels of an external list do not pass through the
    /// server, so nobody could lower their bitrate.
    static func choices(for item: JellyfinItem) -> [VideoQuality] {
        ExternalLiveTvID.isExternal(item.id) ? allCases.filter { !$0.isManualBitrate } : allCases
    }
}

// MARK: - Network Monitor

final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "jellygo.network", qos: .utility)

    @Published private(set) var isWiFi: Bool = true
    @Published var isConnected: Bool = true
    /// Mobile data, or Wi-Fi from a phone's hotspot: the network the system counts as metered.
    @Published private(set) var isExpensive: Bool = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi)
            let connected = path.status == .satisfied
            let expensive = path.isExpensive
            DispatchQueue.main.async {
                self?.isWiFi = wifi
                self?.isExpensive = expensive
                self?.isConnected = connected
            }
        }
        monitor.start(queue: queue)
    }
}

// MARK: - AppState

@MainActor
final class AppState: ObservableObject {

    // MARK: Singleton reference for non-UI access (e.g. JellyfinAPI)
    nonisolated(unsafe) static var shared: AppState?

    // MARK: Session
    @Published var isAuthenticated = false
    @Published var serverUnreachable = false   // true = authenticated but no server reachable → offline
    @Published var serverValidated = false     // true after first validateAndFallback completes
    @Published var manualOffline: Bool =
        UserDefaults.standard.bool(forKey: "jellygo.manualOffline") {
        didSet { UserDefaults.standard.set(manualOffline, forKey: "jellygo.manualOffline") }
    }
    /// Pro entitlement (lifetime IAP). Synced from StoreManager.
    /// In DEBUG builds, always Pro so paywall doesn't block development.
    @Published var isPro: Bool = {
        #if DEBUG
        // See StoreManager.debugShowPaywall — launch arg opts into the real paywall.
        return !UserDefaults.standard.bool(forKey: "jellygo.debugShowPaywall")
        #else
        return UserDefaults.standard.bool(forKey: "jellygo.isPro")
        #endif
    }()
    /// Presents the purchase page from anywhere in the app, see `paywallSheet`.
    @Published var showPaywall: Bool = false
    /// What the purchase page came up for.
    private var afterPurchase: (() -> Void)?

    /// Does `action`, which is part of Pro. Without Pro the purchase page comes up first, and `action`
    /// follows on its own when Pro was bought there.
    func withPro(unless isFree: Bool = false, _ action: @escaping () -> Void) {
        guard !isPro, !isFree else { return action() }
        afterPurchase = action
        showPaywall = true
    }

    func paywallClosed() {
        let action = afterPurchase
        afterPurchase = nil
        if isPro { action?() }
    }
    @Published var isPlayerActive = false      // true while player is presented
    @Published var isHomeReady = false         // true once Home can be shown: the splash screen waits for it
    @Published var sessionId: UUID = UUID()   // changes on every account switch → triggers reloads
    @Published var serverURL: String = ""
    @Published var serverName: String = ""
    @Published var serverId: String = ""
    @Published var userId: String = ""
    @Published var username: String = ""
    @Published var token: String = ""

    // MARK: Accounts
    @Published var savedAccounts: [SavedAccount] = []
    @Published var isAddingAccount: Bool = false
    @Published var closeAddAccountSheet: Bool = false  // set true to dismiss the sheet from anywhere

    // MARK: Playback
    @Published var playerEngine: PlayerEngine = AppState.storedEngine {
        didSet { UserDefaults.standard.set(playerEngine.rawValue, forKey: "jellygo.playerEngine") }
    }

    nonisolated static var storedEngine: PlayerEngine {
        PlayerEngine(rawValue: UserDefaults.standard.string(forKey: "jellygo.playerEngine") ?? "") ?? .automatic
    }

    /// Glow from the picture's edges in the black bars beside the video (not in Apple's screen, not with VLC).
    @Published var ambientLight: AmbientLightMode = AmbientLightMode(
        rawValue: UserDefaults.standard.string(forKey: "jellygo.ambientLight") ?? ""
    ) ?? .subtle {
        didSet { UserDefaults.standard.set(ambientLight.rawValue, forKey: "jellygo.ambientLight") }
    }

    @Published var defaultVideoQuality: VideoQuality = VideoQuality(
        rawValue: UserDefaults.standard.string(forKey: "jellygo.defaultQuality") ?? ""
    ) ?? .auto {
        didSet { UserDefaults.standard.set(defaultVideoQuality.rawValue, forKey: "jellygo.defaultQuality") }
    }

    /// Quality on a metered network (mobile data, a phone's hotspot). Until it is set it
    /// follows the Wi-Fi quality, so nothing changes for anyone who never touches it.
    @Published var cellularVideoQuality: VideoQuality = VideoQuality(
        rawValue: UserDefaults.standard.string(forKey: "jellygo.cellularQuality")
            ?? UserDefaults.standard.string(forKey: "jellygo.defaultQuality") ?? ""
    ) ?? .auto {
        didSet { UserDefaults.standard.set(cellularVideoQuality.rawValue, forKey: "jellygo.cellularQuality") }
    }

    /// The quality for a stream starting now: the mobile data one on a metered network.
    var currentVideoQuality: VideoQuality {
        NetworkMonitor.shared.isExpensive ? cellularVideoQuality : defaultVideoQuality
    }

    /// Whether downloads may use mobile data. When off they wait for Wi-Fi.
    @Published var downloadOverCellular: Bool = {
        let key = DownloadManager.cellularKey
        return UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
    }() {
        didSet { UserDefaults.standard.set(downloadOverCellular, forKey: DownloadManager.cellularKey) }
    }

    // MARK: Audio
    @Published var preferredAudioLanguage: String =
        UserDefaults.standard.string(forKey: "jellygo.audioLang") ?? "" {
        didSet { UserDefaults.standard.set(preferredAudioLanguage, forKey: "jellygo.audioLang") }
    }

    // MARK: Subtitles
    @Published var preferredSubtitleLanguage: String =
        UserDefaults.standard.string(forKey: "jellygo.subtitleLang") ?? "" {
        didSet { UserDefaults.standard.set(preferredSubtitleLanguage, forKey: "jellygo.subtitleLang") }
    }
    @Published var secondarySubtitleLanguage: String =
        UserDefaults.standard.string(forKey: "jellygo.subtitleLang2") ?? "" {
        didSet { UserDefaults.standard.set(secondarySubtitleLanguage, forKey: "jellygo.subtitleLang2") }
    }
    @Published var subtitlesEnabledByDefault: Bool =
        UserDefaults.standard.bool(forKey: "jellygo.subtitleEnabled") {
        didSet { UserDefaults.standard.set(subtitlesEnabledByDefault, forKey: "jellygo.subtitleEnabled") }
    }
    /// VLC freetype-rel-fontsize: lower = bigger text. Default 20.
    @Published var subtitleFontSize: Int = {
        let v = UserDefaults.standard.integer(forKey: "jellygo.subtitleFontSize")
        return v == 0 ? 20 : v
    }() {
        didSet { UserDefaults.standard.set(subtitleFontSize, forKey: "jellygo.subtitleFontSize") }
    }
    @Published var subtitleBackgroundEnabled: Bool =
        UserDefaults.standard.bool(forKey: "jellygo.subtitleBg") {
        didSet { UserDefaults.standard.set(subtitleBackgroundEnabled, forKey: "jellygo.subtitleBg") }
    }
    /// Background opacity 0.0–1.0, default 0.6
    @Published var subtitleBackgroundOpacity: Double = {
        let v = UserDefaults.standard.double(forKey: "jellygo.subtitleBgOpacity")
        return v == 0 ? 0.6 : v
    }() {
        didSet { UserDefaults.standard.set(subtitleBackgroundOpacity, forKey: "jellygo.subtitleBgOpacity") }
    }
    @Published var subtitleBold: Bool =
        UserDefaults.standard.bool(forKey: "jellygo.subtitleBold") {
        didSet { UserDefaults.standard.set(subtitleBold, forKey: "jellygo.subtitleBold") }
    }
    /// "white" or "yellow"
    @Published var subtitleColor: String =
        UserDefaults.standard.string(forKey: "jellygo.subtitleColor") ?? "white" {
        didSet { UserDefaults.standard.set(subtitleColor, forKey: "jellygo.subtitleColor") }
    }
    /// Line spacing multiplier, default 1.0
    @Published var subtitleLineSpacing: Double = {
        let v = UserDefaults.standard.double(forKey: "jellygo.subtitleLineSpacing")
        return v == 0 ? 1.0 : v
    }() {
        didSet { UserDefaults.standard.set(subtitleLineSpacing, forKey: "jellygo.subtitleLineSpacing") }
    }
    /// Bottom padding in points, default 40
    @Published var subtitleBottomPadding: Double = {
        let v = UserDefaults.standard.double(forKey: "jellygo.subtitleBottomPad")
        return v == 0 ? 40 : v
    }() {
        didSet { UserDefaults.standard.set(subtitleBottomPadding, forKey: "jellygo.subtitleBottomPad") }
    }

    // MARK: Appearance
    @Published var appTheme: String =
        UserDefaults.standard.string(forKey: "jellygo.appTheme") ?? "system" {
        didSet { UserDefaults.standard.set(appTheme, forKey: "jellygo.appTheme") }
    }

    // MARK: Home Sections
    /// The rows of Home from top to bottom, hidden ones included.
    @Published var homeSectionOrder: [HomeSection] = HomeSection.stored() {
        didSet { UserDefaults.standard.set(homeSectionOrder.map(\.rawValue), forKey: HomeSection.orderKey) }
    }
    @Published var showContinueWatching: Bool = {
        let key = "jellygo.showContinueWatching"
        return UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
    }() {
        didSet { UserDefaults.standard.set(showContinueWatching, forKey: "jellygo.showContinueWatching") }
    }
    @Published var showNextUp: Bool = {
        let key = "jellygo.showNextUp"
        return UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
    }() {
        didSet { UserDefaults.standard.set(showNextUp, forKey: "jellygo.showNextUp") }
    }
    @Published var showLatestMovies: Bool = {
        let key = "jellygo.showLatestMovies"
        return UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
    }() {
        didSet { UserDefaults.standard.set(showLatestMovies, forKey: "jellygo.showLatestMovies") }
    }
    @Published var showLatestShows: Bool = {
        let key = "jellygo.showLatestShows"
        return UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
    }() {
        didSet { UserDefaults.standard.set(showLatestShows, forKey: "jellygo.showLatestShows") }
    }

    // MARK: Tab Bar
    /// Whether Downloads has its own tab. When off it is reached from Settings → Downloads.
    @Published var showDownloadsTab: Bool = {
        let key = "jellygo.showDownloadsTab"
        return UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
    }() {
        didSet { UserDefaults.standard.set(showDownloadsTab, forKey: "jellygo.showDownloadsTab") }
    }

    // MARK: Live TV (property/key keep the old "experimental" name so the saved setting survives)
    @Published var experimentalLiveTv: Bool = UserDefaults.standard.bool(forKey: "jellygo.experimentalLiveTv") {
        didSet { UserDefaults.standard.set(experimentalLiveTv, forKey: "jellygo.experimentalLiveTv") }
    }
    /// The switch stays as it was when Pro goes away with a refund; Live TV itself goes too.
    var showsLiveTv: Bool { experimentalLiveTv && isPro }

    // MARK: App Language
    @Published var appLanguage: String =
        UserDefaults.standard.string(forKey: "jellygo.appLanguage") ?? "" {
        didSet {
            UserDefaults.standard.set(appLanguage, forKey: "jellygo.appLanguage")
            AppState.updateLocalizationBundle(appLanguage)
        }
    }

    // MARK: - Localization (static, accessible from any thread)

    nonisolated(unsafe) static private(set) var currentBundle: Bundle = {
        let code = UserDefaults.standard.string(forKey: "jellygo.appLanguage") ?? ""
        return AppState.bundle(for: code)
    }()

    var currentLocale: Locale {
        appLanguage.isEmpty ? .current : Locale(identifier: appLanguage)
    }

    /// The app's language for names, dates and sizes made outside a view.
    nonisolated static var textLocale: Locale {
        let code = UserDefaults.standard.string(forKey: "jellygo.appLanguage") ?? ""
        return code.isEmpty ? .current : Locale(identifier: code)
    }

    nonisolated static func bundle(for code: String) -> Bundle {
        guard !code.isEmpty,
              let path = Bundle.main.path(forResource: code, ofType: "lproj"),
              let b = Bundle(path: path) else { return .main }
        return b
    }

    nonisolated static func updateLocalizationBundle(_ code: String) {
        currentBundle = bundle(for: code)
    }

    init() {
        AppState.shared = self
        restore()
    }

    // MARK: - Migration

    /// One-time migration: fetch serverId from the server (no auth required) and
    /// copy the active token to the shared `userId@serverId` Keychain key so that
    /// all URL variants of the same user+server share one session token.
    func migrateServerIdIfNeeded() async {
        guard serverId.isEmpty, !serverURL.isEmpty, !token.isEmpty else { return }
        guard let info = try? await JellyfinAPI.shared.checkServer(url: serverURL) else { return }

        let sid = info.id
        self.serverId = sid
        UserDefaults.standard.set(sid, forKey: "jellygo.serverId")

        // Write active token under the new shared key
        KeychainService.shared.saveToken(token, forAccountId: "\(userId)@\(sid)")

        // Propagate serverId + shared token to all accounts for the same user
        savedAccounts = savedAccounts.map { account in
            guard account.userId == self.userId else { return account }
            let updated = SavedAccount(userId: account.userId, username: account.username,
                                       serverURL: account.serverURL, serverName: account.serverName,
                                       serverId: sid, alias: account.alias)
            KeychainService.shared.saveToken(token, forAccountId: updated.tokenKey)
            return updated
        }
        persistAccountList()
    }

    // MARK: - Restore

    private func restore() {
        if let data = UserDefaults.standard.data(forKey: "jellygo.savedAccounts"),
           let accounts = try? JSONDecoder().decode([SavedAccount].self, from: data) {
            self.savedAccounts = accounts
        }

        guard
            let token = KeychainService.shared.getToken(),
            let url = UserDefaults.standard.string(forKey: "jellygo.serverURL"),
            let userId = UserDefaults.standard.string(forKey: "jellygo.userId")
        else { return }

        self.token = token
        self.serverURL = url
        self.userId = userId
        self.serverName = UserDefaults.standard.string(forKey: "jellygo.serverName") ?? ""
        self.username = UserDefaults.standard.string(forKey: "jellygo.username") ?? ""
        self.serverId = UserDefaults.standard.string(forKey: "jellygo.serverId") ?? ""
        self.isAuthenticated = true

        // Migration: ensure the active session's token is stored under the composite key
        // and the account exists in savedAccounts (first run after multi-account update).
        let currentAccount = SavedAccount(userId: userId, username: self.username,
                                          serverURL: url, serverName: self.serverName,
                                          serverId: self.serverId.isEmpty ? nil : self.serverId)
        if KeychainService.shared.getToken(forAccountId: currentAccount.tokenKey) == nil {
            KeychainService.shared.saveToken(token, forAccountId: currentAccount.tokenKey)
        }
        if !savedAccounts.contains(where: { $0.id == currentAccount.id }) {
            savedAccounts.append(currentAccount)
            persistAccountList()
        }
    }

    // MARK: - Login / Logout

    func login(serverURL: String, serverName: String, userId: String, username: String, token: String, serverId: String = "") {
        let userChanged = !isAuthenticated || userId != self.userId

        self.serverURL = serverURL
        self.serverName = serverName
        self.serverId = serverId
        self.userId = userId
        self.username = username
        self.token = token

        KeychainService.shared.saveToken(token)
        UserDefaults.standard.set(serverURL, forKey: "jellygo.serverURL")
        UserDefaults.standard.set(serverName, forKey: "jellygo.serverName")
        UserDefaults.standard.set(userId, forKey: "jellygo.userId")
        UserDefaults.standard.set(username, forKey: "jellygo.username")
        UserDefaults.standard.set(serverId, forKey: "jellygo.serverId")

        persistAccount(serverURL: serverURL, serverName: serverName,
                       userId: userId, username: username, token: token, serverId: serverId)

        // The server just answered the sign-in, so it is reachable. Nothing else validates
        // after a fresh login (the startup check only runs when already signed in), and
        // without this Home waits on `serverValidated` forever and never loads its content.
        serverUnreachable = false
        serverValidated = true

        if userChanged { sessionId = UUID() }
        if !isAuthenticated { withAnimation { isAuthenticated = true } }
    }

    /// Signs the person out, with all the addresses they have here: moving on to the next address of
    /// the same account looked as if nothing had happened. `onlyThisAddress` keeps the others.
    func logout(onlyThisAddress: Bool = false) {
        APICache.shared.clear()
        remove(onlyThisAddress ? currentAccounts.filter { $0.id == currentAccountId } : currentAccounts)
        moveOn()
    }

    // MARK: - Multi-Account

    /// Called from LoginView when isAddingAccount == true.
    /// Returns true if the account was already in the list (duplicate).
    /// On success, SettingsView observes savedAccounts.count to close the sheet.
    /// On duplicate, LoginView shows an alert; tapping OK sets closeAddAccountSheet.
    @discardableResult
    func addAccount(serverURL: String, serverName: String, userId: String, username: String, token: String, serverId: String = "") -> Bool {
        let candidate = SavedAccount(userId: userId, username: username,
                                     serverURL: serverURL, serverName: serverName,
                                     serverId: serverId.isEmpty ? nil : serverId)
        if savedAccounts.contains(where: { $0.id == candidate.id }) {
            return true  // duplicate — caller handles the alert
        }
        persistAccount(serverURL: serverURL, serverName: serverName,
                       userId: userId, username: username, token: token, serverId: serverId)
        return false
    }

    @discardableResult
    func switchAccount(_ account: SavedAccount) -> Bool {
        guard let token = KeychainService.shared.getToken(forAccountId: account.tokenKey) else { return false }
        login(serverURL: account.serverURL, serverName: account.serverName,
              userId: account.userId, username: account.username, token: token,
              serverId: account.serverId ?? "")
        return true
    }

    var currentAccountId: String { "\(userId)@\(serverURL)" }

    /// The signed-in person's accounts: one for each address of the server.
    var currentAccounts: [SavedAccount] { savedAccounts.filter { $0.userId == userId } }

    /// Who is signed in once the current person has signed out. An account without a token can't be opened.
    var nextPerson: SavedAccount? { savedAccounts.first { $0.userId != userId && hasToken($0) } }

    private func hasToken(_ account: SavedAccount) -> Bool {
        KeychainService.shared.getToken(forAccountId: account.tokenKey) != nil
    }

    func removeAccount(_ account: SavedAccount) {
        remove([account])
        if account.id == currentAccountId { moveOn() }
    }

    private func remove(_ accounts: [SavedAccount]) {
        let ids = Set(accounts.map(\.id))
        savedAccounts.removeAll { ids.contains($0.id) }
        // The addresses of one person share a token: it stays while one of them is left.
        for account in accounts where !savedAccounts.contains(where: { $0.tokenKey == account.tokenKey }) {
            KeychainService.shared.deleteToken(forAccountId: account.tokenKey)
        }
        persistAccountList()
    }

    /// Leaves the session whose account was removed: for another address of the same person, else for
    /// the next person, else for the sign-in screen.
    private func moveOn() {
        guard let next = currentAccounts.first(where: hasToken) ?? nextPerson, switchAccount(next) else {
            clearSession()
            return
        }
        // The address may not answer from here: then another one that does, or the offline page.
        guard !manualOffline, NetworkMonitor.shared.isConnected else { return }
        Task { await validateAndFallback() }
    }

    // MARK: - Startup Connectivity

    /// Try to reach the current server; if it fails, try other saved accounts.
    /// If none are reachable, set `serverUnreachable = true` (shows offline mode).
    /// Guard against concurrent calls — only one check runs at a time.
    private var isValidating = false

    func validateAndFallback() async {
        guard isAuthenticated, !isValidating else { return }
        isValidating = true
        defer { isValidating = false; serverValidated = true }

        // Try current server first
        if await isServerReachable(serverURL) {
            serverUnreachable = false
            return
        }

        // Ping all other servers in parallel, pick the first reachable one
        let currentId = "\(userId)@\(serverURL)"
        let others = savedAccounts.filter { $0.id != currentId }
        if let winner = await firstReachableAccount(others) {
            switchAccount(winner)
            sessionId = UUID()   // force HomeView reload even if same user
            serverUnreachable = false
            return
        }

        // Nothing reachable → offline
        serverUnreachable = true
    }

    /// Pings all accounts in parallel, returns the first one that responds.
    private func firstReachableAccount(_ accounts: [SavedAccount]) async -> SavedAccount? {
        // Deduplicate by serverURL to avoid redundant pings
        var seen = Set<String>()
        var unique: [SavedAccount] = []
        for a in accounts where seen.insert(a.serverURL).inserted { unique.append(a) }

        return await withTaskGroup(of: SavedAccount?.self) { group in
            for account in unique {
                group.addTask { [self] in
                    await self.isServerReachable(account.serverURL) ? account : nil
                }
            }
            for await result in group {
                if let account = result { return account }
            }
            return nil
        }
    }

    /// Lightweight reachability ping with a short timeout.
    /// Any HTTP response (even 403) means the server is reachable.
    private nonisolated func isServerReachable(_ url: String, timeout: TimeInterval = 3) async -> Bool {
        guard let base = URL(string: url) else { return false }
        let endpoint = base.appendingPathComponent("System/Info/Public")
        var req = URLRequest(url: endpoint, timeoutInterval: timeout)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            let (_, response) = try await URLSession.shared.data(for: req)
            return (response as? HTTPURLResponse)?.statusCode != nil
        } catch {
            return false
        }
    }

    // MARK: - Private

    /// Alias is per server URL — applies to all accounts on the same URL.
    func updateAlias(_ alias: String, forAccountId accountId: String) {
        guard let ref = savedAccounts.first(where: { $0.id == accountId }) else { return }
        let value: String? = alias.isEmpty ? nil : alias
        savedAccounts = savedAccounts.map { account in
            guard account.serverURL == ref.serverURL else { return account }
            var renamed = account
            renamed.alias = value
            return renamed
        }
        persistAccountList()
    }

    private func persistAccount(serverURL: String, serverName: String,
                                userId: String, username: String, token: String, serverId: String = "") {
        // Preserve existing alias when refreshing an account
        let existing = savedAccounts.first(where: { $0.id == "\(userId)@\(serverURL)" })
        let account = SavedAccount(userId: userId, username: username,
                                   serverURL: serverURL, serverName: serverName,
                                   serverId: serverId.isEmpty ? nil : serverId,
                                   alias: existing?.alias)
        KeychainService.shared.saveToken(token, forAccountId: account.tokenKey)
        if let idx = savedAccounts.firstIndex(where: { $0.id == account.id }) {
            savedAccounts[idx] = account
        } else {
            savedAccounts.append(account)
        }
        persistAccountList()
    }

    private func persistAccountList() {
        if let data = try? JSONEncoder().encode(savedAccounts) {
            UserDefaults.standard.set(data, forKey: "jellygo.savedAccounts")
        }
    }

    private func clearSession() {
        KeychainService.shared.deleteToken()
        UserDefaults.standard.removeObject(forKey: "jellygo.serverURL")
        UserDefaults.standard.removeObject(forKey: "jellygo.serverName")
        UserDefaults.standard.removeObject(forKey: "jellygo.userId")
        UserDefaults.standard.removeObject(forKey: "jellygo.username")
        UserDefaults.standard.removeObject(forKey: "jellygo.serverId")

        token = ""
        serverURL = ""
        serverName = ""
        serverId = ""
        userId = ""
        username = ""

        withAnimation { isAuthenticated = false }
    }
}

extension AppState {
    /// The languages of subtitles to start with, best first. None for "System Default".
    var subtitleLanguages: [String] {
        guard !preferredSubtitleLanguage.isEmpty else { return [] }
        return [preferredSubtitleLanguage, secondarySubtitleLanguage].filter { !$0.isEmpty && $0 != "off" }
    }

    /// The subtitles to start with, best first: preferred language, secondary, the file's default (no random fallback).
    /// None while the setting is off.
    func preferredSubtitles(in streams: [JellyfinMediaStream]) -> [JellyfinMediaStream] {
        guard subtitlesEnabledByDefault else { return [] }
        let preferred = preferredSubtitleLanguage.lowercased()
        let secondary = secondarySubtitleLanguage.lowercased()
        var candidates: [JellyfinMediaStream] = []

        // Helper to add streams for a language (non-SDH text first, then SDH, then forced)
        func addLang(_ lang: String) {
            guard !lang.isEmpty else { return }
            let langStreams = streams.filter { $0.language?.lowercased() == lang }
            let nonForced = langStreams.filter { $0.isForced != true }
            let forced = langStreams.filter { $0.isForced == true }
            // Priority: non-SDH text → SDH text → non-SDH image → SDH image → forced
            let sorted = nonForced.sorted { lhs, rhs in
                if lhs.isSDH != rhs.isSDH { return !lhs.isSDH }
                return lhs.canDownloadAsSRT && !rhs.canDownloadAsSRT
            } + forced
            for s in sorted where !candidates.contains(where: { $0.index == s.index }) { candidates.append(s) }
        }

        // 1. Preferred language
        addLang(preferred)
        // 2. Secondary language
        addLang(secondary)
        // 3. Default subtitle (if not already in list)
        if let def = streams.first(where: { $0.isDefault == true }), !candidates.contains(where: { $0.index == def.index }) {
            candidates.append(def)
        }
        return candidates
    }
}

extension Int64 {
    /// A number of bytes as "1.2 GB" in the app's language.
    nonisolated var sizeText: String { formatted(.byteCount(style: .file).locale(AppState.textLocale)) }
}
