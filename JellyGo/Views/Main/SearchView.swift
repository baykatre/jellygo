import SwiftUI

struct SearchView: View {
    /// true when hosted as the tab bar's search tab (no close button, system-placed field).
    var isTab = false
    /// Live TV's channels, when Live TV is on: they are searched here too, as there is one search.
    var liveTv: LiveTvViewModel? = nil
    /// Plays a found channel (in the Live TV tab, where its player is).
    var onOpenChannel: (JellyfinItem) -> Void = { _ in }
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appState: AppState
    @StateObject private var vm = SearchViewModel()
    @ObservedObject private var genreTiles = GenreTileStore.shared
    @State private var query = ""
    @State private var isSearchFocused = false
    @State private var hasAppeared = false

    /// The iPhone search tab draws its own large title (like the other tabs); the field stays
    /// the system one that grows out of the tab bar.
    private var ownField: Bool { isTab && horizontalSizeClass != .regular }

    /// iOS 27 gives the search tab its own round slot only if selecting it also focuses the
    /// system field (keyboard up at once). The tab is `.prominent` there instead, and the field
    /// is our own, under the title, like the Apple TV app: the keyboard opens when it is tapped.
    private var ownTextField: Bool {
        guard ownField, !AppDelegate.isPad else { return false }
        if #available(iOS 27, *) { return true }
        return false
    }
    @FocusState private var fieldFocused: Bool

    private var prompt: String {
        liveTv == nil
            ? String(localized: "Movies, series...", bundle: AppState.currentBundle)
            : String(localized: "Movies, series, channels...", bundle: AppState.currentBundle)
    }

    private var columns: [GridItem] { PosterGrid.columns(isRegular: horizontalSizeClass == .regular) }

