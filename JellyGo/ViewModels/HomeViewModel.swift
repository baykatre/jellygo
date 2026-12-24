import SwiftUI
import Combine

@MainActor
final class HomeViewModel: ObservableObject {
    @Published var continueWatching: [JellyfinItem] = []
    @Published var nextUp: [JellyfinItem] = []
    @Published var latestMovies: [JellyfinItem] = []
    @Published var latestShows: [JellyfinItem] = []
    @Published var libraries: [JellyfinLibrary] = []
    @Published var isLoading = true
    @Published var error: String?

    @Published var featuredItems: [JellyfinItem] = []
    /// Server URL captured at load time — used for image URLs so they don't flicker on same-user server switch.
    @Published var serverURL: String = ""

    /// The session what is on the page belongs to, and when its titles at the top were picked.
    private var loadedSession: UUID?
    private var featuredSince = Date.distantPast

    private static func featured(random: [JellyfinItem], movies: [JellyfinItem], shows: [JellyfinItem]) -> [JellyfinItem] {
        let picked = random.isEmpty ? (movies.prefix(8) + shows.prefix(8)).shuffled() : random
        return Array(picked.filter(\.hasBackdropImage).prefix(6))
    }

    /// Asks for everything on the page. What is there stays until the answers are in, and the titles
    /// at the top stay for an hour: they are picked at random, and would change after every episode.
    func load(appState: AppState) async {
        guard appState.serverValidated, !appState.serverUnreachable else { return }
        let isNewSession = loadedSession != appState.sessionId
        let session = appState.sessionId
        if isNewSession { isLoading = true }
        error = nil

        // One-time migration: populate serverId and share token across URL variants
        await appState.migrateServerIdIfNeeded()

        let url   = appState.serverURL
        let uid   = appState.userId
        let token = appState.token

        async let cwTask   = JellyfinAPI.shared.getContinueWatching(serverURL: url, userId: uid, token: token)
        async let nuTask   = JellyfinAPI.shared.getNextUp(serverURL: url, userId: uid, token: token)
        async let lmTask   = JellyfinAPI.shared.getItems(
            serverURL: url, userId: uid, token: token,
            itemTypes: ["Movie"], sortBy: "DateCreated", sortOrder: "Descending",
            limit: 16, recursive: true)
        async let lsTask   = JellyfinAPI.shared.getItems(
            serverURL: url, userId: uid, token: token,
            itemTypes: ["Series"], sortBy: "DateCreated", sortOrder: "Descending",
            limit: 16, recursive: true)
        let picksFeatured = isNewSession || featuredItems.isEmpty || Date.now.timeIntervalSince(featuredSince) > 3600
        async let trTask   = picksFeatured ? JellyfinAPI.shared.getItems(
            serverURL: url, userId: uid, token: token,
            itemTypes: ["Movie", "Series"], sortBy: "Random",
            limit: 50, recursive: true).items : []
        async let libsTask = JellyfinAPI.shared.getLibraries(serverURL: url, userId: uid, token: token)

        let watching = try? await cwTask
        let next     = try? await nuTask
        var movies: [JellyfinItem]?
        var shows: [JellyfinItem]?

        var networkFailed = false

        do {
            movies = try await lmTask.items
        } catch JellyfinAPIError.unauthorized {
            error = AppState.currentBundle.localizedString(forKey: "Session expired. Re-add the account from settings.", value: nil, table: nil)
        } catch JellyfinAPIError.networkError {
            networkFailed = true
        } catch let err as JellyfinAPIError {
            error = err.errorDescription
        } catch { /* non-API errors intentionally ignored */ }

        do {
            shows = try await lsTask.items
        } catch JellyfinAPIError.unauthorized {
            if error == nil { error = AppState.currentBundle.localizedString(forKey: "Session expired. Re-add the account from settings.", value: nil, table: nil) }
        } catch JellyfinAPIError.networkError {
            networkFailed = true
        } catch let err as JellyfinAPIError {
            if error == nil { error = err.errorDescription }
        } catch { /* non-API errors intentionally ignored */ }

        let random = (try? await trTask) ?? []
        let allLibraries = try? await libsTask
        // Another account was picked meanwhile: its own load fills the page.
        guard session == appState.sessionId else { return }

        // All at once, so that the page does not build up piece by piece. An answer that did not come
        // leaves what was there, unless that is another account's.
        withAnimation(.smooth(duration: 0.25)) {
            serverURL = url
            continueWatching = watching ?? (isNewSession ? [] : continueWatching)
            nextUp = next ?? (isNewSession ? [] : nextUp)
            latestMovies = movies ?? (isNewSession ? [] : latestMovies)
            latestShows = shows ?? (isNewSession ? [] : latestShows)
            libraries = allLibraries ?? (isNewSession ? [] : libraries)
            if picksFeatured {
                featuredItems = Self.featured(random: random, movies: latestMovies, shows: latestShows)
                featuredSince = .now
            }
            isLoading = false
        }
        loadedSession = session

        let heroMaxWidth = AppDelegate.allowsFreeRotation() ? 1920 : 1280
        let heroPictures = featuredItems.map {
            (backdrop: JellyfinAPI.shared.backdropURL(serverURL: url, itemId: $0.id, maxWidth: heroMaxWidth),
             logo: JellyfinAPI.shared.logoURL(serverURL: url, itemId: $0.id))
        }
        // The splash screen goes away over the first picture, not over the place it will have.
        if !appState.isHomeReady {
            await withTaskGroup(of: Void.self) { group in
                for url in [heroPictures.first?.backdrop, heroPictures.first?.logo].compactMap(\.self) {
                    group.addTask { _ = await ImageCache.shared.fetch(url: url) }
                }
            }
            appState.isHomeReady = true
        }

        // Preload hero banner images so swiping between slides never hits the network.
        let heroWarming = ImageCache.shared.warm(heroPictures.flatMap { [$0.backdrop, $0.logo] })

        // Fetch the hero items' detail pages in the background so "info" opens them filled —
        // only after the hero pictures are in, so they don't share the connection with it.
        let featured = featuredItems
        Task { [weak appState] in
            await heroWarming?.value
            guard let appState else { return }
            DetailPrefetchStore.shared.prefetch(featured, appState: appState)
        }

        // Server became unreachable mid-session → try fallback
        if networkFailed {
            await appState.validateAndFallback()
        }
    }
}
