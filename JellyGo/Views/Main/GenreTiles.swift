import SwiftUI
import Combine

/// The genre tiles the search tab shows before anything is typed: the library's biggest genres,
/// each with the artwork of one of its best-rated titles, tinted with that artwork's own colour.
@MainActor
final class GenreTileStore: ObservableObject {
    static let shared = GenreTileStore()

    struct Tile: Identifiable, Hashable {
        let id: String
        let name: String
        let imageURL: URL?
    }

    @Published private(set) var tiles: [Tile] = []
    @Published private(set) var isLoading = false
    /// The server was asked, whether or not it had any.
    @Published private(set) var hasAnswer = false
    private var loadedFor: String?

    private static let maxTiles = 12

    private var inFlight: Task<Void, Never>?

    func load(appState: AppState) async {
        let key = appState.serverURL + "|" + appState.userId
        guard loadedFor != key, !appState.serverURL.isEmpty else { return }
        if let running = inFlight { await running.value; return }
        // Not tied to the view's task: leaving the tab mid-load must not cancel the requests
        // (cancelled requests came back empty, and the empty result was kept for good).
        let server = appState.serverURL, user = appState.userId, token = appState.token
        let task = Task { await self.fetch(server: server, user: user, token: token, key: key) }
        inFlight = task
        await task.value
        inFlight = nil
    }

    private func fetch(server: String, user: String, token: String, key: String) async {
        isLoading = true
        defer { isLoading = false; hasAnswer = true }

        let api = JellyfinAPI.shared
        guard let genres = try? await api.getGenres(serverURL: server, userId: user, token: token),
              !genres.isEmpty else { return }

        // Biggest genres first; a server that sends no counts keeps its own (alphabetical) order.
        let counted = genres.contains { $0.titleCount > 0 }
        let top = Array((counted ? genres.filter { $0.titleCount > 0 }.sorted { $0.titleCount > $1.titleCount } : genres)
            .prefix(Self.maxTiles))

        // A few candidates per genre, fetched together; picked in order so no title is used twice.
        var candidates: [String: [JellyfinItem]] = [:]
        await withTaskGroup(of: (String, [JellyfinItem]).self) { group in
            for genre in top {
                group.addTask {
                    let items = (try? await api.getItems(
                        serverURL: server, userId: user, token: token,
                        itemTypes: ["Movie", "Series"], sortBy: "CommunityRating,SortName",
                        sortOrder: "Descending", limit: 6, recursive: true, genres: [genre.name]
                    ))?.items ?? []
                    return (genre.id, items)
                }
            }
            for await (id, items) in group { candidates[id] = items }
        }

        var used = Set<String>()
        var result: [Tile] = []
        for genre in top {
            let items = candidates[genre.id] ?? []
            guard !items.isEmpty else { continue }
            let fresh = items.filter { !used.contains($0.id) }
            let withBackdrop = fresh.first { !($0.backdropImageTags ?? []).isEmpty }
            let pick: JellyfinItem = withBackdrop ?? fresh.first ?? items[0]
            used.insert(pick.id)
            let hasBackdrop = !(pick.backdropImageTags ?? []).isEmpty
            let url = hasBackdrop
                ? api.backdropURL(serverURL: server, itemId: pick.id, maxWidth: 700)
                : api.imageURL(serverURL: server, itemId: pick.id, maxWidth: 400)
            result.append(Tile(id: genre.id, name: genre.name, imageURL: url))
        }
        // Nothing came back (offline, server error): keep what we had and try again next time.
        guard !result.isEmpty else { return }
        tiles = result
        loadedFor = key
    }
}

/// One genre tile: artwork filling a tall rounded card, its lower part washed with the
/// artwork's own colour, the genre's name at the bottom.
struct GenreTileView: View {
    let tile: GenreTileStore.Tile
    @State private var image: UIImage?
    @State private var tint = Color(white: 0.22)

    var body: some View {
        Color(white: 0.14)
            .aspectRatio(0.67, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                }
            }
            .overlay {
                LinearGradient(stops: [
                    .init(color: tint.opacity(0.0), location: 0.25),
                    .init(color: tint.opacity(0.65), location: 0.65),
                    .init(color: tint.opacity(0.95), location: 1.0)
                ], startPoint: .top, endPoint: .bottom)
            }
            .overlay(alignment: .bottomLeading) {
                Text(tile.name)
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                    .padding(12)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .task(id: tile.imageURL) {
                guard let url = tile.imageURL, let img = await ImageCache.shared.fetch(url: url) else { return }
                if let palette = img.ambientPalette() {
                    // The colour of the artwork's lower half, a little darker so white text reads on it.
                    let c = (palette.colors[2] + palette.colors[3]) / 2 * 0.75
                    tint = Color(red: c.x, green: c.y, blue: c.z)
                }
                withAnimation(.easeOut(duration: 0.25)) { image = img }
            }
    }
}
