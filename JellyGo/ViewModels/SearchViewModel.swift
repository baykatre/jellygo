import SwiftUI
import Combine
import os

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var results: [JellyfinSearchHint] = []
    @Published var isSearching = false
    @Published var filter: SearchFilter = .all

    enum SearchFilter: String, CaseIterable {
        case all = "All"
        case movie = "Movie"
        case series = "Series"
        case channels = "Channels"

        var itemType: String? {
            switch self {
            case .all:      return nil
            case .movie:    return "Movie"
            case .series:   return "Series"
            case .channels: return nil
            }
        }

        var icon: String {
            switch self {
            case .all:      return "square.grid.2x2"
            case .movie:    return "film"
            case .series:   return "tv"
            case .channels: return "dot.radiowaves.left.and.right"
            }
        }
    }

    var filteredResults: [JellyfinSearchHint] {
        if filter == .channels { return [] }
        guard let type = filter.itemType else { return results }
        return results.filter { $0.type == type }
    }

    @Published var recentItems: [JellyfinSearchHint] = []

    private let recentKey = "jellygo.recentSearches"
    private var searchTask: Task<Void, Never>?

    init() {
        if let data = UserDefaults.standard.data(forKey: recentKey),
           let saved = try? JSONDecoder().decode([JellyfinSearchHint].self, from: data) {
            recentItems = saved
        }
    }

    func addToRecent(_ hint: JellyfinSearchHint) {
        var items = recentItems.filter { $0.itemId != hint.itemId }
        items.insert(hint, at: 0)
        recentItems = Array(items.prefix(12))
        if let data = try? JSONEncoder().encode(recentItems) {
            UserDefaults.standard.set(data, forKey: recentKey)
        }
    }

    func clearRecent() {
        recentItems = []
        UserDefaults.standard.removeObject(forKey: recentKey)
    }

    /// The server's hints in the order a person expects: the title itself, then titles starting
    /// with the query, then a word of the title starting with it, then the query anywhere in the
    /// title (earlier first). Hints the server matched on something else (an original title, a
    /// person) come last. Within a group, shorter titles first, then the server's own order.
    nonisolated static func ranked(_ hints: [JellyfinSearchHint], for query: String) -> [JellyfinSearchHint] {
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let locale = Locale.current
        func rank(_ name: String) -> (Int, Int) {
            if name.compare(query, options: opts, locale: locale) == .orderedSame { return (0, 0) }
            guard let r = name.range(of: query, options: opts, locale: locale) else { return (4, 0) }
            let at = name.distance(from: name.startIndex, to: r.lowerBound)
            if at == 0 { return (1, 0) }
            let before = name[name.index(before: r.lowerBound)]
            if !before.isLetter && !before.isNumber { return (2, at) }
            return (3, at)
        }
        return hints.enumerated()
            .map { (offset: $0.offset, hint: $0.element, rank: rank($0.element.name)) }
            .sorted {
                if $0.rank.0 != $1.rank.0 { return $0.rank.0 < $1.rank.0 }
                if $0.rank.1 != $1.rank.1 { return $0.rank.1 < $1.rank.1 }
                if $0.rank.0 < 4, $0.hint.name.count != $1.hint.name.count { return $0.hint.name.count < $1.hint.name.count }
                return $0.offset < $1.offset
            }
            .map(\.hint)
    }

    func search(query: String, appState: AppState) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            results = []
            isSearching = false
            return
        }

        isSearching = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            do {
                let hints = try await JellyfinAPI.shared.search(
                    serverURL: appState.serverURL,
                    userId: appState.userId,
                    token: appState.token,
                    query: trimmed
                )
                results = Self.ranked(hints, for: trimmed)
            } catch {
                Logger(subsystem: "JellyGo", category: "SearchViewModel").error("search failed: \(error)")
            }
            isSearching = false
        }
    }
}
