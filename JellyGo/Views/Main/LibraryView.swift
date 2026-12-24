import SwiftUI

/// A list of titles as a poster grid, with its order and filters above it.
struct LibraryView: View {
    let scope: LibraryScope

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @EnvironmentObject private var appState: AppState
    @StateObject private var vm = LibraryViewModel()
    @State private var query: LibraryQuery

    init(scope: LibraryScope) {
        self.scope = scope
        _query = State(initialValue: .saved(for: scope))
    }
    init(library: JellyfinLibrary) { self.init(scope: .library(library)) }

    private var isRegular: Bool { horizontalSizeClass == .regular }
    private var inset: CGFloat { PosterGrid.inset(isRegular: isRegular) }

    /// Only a long list by name has the letters.
    private var showsLetters: Bool {
        !scope.keepsServerOrder && query.sort == .name && vm.totalCount > 40
            && verticalSizeClass != .compact // not high enough for them
    }

    var body: some View {
        ScrollViewReader { proxy in
            page.overlay(alignment: .trailing) {
                if showsLetters {
                    LetterIndex(letters: query.descending ? LibraryViewModel.letters.reversed() : LibraryViewModel.letters) { letter in
                        guard let place = await vm.place(of: letter, appState: appState), !Task.isCancelled else { return }
                        proxy.scrollTo(place, anchor: UnitPoint(x: 0.5, y: 0.015)) // a little air below the bar
                    }
                }
            }
        }
    }

    private var page: some View {
        ScrollView {
            VStack(spacing: 0) {
                if !scope.keepsServerOrder, vm.totalCount > 0 || query != LibraryQuery() {
                    LibraryFilterBar(scope: scope, genres: vm.genres, query: $query, inset: inset)
                        .padding(.bottom, 14)
                }
                if vm.totalCount == 0 {
                    if vm.isLoading {
                        ProgressView().padding(.top, 60)
                    } else {
                        emptyView.padding(.top, 60)
                    }
                } else {
                    grid
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        // The letters stand where the scroll bar would be.
        .scrollIndicators(showsLetters ? .hidden : .automatic)
        .contentTintPage([vm.first.flatMap { JellyfinAPI.shared.imageURL(serverURL: appState.serverURL, itemId: $0.id, maxWidth: 240) }])
        .navigationTitle(scope.title)
        .navigationSubtitle(vm.totalCount > 0 ? countText : "")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: JellyfinItem.self) { item in
            ItemDetailView(item: item)
        }
        .navigationDestination(for: LibraryScope.self) { scope in
            LibraryView(scope: scope)
        }
        .task(id: query) { await vm.load(scope, query: query, appState: appState) }
        .onChange(of: query) { _, new in new.save(for: scope) }
        .refreshable { await vm.load(scope, query: query, appState: appState, refresh: true) }
    }

    private var countText: String {
        LibraryScope.countText(vm.totalCount)
    }

    private var grid: some View {
        LazyVGrid(columns: PosterGrid.columns(isRegular: isRegular), spacing: 20) {
            // By place, not by title: a place keeps its spot while its title is still loading.
            ForEach(0..<vm.totalCount, id: \.self) { index in
                if let item = vm.item(at: index) {
                    card(item).buttonStyle(.plain)
                } else {
                    PosterPlaceholder()
                        .task {
                            // Places flown past do not ask for their page.
                            try? await Task.sleep(for: .milliseconds(120))
                            guard !Task.isCancelled else { return }
                            await vm.loadPage(at: index, appState: appState)
                        }
                }
            }
        }
        .padding(.horizontal, inset)
        // The old titles stay, dimmed, while a new order or filter loads.
        .opacity(vm.isLoading ? 0.4 : 1)
        .animation(.easeInOut(duration: 0.2), value: vm.isLoading)
    }

    /// A title opens its page, a collection or playlist its own list.
    @ViewBuilder
    private func card(_ item: JellyfinItem) -> some View {
        let poster = PosterCardView(item: item, serverURL: appState.serverURL, zoomId: "grid-" + item.id, fillsWidth: true)
        if ["BoxSet", "Playlist"].contains(item.type) {
            NavigationLink(value: LibraryScope.folder(item)) { poster }
        } else {
            NavigationLink(value: item) { poster }
                .zoomLink(itemId: item.id, sourceId: "grid-" + item.id)
        }
    }

    private var emptyView: some View {
        ContentUnavailableView {
            Label(String(localized: "No Content Found", bundle: AppState.currentBundle),
                  systemImage: scope.filter == "IsFavorite" ? "heart" : "film.stack")
        } description: {
            if let error = vm.error { Text(error) }
        } actions: {
            if vm.error != nil {
                Button(String(localized: "Retry", bundle: AppState.currentBundle)) {
                    Task { await vm.load(scope, query: query, appState: appState, refresh: true) }
                }
            } else if query.isFiltered {
                Button(String(localized: "Clear", bundle: AppState.currentBundle)) {
                    query.watch = nil
                    query.genres = []
                }
            }
        }
    }
}

/// The place of a title that is still loading, as large as its card.
private struct PosterPlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: 10)
                .fill(.white.opacity(0.07))
                .aspectRatio(2 / 3, contentMode: .fit)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: " ").font(.caption.weight(.medium)).nameLines()
                Text(verbatim: " ").font(.caption2)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Letters