    var body: some View {
        ItemStack {
        VStack(spacing: 0) {
        // The iPhone tab's own title and field stay put above whatever the results show,
        // so the field keeps focus while the content below changes.
        if ownField { searchHeader }
        Group {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                if !genreTiles.tiles.isEmpty {
                    browseView
                } else if vm.recentItems.isEmpty {
                    // Not before it is known that there are no genres to show instead.
                    if genreTiles.hasAnswer { emptyPrompt } else { Color.clear }
                } else {
                    recentGrid
                }
            } else if vm.isSearching && vm.filteredResults.isEmpty && channelResults.isEmpty {
                LateSpinner()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.filteredResults.isEmpty && channelResults.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                // The titles found so far stay, dimmed, while the next letters are looked up.
                resultsGrid
                    .opacity(vm.isSearching ? 0.4 : 1)
                    .animation(.easeInOut(duration: 0.2), value: vm.isSearching)
            }
        }
        .animation(.easeOut(duration: 0.2), value: genreTiles.tiles.isEmpty)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // The kept (empty, transparent) bar of iOS 27 would push the title below where Home's
        // sits: lay the page out from the top of the screen, under the status bar only.
        .modifier(BelowStatusBar(enabled: ownTextField))
        // Coloured by the first result (or the first recent item); graphite when empty.
        .contentTintPage([searchTintURL])
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(isTab && horizontalSizeClass == .regular || ownField ? "" : String(localized: "Search", bundle: AppState.currentBundle))
        .navigationBarTitleDisplayMode(isTab && horizontalSizeClass == .regular || ownField ? .inline : .large)
        // Our own title. With our own field (iOS 27) the bar stays, transparent, as on Explore:
        // a hidden bar made iOS 27 slide the genre list's back button across the title when
        // going back. With the system field (iOS 26) a kept bar would push the title down.
        .navigationBarHidden(ownField && !ownTextField)
        .toolbarBackground(ownTextField ? .hidden : .automatic, for: .navigationBar)
        // Wide iPhone (iPhone Duo open, landscape): the title in the toolbar, as on the other tabs.
        .modifier(SearchTabWideTitle(enabled: isTab))
        .modifier(SystemSearchField(enabled: !ownTextField, query: $query, isPresented: $isSearchFocused,
                                    placement: searchPlacement, prompt: prompt))
        .onAppear {
            guard !isTab, !hasAppeared else { return }
            hasAppeared = true
            isSearchFocused = true
        }
        .toolbar {
            if !isTab {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !ownField {
                ToolbarItem(placement: .topBarTrailing) {
                    filterMenu
                }
            }
        }
        .onChange(of: query) { _, new in
            vm.search(query: new, appState: appState)
        }
        .navigationDestination(for: JellyfinItem.self) { item in
            ItemDetailView(item: item)
        }
        .navigationDestination(for: ExploreBrowseDestination.self) { dest in
            ExploreSectionListView(destination: dest)
        }
        .task { await genreTiles.load(appState: appState) }
        }
    }

    /// As the search tab on iPhone the system morphs the field out of the tab bar button;
    /// on iPad (and in the full-screen cover) keep the search field directly visible to avoid
    /// a duplicate toolbar magnifying glass icon next to the floating tab bar's search button.
    private var searchPlacement: SearchFieldPlacement {
        (isTab && horizontalSizeClass != .regular) ? .automatic : .navigationBarDrawer(displayMode: .always)
    }

    // MARK: - Own title and field (iPhone tab)

    private var searchHeader: some View {
        VStack(spacing: 0) {
            PageHeader(title: String(localized: "Search", bundle: AppState.currentBundle)) {
                filterMenu
                    .font(.title2)
                    .tint(.white)
            }
            if ownTextField { searchField }
        }
    }

    /// The field, and while typing a Cancel button beside it (as the system field has): Cancel
    /// clears the text and puts the keyboard away. The keyboard's Search key, and scrolling
    /// the results, also put it away.
    private var searchField: some View {
        HStack(spacing: 12) {
            searchCapsule
            if fieldFocused {
                Button(String(localized: "Cancel", bundle: AppState.currentBundle)) {
                    query = ""
                    fieldFocused = false
                }
                .font(.body)
                .foregroundStyle(.white)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: fieldFocused)
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private var searchCapsule: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(prompt, text: $query)
                .focused($fieldFocused)
                .submitLabel(.search)
                .onSubmit { fieldFocused = false }
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
        .glassEffect(.regular.interactive(), in: Capsule())
        .contentShape(Capsule())
        .onTapGesture { fieldFocused = true }
    }

    // MARK: - Filter Menu

    /// "Channels" only when Live TV is on.
    private var filterOptions: [SearchViewModel.SearchFilter] {
        SearchViewModel.SearchFilter.allCases.filter { $0 != .channels || liveTv != nil }
    }

    private var filterMenu: some View {
        Menu {
            // A picker inside the menu: the system puts the check mark on the chosen filter.
            Picker(selection: $vm.filter) {
                ForEach(filterOptions, id: \.self) { filter in
                    Label(LocalizedStringKey(filter.rawValue), systemImage: filter.icon)
                        .tag(filter)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .symbolVariant(vm.filter == .all ? .none : .fill)
        }
    }

    // MARK: - Recent Grid

    private var recentGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(String(localized: "Recent Searches", bundle: AppState.currentBundle))
                        .font(.title3.bold())
                    Spacer()
                    Button(String(localized: "Clear", bundle: AppState.currentBundle)) { vm.clearRecent() }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 16)

                LazyVGrid(columns: columns, spacing: 20) {
                    ForEach(vm.recentItems) { hint in
                        NavigationLink(value: JellyfinItem(fromHint: hint)) {
                            SearchResultCard(hint: hint, serverURL: appState.serverURL, zoomId: "search-recent-" + hint.itemId)
                        }
                        .buttonStyle(.plain)
                        .zoomLink(itemId: hint.itemId, sourceId: "search-recent-" + hint.itemId)
                    }
                }
                .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 16)
            }
            .padding(.top, 12)
            .padding(.bottom, 32)
        }
    }

    // MARK: - Results Grid

    /// Channels under "All" and "Channels": the other filters ask for films or series.
    private var channelResults: [JellyfinItem] {
        guard let liveTv, vm.filter == .all || vm.filter == .channels else { return [] }
        return liveTv.searchChannels(matching: query)
    }

    /// Under "All" channels come after the films and series, three at most; on their own
    /// (no film or series found, or the "Channels" filter) they come first and all are listed.
    private var channelsOnly: Bool { vm.filter == .channels || vm.filteredResults.isEmpty }

    private var channelSection: some View {
        let shown = channelsOnly ? channelResults : Array(channelResults.prefix(3))
        return VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "Channels", bundle: AppState.currentBundle))
                .font(.title3.bold())
                .padding(.bottom, 6)
            ForEach(shown) { channel in
                Button { onOpenChannel(channel) } label: {
                    HStack(spacing: 12) {
                        LiveChannelLogo(channel: channel, serverURL: liveTv?.serverURL ?? appState.serverURL)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(channel.name).font(.body.weight(.medium)).lineLimit(1)
                            if let program = channel.currentProgram {
                                Text(program.name)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        Text(String(localized: "LIVE", bundle: AppState.currentBundle))
                            .scaledFont(11, weight: .bold, upTo: 17)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(JGColor.brand, in: RoundedRectangle(cornerRadius: 4))
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if channel.id != shown.last?.id { Divider().padding(.leading, 56) }
            }
            if channelResults.count > shown.count {
                // Opens the "Channels" filter, which lists every match.
                Button {
                    withAnimation(.spring(duration: 0.25)) { vm.filter = .channels }
                } label: {
                    HStack(spacing: 4) {
                        Text(String(format: String(localized: "%lld channels", bundle: AppState.currentBundle), channelResults.count))
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: horizontalSizeClass == .regular ? 560 : .infinity, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 16)
        .padding(.top, 12)
    }

    private var searchTintURL: URL? {
        let hint = query.trimmingCharacters(in: .whitespaces).isEmpty ? vm.recentItems.first : vm.filteredResults.first
        guard let hint else { return nil }
        return JellyfinAPI.shared.imageURL(serverURL: appState.serverURL, itemId: hint.itemId, maxWidth: 240)
    }

    private var resultsGrid: some View {
        ScrollView {
            if channelsOnly, !channelResults.isEmpty { channelSection }
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(vm.filteredResults) { hint in
                    NavigationLink(value: JellyfinItem(fromHint: hint)) {
                        SearchResultCard(hint: hint, serverURL: appState.serverURL, zoomId: "search-" + hint.itemId)
                    }
                    .buttonStyle(.plain)
                    .zoomLink(itemId: hint.itemId, sourceId: "search-" + hint.itemId)
                    .simultaneousGesture(TapGesture().onEnded { vm.addToRecent(hint) })
                }
            }
            .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 16)
            .padding(.top, 12)
            .padding(.bottom, channelsOnly || channelResults.isEmpty ? 32 : 8)
            if !channelsOnly, !channelResults.isEmpty {
                channelSection
                    .padding(.bottom, 32)
            }
        }
    }

    // MARK: - Browse (nothing typed yet)

    private var hInset: CGFloat { horizontalSizeClass == .regular ? 36 : 16 }

    private var tileColumns: [GridItem] {
        horizontalSizeClass == .regular
            ? [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 14)]
            : Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)
    }

    /// Recent searches as one row, then the genre tiles (like the Apple TV app's search tab).
    private var browseView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !vm.recentItems.isEmpty {
                    HStack {
                        Text(String(localized: "Recent Searches", bundle: AppState.currentBundle))
                            .font(.title3.bold())
                        Spacer()
                        Button(String(localized: "Clear", bundle: AppState.currentBundle)) { vm.clearRecent() }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, hInset)
                    recentLines
                    Text(String(localized: "Browse Genres", bundle: AppState.currentBundle))
                        .font(.title3.bold())
                        .padding(.horizontal, hInset)
                        .padding(.top, 10)
                }
                LazyVGrid(columns: tileColumns, spacing: 12) {
                    ForEach(genreTiles.tiles) { tile in
                        NavigationLink(value: ExploreBrowseDestination.genre(tile.name)) {
                            GenreTileView(tile: tile)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, hInset)
            }
            .padding(.top, 12)
            .padding(.bottom, 32)
        }
    }

    /// The last few searches as plain lines of text, newest first.
    private var recentLines: some View {
        let shown = Array(vm.recentItems.prefix(3))
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(shown) { hint in
                NavigationLink(value: JellyfinItem(fromHint: hint)) {
                    HStack(spacing: 12) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                        Text(hint.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if let year = hint.productionYear {
                            Text(String(year))
                                .font(.subheadline)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .simultaneousGesture(TapGesture().onEnded { vm.addToRecent(hint) })
                if hint.id != shown.last?.id { Divider().padding(.leading, 30) }
            }
        }
        .padding(.horizontal, hInset)
    }

    // MARK: - Empty State

    private var emptyPrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 52))
                .foregroundStyle(.tertiary)
            Text(String(localized: "Search for movies or series", bundle: AppState.currentBundle))
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(String(localized: "Start typing the name", bundle: AppState.currentBundle))
                .font(.subheadline)
                .foregroundStyle(.tertiary)

            if horizontalSizeClass == .regular {
                HStack(spacing: 8) {
                    ForEach(filterOptions, id: \.self) { filter in
                        let selected = vm.filter == filter
                        Button {
                            withAnimation(.spring(duration: 0.25)) { vm.filter = filter }
                        } label: {
                            Label(LocalizedStringKey(filter.rawValue), systemImage: filter.icon)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(selected ? .white : .secondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(selected ? JGColor.brand : Color.white.opacity(0.08), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.white.opacity(selected ? 0 : 0.12), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }
                }
                .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Search Result Card

struct SearchResultCard: View {
    let hint: JellyfinSearchHint
    let serverURL: String
    /// See `PosterCardView.zoomId`.
    var zoomId: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear.aspectRatio(2 / 3, contentMode: .fit).overlay {
                FallbackAsyncImage(
                    primaryURL: posterURL,
                    fallbackURL: nil,
                    placeholder: fallbackPoster
                )
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .zoomSource(zoomId)
            .overlay(alignment: .topTrailing) { typeTag }

            Text(hint.name)
                .font(.caption.weight(.medium))
                .nameLines()

            if let year = hint.productionYear {
                Text(String(year))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if let series = hint.series {
                Text(series)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        // As wide as its grid column (see `PosterGrid`).
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var posterURL: URL? {
        JellyfinMediaRequestBuilder.url(serverURL: serverURL, path: "Items/\(hint.itemId)/Images/Primary",
                                        queryItems: [URLQueryItem(name: "maxWidth", value: "380")])
    }

    private var fallbackPoster: some View {
        ZStack {
            Color.secondary.opacity(0.15)
            VStack(spacing: 8) {
                Image(systemName: typeIcon)
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
                Text(hint.name)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
                    .lineLimit(3)
            }
        }
    }

    private var typeTag: some View {
        Text(typeLabel)
            .scaledFont(11, weight: .semibold, upTo: 15)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(5)
    }

    private var typeLabel: LocalizedStringKey {
        switch hint.type {
        case "Movie":   return "Movie"
        case "Series":  return "Series"
        case "Episode": return "Episode"
        default:        return LocalizedStringKey(hint.type)
        }
    }

    private var typeIcon: String {
        switch hint.type {
        case "Movie":   return "film"
        case "Series":  return "tv"
        default:        return "play.rectangle"
        }
    }
}


/// The system search field, everywhere but the iOS 27 iPhone search tab (which draws its own).
private struct SystemSearchField: ViewModifier {
    let enabled: Bool
    @Binding var query: String
    @Binding var isPresented: Bool
    let placement: SearchFieldPlacement
    let prompt: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $query, isPresented: $isPresented, placement: placement, prompt: prompt)
        } else {
            content
        }
    }
}

private struct SearchTabWideTitle: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.largeScreenPageTitle(String(localized: "Search", bundle: AppState.currentBundle))
        } else {
            content
        }
    }
}

/// Places a header from the top of the screen, just under the status bar, ignoring a navigation
/// bar that is kept but shows nothing. Reads the window after layout (see `PageTitleInset`).
struct BelowStatusBar: ViewModifier {
    let enabled: Bool
    @State private var statusBar: CGFloat = 0

    func body(content: Content) -> some View {
        if enabled {
            content
                .padding(.top, statusBar)
                .ignoresSafeArea(.container, edges: .top)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                    DispatchQueue.main.async {
                        let top = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?
                            .keyWindow?.safeAreaInsets.top ?? 0
                        if top != statusBar { statusBar = top }
                    }
                }
        } else {
            content
        }
    }
}
