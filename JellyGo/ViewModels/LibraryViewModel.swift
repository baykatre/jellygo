import SwiftUI
import Combine

/// What a list of titles shows: a library, or a kind of title across all of them.
struct LibraryScope: Hashable {
    var title: String
    /// A library, collection or playlist; nil for the whole server.
    var parentId: String? = nil
    /// Set where the list holds films or series only: those can be filtered.
    var itemTypes: [String]? = nil
    /// A fixed Jellyfin filter ("IsFavorite") or genre the list is about.
    var filter: String? = nil
    var genre: String? = nil
    /// A playlist keeps the order it was put in.
    var keepsServerOrder = false

    static func library(_ library: JellyfinLibrary) -> Self {
        let types: [String]? = switch library.collectionType {
        case "movies": ["Movie"]
        case "tvshows": ["Series"]
        default: nil
        }
        return .init(title: library.name, parentId: library.id, itemTypes: types)
    }

    /// A collection or playlist opened from a list.
    static func folder(_ item: JellyfinItem) -> Self {
        .init(title: item.name, parentId: item.id, keepsServerOrder: item.type == "Playlist")
    }

    static var favorites: Self {
        .init(title: String(localized: "Favorites", bundle: AppState.currentBundle),
              itemTypes: ["Movie", "Series"], filter: "IsFavorite")
    }

    static func genre(_ name: String) -> Self {
        .init(title: name, itemTypes: ["Movie", "Series"], genre: name)
    }

    var canFilter: Bool { itemTypes != nil }

    /// Libraries and the favourites open as they were left; a genre or collection starts afresh.
    var queryKey: String? {
        if filter == "IsFavorite" { return "jellygo.libraryQuery.favorites" }
        guard itemTypes != nil, genre == nil, let parentId else { return nil }
        return "jellygo.libraryQuery." + parentId
    }

    static func countText(_ count: Int) -> String {
        count == 1 ? String(localized: "1 item", bundle: AppState.currentBundle)
            : String(format: String(localized: "%lld items", bundle: AppState.currentBundle), Int64(count))
    }
}

/// The order and filters chosen on a list.
struct LibraryQuery: Hashable, Codable {
    enum Sort: String, CaseIterable, Codable {
        case name, dateAdded, year, rating, duration

        var label: String {
            let bundle = AppState.currentBundle
            return switch self {
            case .name: String(localized: "Name", bundle: bundle)
            case .dateAdded: String(localized: "Date Added", bundle: bundle)
            case .year: String(localized: "Year", bundle: bundle)
            case .rating: String(localized: "Rating", bundle: bundle)
            case .duration: String(localized: "Duration", bundle: bundle)
            }
        }

        var serverFields: String {
            switch self {
            case .name: "SortName"
            case .dateAdded: "DateCreated,SortName"
            case .year: "ProductionYear,PremiereDate,SortName"
            case .rating: "CommunityRating,SortName"
            case .duration: "Runtime,SortName"
            }
        }

        /// Names from A, everything else from the newest, best or longest.
        var startsDescending: Bool { self != .name }
    }

    enum Watch: String, Codable { case unwatched, inProgress }

    var sort: Sort = .name
    var descending = false
    var watch: Watch?
    var genres: Set<String> = []

    var isFiltered: Bool { watch != nil || !genres.isEmpty }

    static func saved(for scope: LibraryScope) -> LibraryQuery {
        guard let key = scope.queryKey, let data = UserDefaults.standard.data(forKey: key),
              let query = try? JSONDecoder().decode(LibraryQuery.self, from: data) else { return LibraryQuery() }
        return query
    }

    func save(for scope: LibraryScope) {
        guard let key = scope.queryKey else { return }
        if self == LibraryQuery() {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: key)
        }
    }

    /// Picks an order; picking the current one again turns it round.
    mutating func pick(_ new: Sort) {
        if new == sort { descending.toggle() } else { sort = new; descending = new.startsDescending }
    }
}

/// A list of any length. The grid has a place for every title from the start and loads a page of
/// them when one of its places comes on screen, so the letters at the side can jump anywhere.
@MainActor
final class LibraryViewModel: ObservableObject {
    @Published private var pages: [Int: [JellyfinItem]] = [:]
    @Published private(set) var totalCount = 0
    @Published private(set) var genres: [String] = []
    @Published private(set) var isLoading = true
    @Published private(set) var error: String?

    private struct Request: Equatable {
        var scope: LibraryScope
        var query: LibraryQuery
        var session: String
    }
    /// What `pages` answers: coming back from a detail page keeps the list and its place.
    private var loaded: Request?
    private var loadingPages: Set<Int> = []
    /// Where each letter begins, once asked for.
    private var letterStarts: [String: Int] = [:]
    private let pageSize = 50

    var first: JellyfinItem? { pages[0]?.first }

