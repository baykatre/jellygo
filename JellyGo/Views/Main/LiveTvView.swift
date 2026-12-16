import SwiftUI

struct LiveTvView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var appState: AppState
    @ObservedObject var vm: LiveTvViewModel
    @ObservedObject var playerVM: PlayerViewModel

    @State private var currentChannel: JellyfinItem?
    @State private var isFullscreen = false
    @State private var showFavoritesOnly: Bool = UserDefaults.standard.bool(forKey: "jellygo.liveTvFavoritesOnly")

    @ObservedObject private var externalStore = ExternalLiveTvStore.shared

    private var filteredChannels: [JellyfinItem] {
        var list = vm.channels.filter(vm.matchesFilters)

        if showFavoritesOnly {
            list = list.filter { $0.userData?.isFavorite == true }
        }

        return list
    }

    /// The favourite channels, on their own strip above the full list.
    private var favoriteChannels: [JellyfinItem] {
        vm.channels.filter(vm.matchesFilters).filter { $0.userData?.isFavorite == true }
    }


    var body: some View {
        NavigationStack {
            Group {
                if vm.isLoading && vm.channels.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = vm.error, vm.channels.isEmpty {
                    ContentUnavailableView {
                        Label(String(localized: "Live TV", bundle: AppState.currentBundle), systemImage: "tv")
                    } description: {
                        Text(error)
                    } actions: {
                        Button(String(localized: "Retry", bundle: AppState.currentBundle)) {
                            Task { await vm.load(appState: appState) }
                        }
                    }
                } else if vm.channels.isEmpty {
                    ContentUnavailableView {
                        Label(String(localized: "No Channels", bundle: AppState.currentBundle), systemImage: "tv.slash")
                    } description: {
                        if externalStore.playlists.isEmpty && externalStore.showJellyfinChannels {
                            Text(String(localized: "No live TV channels found on this server.", bundle: AppState.currentBundle))
                        } else {
                            Text(String(localized: "No channels to show. Check the sources in Live TV Settings.", bundle: AppState.currentBundle))
                        }
                    } actions: {
                        Button(String(localized: "Retry", bundle: AppState.currentBundle)) {
                            Task { await vm.reloadJellyfin() }
                        }
                    }
                } else {
                    liveContent
                }
            }
            .safeAreaInset(edge: .top) {
                if horizontalSizeClass != .regular {
                    liveTvHeader
                }
            }
            .navigationBarHidden(horizontalSizeClass != .regular)
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationTitle("")
            .largeScreenPageTitle(String(localized: "Live TV", bundle: AppState.currentBundle))
            // The server's channel list is not fixed for the life of the app: ask again
            // when the screen comes back (throttled inside the view model).
            .onAppear {
                Task { await vm.refreshJellyfinIfStale() }
                openRequestedChannel()
            }
            .onChange(of: vm.channelToOpen?.id) { openRequestedChannel() }
        }
        .onChange(of: appState.playerEngine) { currentChannel = nil }
        .fullScreenCover(isPresented: $isFullscreen, onDismiss: {
            AppDelegate.orientationLock = .portrait
            PlayerContainerView.rotate(to: .portrait)
            // Apple's close button only takes the screen away.
            if appState.playerEngine == .apple { playerVM.stop() }
            if let playingItem = playerVM.item {
                // Sync channel if changed in fullscreen (user browsed channels while playing)
                if playingItem.id != currentChannel?.id,
                   let ch = vm.channels.first(where: { $0.id == playingItem.id }) {
                    currentChannel = ch
                }
            } else {
                // Player was fully stopped (closed via X) — nothing is playing anymore
                currentChannel = nil
            }
        }) {
            if let ch = currentChannel {
                JellyGoPlayerView(item: ch, vm: playerVM, externalVM: true)
                    .environmentObject(appState)
            }
        }
    }

    // MARK: - Header

    private var liveTvHeader: some View {
        PageHeader(String(localized: "Live TV", bundle: AppState.currentBundle))
    }

    /// A channel chosen in the search tab plays here, where its player lives.
    private func openRequestedChannel() {
        guard let channel = vm.channelToOpen else { return }
        vm.channelToOpen = nil
        selectChannel(channel)
    }

    // MARK: - Main Content

    private var inset: CGFloat { horizontalSizeClass == .regular ? 36 : 16 }

    private var liveContent: some View {
        VStack(spacing: 0) {
            filterBar

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !showFavoritesOnly && !favoriteChannels.isEmpty {
                        sectionTitle(String(localized: "Favorites", bundle: AppState.currentBundle))
                        favoritesStrip
                            .padding(.bottom, 18)
                    }

                    if !filteredChannels.isEmpty {
                        sectionTitle(String(localized: "All Channels", bundle: AppState.currentBundle))
                        channelList
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .contentTintPage(liveTintURLs)
            .animation(.default, value: filteredChannels.map(\.id))
        }
    }

    /// The channel on screen (playing, else the first favourite, else the first channel):
    /// its programme's picture if the guide has one, else the channel's own picture.
    private var liveTintURLs: [URL?] {
        guard let ch = currentChannel ?? favoriteChannels.first ?? filteredChannels.first else { return [] }
        let api = JellyfinAPI.shared
        return [ch.currentProgram.flatMap { api.imageURL(serverURL: appState.serverURL, itemId: $0.id, maxWidth: 240) },
                api.imageURL(serverURL: appState.serverURL, itemId: ch.id, maxWidth: 240)]
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.title3.bold())
            .padding(.horizontal, inset)
            .padding(.bottom, 8)
    }

    private var favoritesStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 12) {
                ForEach(favoriteChannels) { channel in
                    Button { selectChannel(channel) } label: {
                        LiveFavoriteCard(channel: channel, serverURL: vm.serverURL,
                                         isPlaying: channel.id == currentChannel?.id)
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)
                    .contextMenu { favoriteMenu(channel) }
                }
            }
            .padding(.horizontal, inset)
        }
    }

    /// One row per channel; on iPad two columns of rows.
    private var channelList: some View {
        LazyVGrid(columns: horizontalSizeClass == .regular
                    ? [GridItem(.adaptive(minimum: 340), spacing: 28)]
                    : [GridItem(.flexible())],
                  spacing: 0) {
            ForEach(filteredChannels) { channel in
                LiveChannelRow(channel: channel, serverURL: vm.serverURL,
                               isPlaying: channel.id == currentChannel?.id,
                               onPlay: { selectChannel(channel) },
                               onFavorite: { toggleFavorite(channel) })
                    .contextMenu { favoriteMenu(channel) }
            }
        }
        .padding(.horizontal, inset)
    }

    @ViewBuilder
    private func favoriteMenu(_ channel: JellyfinItem) -> some View {
        Button { toggleFavorite(channel) } label: {
            if channel.userData?.isFavorite == true {
                Label(String(localized: "Remove from Favorites", bundle: AppState.currentBundle), systemImage: "heart.slash")
            } else {
                Label(String(localized: "Add to Favorites", bundle: AppState.currentBundle), systemImage: "heart")
            }
        }
    }

    // MARK: - Actions

    private func selectChannel(_ channel: JellyfinItem) {
        currentChannel = channel
        if playerVM.item?.id != channel.id {
            startPlaying(channel)
        }
        goFullscreen()
    }

    private func goFullscreen() {
        print("[LIVETV] goFullscreen called, setting isFullscreen=true")
        if AppDelegate.allowsFreeRotation() {
            isFullscreen = true
            return
        }
        AppDelegate.orientationLock = .landscape
        PlayerContainerView.rotate(to: .landscapeRight)
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            isFullscreen = true
            print("[LIVETV] isFullscreen set to true")
        }
    }

    private func startPlaying(_ channel: JellyfinItem) {
        playerVM.stop()
        Task {
            await playerVM.load(item: channel, appState: appState)
        }
    }

    private func toggleFavorite(_ channel: JellyfinItem) {
        let current = channel.userData?.isFavorite == true
        Task {
            await vm.setFavorite(channel, !current)
        }
    }

    // MARK: - Filters

    /// All, Favourites, then the playlist's groups; the sources only when there are several.
    private var filterBar: some View {
        VStack(spacing: 6) {
            if vm.availableSources.count > 1 {
                filterChipRow {
                    filterChip(String(localized: "All", bundle: AppState.currentBundle),
                               count: vm.channelCount(for: .all), selected: vm.sourceFilter == .all, small: true) {
                        vm.sourceFilter = .all
                    }
                    ForEach(vm.availableSources) { source in
                        filterChip(source.title, icon: source.icon, count: vm.channelCount(for: source.filter),
                                   selected: vm.sourceFilter == source.filter, small: true) {
                            vm.sourceFilter = source.filter
                        }
                    }
                }
            }
            filterChipRow {
                filterChip(String(localized: "All", bundle: AppState.currentBundle),
                           selected: !showFavoritesOnly && vm.groupFilter == nil) {
                    setFavoritesOnly(false)
                    vm.groupFilter = nil
                }
                filterChip(String(localized: "Favorites", bundle: AppState.currentBundle),
                           icon: "heart.fill", selected: showFavoritesOnly) {
                    setFavoritesOnly(!showFavoritesOnly)
                }
                ForEach(vm.availableGroups, id: \.self) { group in
                    filterChip(group, selected: vm.groupFilter == group) {
                        vm.groupFilter = vm.groupFilter == group ? nil : group
                    }
                }
            }
        }
        .padding(.bottom, 10)
    }

    private func setFavoritesOnly(_ on: Bool) {
        showFavoritesOnly = on
        UserDefaults.standard.set(on, forKey: "jellygo.liveTvFavoritesOnly")
    }

    private func filterChipRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) { content() }
                .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 16)
        }
    }

    private func filterChip(_ title: String, icon: String? = nil, count: Int? = nil, selected: Bool,
                            small: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.spring(duration: 0.3)) { action() }
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 11, weight: .bold))
                }
                Text(title)
                    .lineLimit(1)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .opacity(0.6)
                }
            }
                .font(.system(size: small ? 12 : 13, weight: .semibold))
                .foregroundStyle(selected ? Color.black : Color.primary)
                .padding(.horizontal, small ? 10 : 12)
                .padding(.vertical, small ? 5 : 7)
                .background(selected ? Color.white : Color.white.opacity(0.08), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(selected ? 0 : 0.10), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Channel Logo

/// The channel's logo, or its initials on a colour of its own (the same colour every time).
struct LiveChannelLogo: View {
    let channel: JellyfinItem
    let serverURL: String
    var width: CGFloat = 44
    var height: CGFloat = 30

    static func initials(of name: String) -> String {
        let words = name
            .replacingOccurrences(of: "TR:", with: "")
            .split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" })
            .map(String.init)
            .filter { !["HD", "FHD", "UHD", "4K", "RAW", "TV"].contains($0.uppercased()) }
        guard let first = words.first else { return String(name.prefix(2)).uppercased() }
        if words.count == 1 { return String(first.prefix(3)).uppercased() }
        let letters = words.prefix(3).compactMap(\.first).map(String.init).joined()
        return letters.uppercased()
    }

    /// String.hashValue changes every launch: add up the letters instead.
    static func colour(for name: String) -> Color {
        let sum = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return Color(hue: Double(sum % 360) / 360, saturation: 0.55, brightness: 0.55)
    }

    var body: some View {
        FallbackAsyncImage(
            primaryURL: LiveTvChannelArt.logoURL(for: channel, serverURL: serverURL, maxWidth: 160),
            fallbackURL: nil,
            placeholder: Text(Self.initials(of: channel.name))
                .font(.system(size: height * 0.42, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Self.colour(for: channel.name)),
            contentMode: .fit
        )
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// How far the programme on air has gone.
struct ProgramProgress: View {
    let progress: Double
    var width: CGFloat? = nil

    var body: some View {
        Capsule()
            .fill(.white.opacity(0.16))
            .overlay(alignment: .leading) {
                GeometryReader { g in
                    Capsule().fill(JGColor.brandText).frame(width: g.size.width * min(max(progress, 0), 1))
                }
            }
            .frame(width: width, height: 3)
    }
}

// MARK: - Favourite Card

private struct LiveFavoriteCard: View {
    let channel: JellyfinItem
    let serverURL: String
    let isPlaying: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                LiveChannelLogo(channel: channel, serverURL: serverURL, width: 48, height: 32)
                Spacer(minLength: 0)
                Text(String(localized: "LIVE", bundle: AppState.currentBundle))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(JGColor.brand, in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(.bottom, 2)
            Text(channel.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(channel.currentProgram?.name ?? String(localized: "No program info", bundle: AppState.currentBundle))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            ProgramProgress(progress: channel.currentProgram?.progress ?? 0)
                .opacity(channel.currentProgram == nil ? 0 : 1)
        }
        .padding(12)
        .frame(width: 176, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            if isPlaying {
                RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(JGColor.brandText, lineWidth: 1.5)
            }
        }
    }
}

// MARK: - Channel Row

/// Number, logo, name and what is on; the heart on the right adds or removes a favourite.
private struct LiveChannelRow: View {
    let channel: JellyfinItem
    let serverURL: String
    let isPlaying: Bool
    let onPlay: () -> Void
    let onFavorite: () -> Void

    private var isFavorite: Bool { channel.userData?.isFavorite == true }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    Text(channel.channelNumber ?? "")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 30, alignment: .trailing)
                    LiveChannelLogo(channel: channel, serverURL: serverURL)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(channel.name)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            if isPlaying {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.caption)
                                    .foregroundStyle(JGColor.brandText)
                            }
                        }
                        Text(channel.currentProgram?.name ?? String(localized: "No program info", bundle: AppState.currentBundle))
                            .font(.subheadline)
                            .foregroundStyle(channel.currentProgram == nil ? .tertiary : .secondary)
                            .lineLimit(1)
                        if let progress = channel.currentProgram?.progress, progress > 0 {
                            ProgramProgress(progress: progress, width: 64)
                                .padding(.top, 2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onFavorite) {
                Image(systemName: isFavorite ? "heart.fill" : "heart")
                    .font(.body)
                    .foregroundStyle(isFavorite ? AnyShapeStyle(JGColor.brandText) : AnyShapeStyle(.tertiary))
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: isFavorite ? "Remove from Favorites" : "Add to Favorites",
                                       bundle: AppState.currentBundle))
        }
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Divider().padding(.leading, 98)
        }
    }
}
