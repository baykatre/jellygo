import SwiftUI

/// The iPhone's Library tab (iPad has its libraries in the sidebar and keeps Explore).
struct LibraryBrowseView: View {
    private enum Page: Hashable { case genres }

    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @StateObject private var vm = LibraryHomeViewModel()
    /// The lines' icon column, growing with the text.
    @ScaledMetric(relativeTo: .title3) private var iconWidth: CGFloat = 26

    private func loc(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: AppState.currentBundle)
    }

    private var inset: CGFloat { PosterGrid.inset(isRegular: horizontalSizeClass == .regular) }

    var body: some View {
        ItemStack {
            VStack(spacing: 0) {
                if horizontalSizeClass != .regular { PageHeader(loc("Library")) }
                if vm.libraries.isEmpty && vm.lists.isEmpty {
                    Group {
                        if vm.isLoading {
                            ProgressView()
                        } else {
                            ContentUnavailableView {
                                Label(loc("No Content Found"), systemImage: "rectangle.stack")
                            } actions: {
                                Button(loc("Retry")) { Task { await vm.load(appState: appState, refresh: true) } }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    content
                }
            }
            // The bar stays, transparent, and the title sits where the other tabs have theirs
            // (see `SearchView`: a hidden bar slides the next page's back button across it).
            .modifier(BelowStatusBar(enabled: horizontalSizeClass != .regular))
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .largeScreenPageTitle(loc("Library"))
            .contentTintPage([vm.libraries.first?.imageURL])
            .navigationDestination(for: LibraryScope.self) { LibraryView(scope: $0) }
            .navigationDestination(for: Page.self) { _ in GenreListView(genres: vm.genres) }
            .navigationDestination(for: JellyfinItem.self) { ItemDetailView(item: $0) }
            .navigationDestination(for: ExploreBrowseDestination.self) { ExploreSectionListView(destination: $0) }
        }
        .task(id: "\(appState.sessionId)|\(appState.serverValidated)") { await vm.load(appState: appState) }
    }

    private var content: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 28) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                    ForEach(vm.libraries) { entry in
                        NavigationLink(value: LibraryScope.library(entry.library)) { LibraryTile(entry: entry) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, inset)

                lines.padding(.horizontal, inset)

                posterRow(loc("Top Rated Movies"), items: vm.topMovies, destination: .topRatedMovies(), id: "top-movie-")
                posterRow(loc("Top Rated TV Shows"), items: vm.topShows, destination: .topRatedSeries(), id: "top-show-")
            }
            .padding(.top, 4)
            .padding(.bottom, 40)
            // Wider than the screen, not unclipped: the page scrolls under its title (see `PastScreen`).
            .padding(.horizontal, PastScreen.length)
        }
        .padding(.horizontal, -PastScreen.length)
        .refreshable { await vm.load(appState: appState, refresh: true) }
    }

    // MARK: Lines

    private var lines: some View {
        VStack(spacing: 0) {
            NavigationLink(value: LibraryScope.favorites) {
                line(loc("Favorites"), icon: "heart", count: vm.favoriteCount)
            }
            ForEach(vm.lists) { entry in
                Divider().padding(.leading, iconWidth + 14)
                NavigationLink(value: LibraryScope.library(entry.library)) {
                    line(entry.library.name,
                         icon: entry.library.collectionType == "playlists" ? "list.bullet" : "square.stack",
                         count: entry.count)
                }
            }
            if !vm.genres.isEmpty {
                Divider().padding(.leading, iconWidth + 14)
                NavigationLink(value: Page.genres) {
                    line(loc("Genres"), icon: "tag", count: vm.genres.count)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func line(_ title: String, icon: String, count: Int?) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: iconWidth)
                .accessibilityHidden(true)
            Text(title).font(.body)
            Spacer(minLength: 8)
            if let count { Text(count, format: .number).foregroundStyle(.secondary) }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }

    // MARK: Rows

    @ViewBuilder
    private func posterRow(_ title: String, items: [JellyfinItem], destination: ExploreBrowseDestination, id: String) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                NavigationLink(value: destination) {
                    HStack(spacing: 6) {
                        Text(title).font(.title3.bold())
                        Image(systemName: "chevron.right")
                            .font(.subheadline.bold())
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, inset)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(items) { item in
                            NavigationLink(value: item) {
                                PosterCardView(item: item, serverURL: appState.serverURL, zoomId: id + item.id)
                            }
                            .buttonStyle(.plain)
                            .zoomLink(itemId: item.id, sourceId: id + item.id)
                        }
                    }
                    .padding(.horizontal, inset)
                }
                .scrollClipDisabled()
            }
        }
    }
}

// MARK: - Library tile

/// A library: artwork of one of its titles, its name and how much it holds.
private struct LibraryTile: View {
    let entry: LibraryHomeViewModel.Entry
    @ScaledMetric(relativeTo: .headline) private var height: CGFloat = 104

    var body: some View {
        Color.white.opacity(0.06)
            .frame(height: min(height, 170))
            .overlay {
                if let url = entry.imageURL {
                    FallbackAsyncImage(primaryURL: url, fallbackURL: nil, placeholder: Color.clear)
                }
            }
            .overlay {
                LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.library.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let count = entry.count {
                        Text(LibraryScope.countText(count))
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .minimumScaleFactor(0.8)
                .padding(12)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - Genres

/// Every genre of the server with its number of titles.
private struct GenreListView: View {
    let genres: [JellyfinGenre]

    var body: some View {
        List(genres) { genre in
            NavigationLink(value: LibraryScope.genre(genre.name)) {
                HStack {
                    Text(genre.name)
                    Spacer(minLength: 8)
                    if genre.titleCount > 0 {
                        Text(genre.titleCount, format: .number).foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 32)
            }
            .listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentTintPage([])
        .navigationTitle(String(localized: "Genres", bundle: AppState.currentBundle))
        .navigationBarTitleDisplayMode(.large)
    }
}