    func item(at index: Int) -> JellyfinItem? {
        guard let page = pages[index / pageSize], index % pageSize < page.count else { return nil }
        return page[index % pageSize]
    }

    func load(_ scope: LibraryScope, query: LibraryQuery, appState: AppState, refresh: Bool = false) async {
        let request = Request(scope: scope, query: query, session: appState.serverURL + appState.userId)
        guard refresh || loaded != request else { return }
        // A new order or filter keeps the old titles on screen until the new ones are in.
        isLoading = true
        do {
            let response = try await fetch(request, appState: appState, from: 0, limit: pageSize)
            guard !Task.isCancelled else { return }
            pages = [0: response.items]
            totalCount = response.items.isEmpty ? 0 : response.totalRecordCount
            error = nil
            loaded = request
        } catch {
            guard !Task.isCancelled else { return }
            pages = [:]
            totalCount = 0
            loaded = nil
            self.error = (error as? JellyfinAPIError)?.errorDescription ?? error.localizedDescription
        }
        loadingPages = []
        letterStarts = [:]
        isLoading = false
        if scope.canFilter, scope.genre == nil, genres.isEmpty {
            genres = ((try? await JellyfinAPI.shared.getGenres(
                serverURL: appState.serverURL, userId: appState.userId, token: appState.token,
                parentId: scope.parentId, itemTypes: scope.itemTypes ?? []
            )) ?? []).map(\.name)
        }
    }

    /// Fills the places around `index`.
    func loadPage(at index: Int, appState: AppState) async {
        let page = index / pageSize
        guard let request = loaded, !isLoading, pages[page] == nil, loadingPages.insert(page).inserted else { return }
        let response = try? await fetch(request, appState: appState, from: page * pageSize, limit: pageSize)
        guard loaded == request else { return }
        loadingPages.remove(page)
        guard let response else { return }
        pages[page] = response.items
        // Titles removed on the server meanwhile: no empty places at the end.
        if response.totalRecordCount != totalCount {
            totalCount = response.items.isEmpty ? min(totalCount, page * pageSize) : response.totalRecordCount
        }
    }

    // MARK: Letters

    /// "#" is what comes before A: numbers and signs.
    static let letters = ["#"] + "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init)

    /// The place of the first title with `letter` (or the next one there is), in a list by name.
    func place(of letter: String, appState: AppState) async -> Int? {
        guard let request = loaded, request.query.sort == .name, totalCount > 0,
              let position = Self.letters.firstIndex(of: letter) else { return nil }
        // From Z down, a letter begins after all titles of the letters above it.
        let bound = request.query.descending ? position + 1 : position
        var before = 0
        if bound >= Self.letters.count {
            before = totalCount
        } else if bound > 0 {
            let limit = Self.letters[bound]
            if let known = letterStarts[limit] {
                before = known
            } else {
                guard let response = try? await fetch(request, appState: appState, from: 0, limit: 1, nameLessThan: limit),
                      loaded == request else { return nil }
                before = response.totalRecordCount
                letterStarts[limit] = before
            }
        }
        return min(max(request.query.descending ? totalCount - before : before, 0), totalCount - 1)
    }

    private func fetch(_ request: Request, appState: AppState, from start: Int, limit: Int,
                       nameLessThan: String? = nil) async throws -> JellyfinItemsResponse {
        let scope = request.scope, query = request.query
        let watch: String? = switch query.watch {
        case .unwatched: "IsUnplayed"
        case .inProgress: "IsResumable"
        case nil: nil
        }
        let filters = [scope.filter, watch].compactMap { $0 }.joined(separator: ",")
        return try await JellyfinAPI.shared.getItems(
            serverURL: appState.serverURL, userId: appState.userId, token: appState.token,
            parentId: scope.parentId,
            itemTypes: scope.itemTypes,
            sortBy: scope.keepsServerOrder ? "" : query.sort.serverFields,
            sortOrder: query.descending ? "Descending" : "Ascending",
            startIndex: start,
            limit: limit,
            // A library's own folders are of no interest, a collection's titles are its children.
            recursive: scope.itemTypes != nil,
            filters: filters.isEmpty ? nil : filters,
            genres: scope.genre.map { [$0] } ?? (query.genres.isEmpty ? nil : query.genres.sorted()),
            nameLessThan: nameLessThan
        )
    }
}

// MARK: - Library tab

/// The iPhone's Library tab: every library with a picture and its size, then the best rated.
@MainActor
final class LibraryHomeViewModel: ObservableObject {
    struct Entry: Identifiable, Hashable {
        let library: JellyfinLibrary
        var count: Int?
        var imageURL: URL?
        var id: String { library.id }
    }