/// A–Z along the edge, as in Contacts: a tap or a slide goes to the first title of a letter.
private struct LetterIndex: View {
    let letters: [String]
    let onPick: (String) async -> Void

    @Environment(\.layoutDirection) private var layoutDirection
    @State private var picked: String?
    @State private var isTouching = false
    @State private var jump: Task<Void, Never>?

    private static let rowHeight: CGFloat = 15

    var body: some View {
        VStack(spacing: 0) {
            ForEach(letters, id: \.self) { letter in
                Text(verbatim: letter)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(isTouching && letter == picked ? Color.white : JGColor.brandText)
                    .frame(width: 18, height: Self.rowHeight)
            }
        }
        .padding(.vertical, 6)
        .background { if isTouching { Capsule().fill(.ultraThinMaterial) } }
        .padding(.leading, 6) // easier to hit
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { touch in
                    isTouching = true
                    let row = Int((touch.location.y - 6) / Self.rowHeight)
                    pick(letters[min(max(row, 0), letters.count - 1)])
                }
                .onEnded { _ in isTouching = false }
        )
        .overlay(alignment: .topLeading) {
            if isTouching, let picked, let row = letters.firstIndex(of: picked) {
                Text(verbatim: picked)
                    .font(.title.bold())
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(.ultraThinMaterial, in: Circle())
                    .offset(x: layoutDirection == .rightToLeft ? 64 : -64, y: 6 + (CGFloat(row) + 0.5) * Self.rowHeight - 28)
                    .allowsHitTesting(false)
            }
        }
        .sensoryFeedback(.selection, trigger: picked) { _, _ in isTouching }
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: "A–Z"))
        .accessibilityValue(Text(verbatim: picked ?? letters[0]))
        .accessibilityAdjustableAction { direction in
            let row = letters.firstIndex(of: picked ?? letters[0]) ?? 0
            let next = direction == .increment ? row + 1 : row - 1
            if letters.indices.contains(next) { pick(letters[next]) }
        }
    }

    private func pick(_ letter: String) {
        guard letter != picked || jump == nil else { return }
        picked = letter
        jump?.cancel()
        jump = Task {
            // Sliding over the letters only goes where the finger rests.
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            await onPick(letter)
            if !Task.isCancelled { jump = nil }
        }
    }
}

// MARK: - Order and filters

/// The order, then the filters, each one tap away. What is on is filled.
private struct LibraryFilterBar: View {
    let scope: LibraryScope
    let genres: [String]
    @Binding var query: LibraryQuery
    let inset: CGFloat

    private func loc(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: AppState.currentBundle)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                sortMenu
                if scope.canFilter {
                    watchChip(.unwatched, loc("Unwatched"))
                    watchChip(.inProgress, loc("In Progress"))
                    if !genres.isEmpty { genreMenu }
                }
            }
            .padding(.horizontal, inset)
        }
    }

    private var sortMenu: some View {
        Menu {
            Section(loc("Sort")) {
                ForEach(LibraryQuery.Sort.allCases, id: \.self) { sort in
                    Button { query.pick(sort) } label: {
                        if sort == query.sort {
                            Label(sort.label, systemImage: query.descending ? "chevron.down" : "chevron.up")
                        } else {
                            Text(sort.label)
                        }
                    }
                }
            }
        } label: {
            FilterChip(title: query.sort.label, icon: query.descending ? "arrow.down" : "arrow.up")
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: loc("Sort") + ", " + query.sort.label))
    }

    private func watchChip(_ watch: LibraryQuery.Watch, _ title: String) -> some View {
        let isOn = query.watch == watch
        return Button { query.watch = isOn ? nil : watch } label: {
            FilterChip(title: title, isOn: isOn)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var genreTitle: String {
        switch query.genres.count {
        case 0: loc("Genres")
        case 1: query.genres.first ?? ""
        default: loc("Genres") + " · \(query.genres.count)"
        }
    }

    private var genreMenu: some View {
        Menu {
            // Always there, so the genres do not move under the finger after the first pick.
            Button(loc("Clear"), systemImage: "xmark") { query.genres = [] }
                .disabled(query.genres.isEmpty)
            // Several can be picked without the menu closing in between.
            ForEach(genres, id: \.self) { genre in
                Toggle(genre, isOn: Binding(
                    get: { query.genres.contains(genre) },
                    set: { if $0 { query.genres.insert(genre) } else { query.genres.remove(genre) } }
                ))
            }
            .menuActionDismissBehavior(.disabled)
        } label: {
            FilterChip(title: genreTitle,
                       trailingIcon: "chevron.down", isOn: !query.genres.isEmpty)
        }
        .buttonStyle(.plain)
    }
}

private struct FilterChip: View {
    let title: String
    var icon: String? = nil
    var trailingIcon: String? = nil
    var isOn = false

    var body: some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).font(.footnote.weight(.semibold)) }
            Text(title).lineLimit(1).fixedSize()
            if let trailingIcon { Image(systemName: trailingIcon).font(.caption.weight(.semibold)) }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        .background(isOn ? JGColor.brand : Color.white.opacity(0.1), in: Capsule())
        .contentShape(Capsule())
    }
}