    /// Libraries of titles, shown as pictures.
    @Published private(set) var libraries: [Entry] = []
    /// Collections and playlists, shown as lines.
    @Published private(set) var lists: [Entry] = []
    @Published private(set) var favoriteCount: Int?
    @Published private(set) var genres: [JellyfinGenre] = []
    @Published private(set) var topMovies: [JellyfinItem] = []
    @Published private(set) var topShows: [JellyfinItem] = []
    @Published private(set) var isLoading = true

    private var loadedFor: String?
    private var inFlight: (key: String, task: Task<Void, Never>)?

    func load(appState: AppState, refresh: Bool = false) async {
        guard appState.serverValidated else { return }
        let server = appState.serverURL, user = appState.userId, token = appState.token
        let key = server + "|" + user

        guard refresh || loadedFor != key else {
            // Back on the tab: only what the person may have changed meanwhile.
            await loadFavoriteCount(server: server, user: user, token: token)
            return
        }
        if let running = inFlight, running.key == key { await running.task.value; return }
        // Not tied to the view's task: leaving the tab mid-load must not leave it half filled.
        let task = Task { await fetchAll(server: server, user: user, token: token, key: key) }
        inFlight = (key, task)
        await task.value
        if inFlight?.key == key { inFlight = nil }
    }

    private func fetchAll(server: String, user: String, token: String, key: String) async {
        let api = JellyfinAPI.shared
        if loadedFor != key {
            libraries = []; lists = []; topMovies = []; topShows = []; genres = []; favoriteCount = nil
        }
        isLoading = true
        defer { isLoading = false }

        guard let views = try? await api.getLibraries(serverURL: server, userId: user, token: token) else { return }
        let isList = { (library: JellyfinLibrary) in ["boxsets", "playlists"].contains(library.collectionType) }
        let shown = views.filter { $0.collectionType != "livetv" }
        // Names first; pictures and sizes fill in.
        let old = Dictionary((libraries + lists).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        libraries = shown.filter { !isList($0) }.map { old[$0.id] ?? Entry(library: $0) }
        lists = shown.filter(isList).map { old[$0.id] ?? Entry(library: $0) }
        loadedFor = key

        async let favorites: Void = loadFavoriteCount(server: server, user: user, token: token)
        async let genreList = api.getGenres(serverURL: server, userId: user, token: token)
        async let movies = api.getItems(serverURL: server, userId: user, token: token, itemTypes: ["Movie"],
                                        sortBy: "CommunityRating", sortOrder: "Descending", limit: 16, recursive: true)
        async let shows = api.getItems(serverURL: server, userId: user, token: token, itemTypes: ["Series"],
                                       sortBy: "CommunityRating", sortOrder: "Descending", limit: 16, recursive: true)
        await fillEntries(shown, server: server, user: user, token: token)
        if let found = try? await genreList { genres = found }
        if let found = try? await movies { topMovies = found.items }
        if let found = try? await shows { topShows = found.items }
        await favorites
    }

    private func loadFavoriteCount(server: String, user: String, token: String) async {
        let response = try? await JellyfinAPI.shared.getItems(
            serverURL: server, userId: user, token: token, itemTypes: ["Movie", "Series"],
            limit: 1, recursive: true, filters: "IsFavorite")
        if let response { favoriteCount = response.totalRecordCount }
    }

    /// One request per library gives its size and a picture: its best-rated title with artwork.
    /// The library's own image is a collage with the name written on it, twice with ours.
    private func fillEntries(_ all: [JellyfinLibrary], server: String, user: String, token: String) async {
        let api = JellyfinAPI.shared
        var found: [String: JellyfinItemsResponse] = [:]
        await withTaskGroup(of: (String, JellyfinItemsResponse?).self) { group in
            for library in all {
                let types = LibraryScope.library(library).itemTypes
                group.addTask {
                    (library.id, try? await api.getItems(
                        serverURL: server, userId: user, token: token, parentId: library.id, itemTypes: types,
                        sortBy: "CommunityRating,SortName", sortOrder: "Descending",
                        limit: 8, recursive: types != nil))
                }
            }
            for await (id, response) in group { found[id] = response }
        }
        var used = Set<String>()
        func filled(_ entry: Entry) -> Entry {
            guard let response = found[entry.id] else { return entry }
            var entry = entry
            entry.count = response.totalRecordCount
            let fresh = response.items.filter { !used.contains($0.id) }
            if let pick = fresh.first(where: \.hasBackdropImage) {
                used.insert(pick.id)
                entry.imageURL = api.backdropURL(serverURL: server, itemId: pick.id, maxWidth: 700)
            } else if let pick = fresh.first {
                used.insert(pick.id)
                entry.imageURL = api.imageURL(serverURL: server, itemId: pick.id, maxWidth: 400)
            }
            return entry
        }
        libraries = libraries.map(filled)
        lists = lists.map(filled)
    }
}
