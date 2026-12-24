import SwiftUI

/// The way into a server: the page of the first launch, or the "Add Account" sheet with the same steps.
struct ServerView: View {
    @EnvironmentObject private var appState: AppState
    @State private var model = SignInModel()

    /// true when adding an account to those already signed in.
    private let compact: Bool

    init(compact: Bool = false) {
        self.compact = compact
    }

    var body: some View {
        let saved = savedServers
        Group {
            if compact {
                AddAccountPage(model: model, savedServers: saved)
            } else {
                EntryPage(model: model, savedServers: saved)
            }
        }
        .task(id: saved) { await model.checkSavedServers(saved.map(\.url)) }
        .onChange(of: model.scanner.servers) { _, servers in
            if let first = servers.first { model.suggest(first.url) }
        }
        .onDisappear {
            model.stopScan()
            model.cancelQuickConnect()
        }
        .alert(String(localized: "Account Already Added", bundle: AppState.currentBundle),
               isPresented: $model.isDuplicate, presenting: model.duplicateUsername) { _ in
            Button(String(localized: "OK", bundle: AppState.currentBundle)) { appState.closeAddAccountSheet = true }
        } message: { username in
            Text(String(localized: "\(username) on \(model.server?.serverName ?? "") is already in your account list.", bundle: AppState.currentBundle))
        }
    }

    private var savedServers: [SavedServer] {
        var seen = Set<String>()
        return appState.savedAccounts.compactMap { account in
            seen.insert(account.serverURL).inserted ? SavedServer(name: account.serverName, url: account.serverURL) : nil
        }
    }
}

// MARK: - First launch

private struct EntryPage: View {
    let model: SignInModel
    let savedServers: [SavedServer]

    @Environment(\.isSplashOver) private var isSplashOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: EntryField?
    /// False while the page is still the splash screen's picture.
    @State private var hasEntered = false
    /// False until the page knows its measures. After signing out it is there without a splash screen
    /// before it, and what moved then would come flying out of the corner.
    @State private var isLaidOut = false
    @State private var screen = Screen()
    @State private var cardHeight: CGFloat = 130

    private var moves: Bool { isLaidOut && !reduceMotion }

    private struct Screen: Equatable {
        var size = CGSize.zero
        var insets = EdgeInsets()
    }

    private var step: EntryStep {
        if !hasEntered { .splash }
        else if model.server != nil { .signIn }
        else if !savedServers.isEmpty || !model.scanner.servers.isEmpty { .servers }
        else { .welcome }
    }

    var body: some View {
        // The room above the keyboard is read here and handed down, so that the logo and the words move
        // in the keyboard's own animation, together with the card.
        GeometryReader { area in
            page(heightAboveKeyboard: area.size.height)
                .frame(width: area.size.width, height: area.size.height, alignment: .bottom)
        }
        .foregroundStyle(.white)
        .background {
            GeometryReader { proxy in
                Color.clear.onChange(of: Screen(size: proxy.size, insets: proxy.safeAreaInsets), initial: true) { screen = $1 }
            }
            .ignoresSafeArea(.keyboard)
        }
        .onChange(of: isSplashOver, initial: true) { _, isOver in
            if isOver { hasEntered = true }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(100))
            isLaidOut = true
        }
        .onChange(of: model.server?.id) { _, id in
            // With Quick Connect there are two ways to go on; the keyboard would hide the choice.
            if id != nil, !model.offersQuickConnect { focus = .username }
        }
    }

    private func page(heightAboveKeyboard: CGFloat) -> some View {
        let isKeyboardUp = screen.size.height - heightAboveKeyboard > 60
        // The card stands on the home indicator's line; on a tall iPad it comes up to the words.
        let spaceBelowCard = isKeyboardUp ? 12
            : max(0, 16 - screen.insets.bottom) + max(0, (screen.size.height - 900) * 0.45)
        let layout = EntryLayout(step: step, size: screen.size, topInset: screen.insets.top,
                                 heightAboveCard: heightAboveKeyboard - spaceBelowCard - cardHeight)

        return ZStack(alignment: .bottom) {
            JGColor.canvas
                .ignoresSafeArea()
                .onTapGesture { focus = nil }
                .accessibilityHidden(true)

            GeometryReader { _ in
                EntryScene(model: model, layout: layout)
            }
            .ignoresSafeArea(.keyboard)

            if step == .servers {
                ServersPage(model: model, savedServers: savedServers, columnWidth: layout.columnWidth,
                            spaceForCard: cardHeight + spaceBelowCard)
                    .transition(.arriving(offset: reduceMotion ? 0 : 20))
            }

            GeometryReader { _ in
                EntryHeading(model: model, layout: layout, isScanning: model.isScanning)
            }
            .ignoresSafeArea(.keyboard)

            EntryCard(model: model, focus: $focus)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
                .frame(maxWidth: EntryLayout.widestCard)
                .padding(.horizontal, 16)
                .padding(.bottom, spaceBelowCard)
                .opacity(hasEntered ? 1 : 0)
                .offset(y: hasEntered || reduceMotion ? 0 : 190)
                .animation(isLaidOut ? .easeOut(duration: 0.7).delay(0.25) : nil, value: hasEntered)

            if step == .signIn {
                BackButton { focus = nil; model.backToServers() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.leading, 16)
                    .transition(.opacity)
            }
        }
        .animation(moves ? .smooth(duration: 0.55) : nil, value: step)
        .animation(moves ? .smooth(duration: 0.3) : nil, value: cardHeight)
        .animation(.smooth(duration: 0.3), value: model.notice)
        .animation(.smooth(duration: 0.3), value: model.quickConnectCode)
    }
}

private extension AnyTransition {
    /// The old step is gone before the new one is there; the two never lie on top of each other.
    static func arriving(offset: CGFloat) -> AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(y: offset)).animation(.smooth(duration: 0.4).delay(0.12)),
                    removal: .opacity.animation(.easeOut(duration: 0.12)))
    }
}

enum EntryStep { case splash, welcome, servers, signIn }

/// Where the logo, the words and the server's picture stand for a given amount of room.
struct EntryLayout: Equatable {
    let step: EntryStep
    /// The screen without its safe areas, also when the keyboard is up.
    let size: CGSize
    let topInset: CGFloat
    let heightAboveCard: CGFloat

    static let widestCard: CGFloat = 480
    /// The list keeps 20 points on each side, so on an iPad it ends where the card ends.
    var columnWidth: CGFloat { min(size.width, Self.widestCard + 40) }

    var isLogoInCorner: Bool { step == .servers || step == .signIn }

    var logoSize: CGFloat {
        switch step {
        case .splash: LogoMark.splashSize
        case .welcome: heightAboveCard < 420 ? 92 : 112
        case .servers, .signIn: 44
        }
    }

    /// The name and the sentence below the logo, for words of this height. They come and go in this one
    /// place: following the logo to the corner, they would cross the list.
    func wordsTop(height: CGFloat) -> CGFloat {
        let welcome = EntryLayout(step: .welcome, size: size, topInset: topInset, heightAboveCard: heightAboveCard)
        return welcome.logoCentre(wordsHeight: height).y + welcome.logoSize / 2 + welcome.wordsGap
    }

    private var wordsGap: CGFloat { logoSize > 100 ? 36 : 30 }

    func showsWords(height: CGFloat) -> Bool {
        step == .welcome && heightAboveCard >= logoSize + wordsGap + height + 24
    }

    /// Next to a keyboard on a small or turned phone there is no room for the logo at all.
    var showsLogo: Bool {
        switch step {
        case .splash, .servers: true
        case .welcome: heightAboveCard >= logoSize + 24
        case .signIn: false
        }
    }

    /// On the splash screen the middle of the screen. Then the card comes in below, and the logo and its
    /// words move up to the middle of what is left. With servers on the page it stands in the corner,
    /// where it also fades when one of them takes the middle.
    func logoCentre(wordsHeight: CGFloat) -> CGPoint {
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)
        switch step {
        case .splash:
            return middle
        case .servers, .signIn:
            return CGPoint(x: middle.x + columnWidth / 2 - 20 - logoSize / 2, y: 4 + logoSize / 2)
        case .welcome:
            let below = showsWords(height: wordsHeight) ? wordsGap + wordsHeight : 0
            return CGPoint(x: middle.x, y: (heightAboveCard - logoSize - below) / 2 + logoSize / 2)
        }
    }

    /// The server's picture on the sign-in step; 0 when only its name fits.
    func tileHeight(wordsHeight: CGFloat) -> CGFloat {
        let room = heightAboveCard - wordsHeight - 18 - 64
        return room < 72 ? 0 : min(198, room)
    }
}

/// The light and the rings, behind everything.
private struct EntryScene: View {
    let model: SignInModel
    let layout: EntryLayout

    var body: some View {
        let isSignIn = layout.step == .signIn
        ZStack {
            LogoGlow(scale: layout.isLogoInCorner ? 0.92 : layout.logoSize < 100 ? 0.82 : 1)
                .opacity(isSignIn || !layout.showsLogo ? 0 : layout.step == .servers ? 0.66 : 1)
                .position(glowCentre)
            SoftLight(color: Color(red: 0.502, green: 0.243, blue: 0.384), strength: 0.30, radii: CGSize(width: 190, height: 200))
                .opacity(isSignIn ? 1 : 0)
                .position(x: layout.size.width / 2, y: max(60, layout.heightAboveCard * 0.4))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var glowCentre: CGPoint {
        guard layout.isLogoInCorner else { return layout.logoCentre(wordsHeight: 80) }
        let corner = layout.logoCentre(wordsHeight: 0)
        return CGPoint(x: corner.x + 16, y: corner.y - 14)
    }
}

/// The logo with its rings and words, or the server that was chosen.
private struct EntryHeading: View {
    let model: SignInModel
    let layout: EntryLayout
    let isScanning: Bool

    @ScaledMetric(relativeTo: .subheadline) private var wordsWidth: CGFloat = 250
    @State private var wordsHeight: CGFloat = 80

    var body: some View {
        let centre = layout.logoCentre(wordsHeight: wordsHeight)
        let showsWords = layout.showsWords(height: wordsHeight)
        ZStack(alignment: .top) {
            LogoRings(radius: layout.logoSize * 0.7, isShown: layout.step == .welcome && layout.showsLogo, isScanning: isScanning,
                      top: 8 - layout.topInset - centre.y, bottom: layout.heightAboveCard - 6 - centre.y,
                      words: showsWords ? CGRect(x: -184, y: layout.logoSize / 2 + 8, width: 368, height: wordsHeight + 56) : .zero)
                .position(centre)

            VStack(spacing: 6) {
                Text(verbatim: "JellyGo")
                    .scaledFont(28, weight: .bold, upTo: 40)
                    .accessibilityAddTraits(.isHeader)
                Text(String(localized: "Scan your network or enter the address of your Jellyfin server.", bundle: AppState.currentBundle))
                    .scaledFont(15, upTo: 26)
                    .foregroundStyle(.white.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            .frame(width: max(0, min(wordsWidth, layout.size.width - 48)))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wordsHeight = $0 }
            .frame(width: layout.size.width)
            .opacity(showsWords ? 1 : 0)
            .animation(showsWords ? .easeOut(duration: 0.5).delay(0.4) : .easeOut(duration: 0.12), value: showsWords)
            // Only the fading has its own time; with the keyboard the words move as the logo does.
            .geometryGroup()
            .offset(y: layout.wordsTop(height: wordsHeight))
            .accessibilityHidden(!showsWords)

            LogoMark(size: layout.logoSize)
                .opacity(layout.showsLogo ? 1 : 0)
                .animation(.easeOut(duration: layout.showsLogo ? 0.3 : 0.12), value: layout.showsLogo)
                .geometryGroup()
                .position(centre)

            if layout.step == .signIn, let server = model.server {
                ChosenServer(server: server, url: model.address.url, layout: layout)
                    .transition(.arriving(offset: 0))
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .top)
        .allowsHitTesting(false)
    }
}

private struct ChosenServer: View {
    let server: JellyfinServerInfo
    let url: String
    let layout: EntryLayout

    @State private var wordsHeight: CGFloat = 60

    var body: some View {
        let tileHeight = layout.tileHeight(wordsHeight: wordsHeight)
        let height = wordsHeight + (tileHeight > 0 ? tileHeight + 18 : 0)
        VStack(spacing: 18) {
            if tileHeight > 0 {
                ServerTile(url: url, width: tileHeight / 1.5)
                    .shadow(color: .black.opacity(0.35), radius: 18, y: 12)
            }
            VStack(spacing: 5) {
                Text(server.serverName)
                    .scaledFont(28, weight: .bold, upTo: 40)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .accessibilityAddTraits(.isHeader)
                Text(url)
                    .scaledFont(15, upTo: 24)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .truncationMode(.middle)
            }
            .multilineTextAlignment(.center)
            // Clear of the back button.
            .padding(.horizontal, 68)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wordsHeight = $0 }
        }
        .frame(width: layout.size.width)
        .offset(y: max(0, (layout.heightAboveCard - height) / 2))
    }
}

/// Saved and found servers. The logo stands at the end of the title's line.
private struct ServersPage: View {
    let model: SignInModel
    let savedServers: [SavedServer]
    let columnWidth: CGFloat
    let spaceForCard: CGFloat

    var body: some View {
        ScrollView {
            ServerSections(model: model, saved: savedServers)
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
                .frame(maxWidth: columnWidth)
                .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .safeAreaBar(edge: .top, spacing: 0) {
            HStack(spacing: 10) {
                Text(String(localized: "Servers", bundle: AppState.currentBundle))
                    .scaledFont(34, weight: .bold, upTo: 44)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(verbatim: "JellyGo")
                    .scaledFont(15, weight: .semibold, upTo: 20)
                    .accessibilityHidden(true)
                Color.clear.frame(width: LogoPlace.size, height: LogoPlace.size)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 4)
            .frame(maxWidth: columnWidth)
            .frame(maxWidth: .infinity)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: spaceForCard)
        }
    }

    private enum LogoPlace { static let size: CGFloat = 44 }
}

/// The glass card at the bottom of the page; its form changes with the step.
private struct EntryCard: View {
    let model: SignInModel
    var focus: FocusState<EntryField?>.Binding

    var body: some View {
        // The buttons of all forms are in the same place; only what is above them changes.
        ZStack(alignment: .bottom) {
            if let code = model.quickConnectCode {
                QuickConnectForm(code: code, cancel: model.cancelQuickConnect)
                    .transition(.arriving(offset: 0))
            } else if model.server != nil {
                SignInForm(model: model, focus: focus)
                    .transition(.arriving(offset: 0))
            } else {
                AddressForm(model: model, focus: focus)
                    .transition(.arriving(offset: 0))
            }
        }
        .padding(11)
        .glassEffect(.regular, in: .rect(cornerRadius: 34))
    }
}

private struct BackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.backward")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Back", bundle: AppState.currentBundle))
    }
}

// MARK: - Add Account sheet

private struct AddAccountPage: View {
    let model: SignInModel
    let savedServers: [SavedServer]

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: EntryField?
    @State private var wantsOtherUser = false

    var body: some View {
        let knownUsers = knownUsers
        VStack(spacing: 0) {
            SheetHeader(showsBack: model.server != nil) {
                wantsOtherUser = false
                focus = nil
                model.backToServers()
            } close: { dismiss() }

            VStack(spacing: 24) {
                if let server = model.server {
                    ServerCaption(name: server.serverName, url: model.address.url)
                    if let code = model.quickConnectCode {
                        QuickConnectForm(code: code, cancel: model.cancelQuickConnect)
                    } else {
                        if !knownUsers.isEmpty {
                            KnownUsers(users: knownUsers) { model.add($0, appState: appState) }
                                .disabled(model.isLoading)
                        }
                        if knownUsers.isEmpty || wantsOtherUser {
                            SignInForm(model: model, focus: $focus)
                        } else {
                            Button(String(localized: "Sign in as a different user", bundle: AppState.currentBundle)) { wantsOtherUser = true }
                                .scaledFont(17, weight: .semibold, upTo: 26)
                                .frame(minHeight: 44)
                                .buttonStyle(.plain)
                        }
                    }
                } else {
                    if !savedServers.isEmpty || !model.scanner.servers.isEmpty {
                        ServerSections(model: model, saved: savedServers, tileWidth: 40)
                    }
                    AddressForm(model: model, focus: $focus)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
        .foregroundStyle(.white)
        .animation(.smooth(duration: 0.3), value: model.server?.id)
        .animation(.smooth(duration: 0.3), value: model.notice)
        .animation(.smooth(duration: 0.3), value: model.quickConnectCode)
        .animation(.smooth(duration: 0.3), value: wantsOtherUser)
        .onChange(of: model.server?.id) { _, id in
            if id != nil, self.knownUsers.isEmpty, !model.offersQuickConnect { focus = .username }
        }
    }

    /// Users of this server who are signed in already, also under another address of it.
    private var knownUsers: [SavedAccount] {
        guard let server = model.server else { return [] }
        let url = model.address.url
        var seen = Set<String>()
        return appState.savedAccounts.filter { account in
            let isHere = (account.serverId.map { !$0.isEmpty && $0 == server.id } ?? false) || account.serverURL == url
            return isHere && seen.insert(account.userId).inserted
        }
    }
}

private struct SheetHeader: View {
    let showsBack: Bool
    let back: () -> Void
    let close: () -> Void

    var body: some View {
        ZStack {
            Text(String(localized: "Add Account", bundle: AppState.currentBundle))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            HStack {
                if showsBack {
                    RoundButton(systemImage: "chevron.backward", label: String(localized: "Back", bundle: AppState.currentBundle), action: back)
                }
                Spacer()
                RoundButton(systemImage: "xmark", label: String(localized: "Cancel", bundle: AppState.currentBundle), action: close)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    private struct RoundButton: View {
        let systemImage: String
        let label: String
        let action: () -> Void

        var body: some View {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(.white.opacity(0.08), in: .circle)
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        }
    }
}

private struct ServerCaption: View {
    let name: String
    let url: String

    var body: some View {
        HStack(spacing: 13) {
            ServerTile(url: url, width: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .scaledFont(17, weight: .semibold, upTo: 28)
                Text(url)
                    .scaledFont(15, upTo: 24)
                    .foregroundStyle(.white.opacity(0.6))
            }
            .lineLimit(2)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct KnownUsers: View {
    let users: [SavedAccount]
    let add: (SavedAccount) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "Add existing account", bundle: AppState.currentBundle))
                .scaledFont(20, weight: .bold, upTo: 32)
                .accessibilityAddTraits(.isHeader)
            ForEach(users) { user in
                Button { add(user) } label: {
                    HStack(spacing: 12) {
                        Text(user.username.prefix(1).uppercased())
                            .font(.headline)
                            .frame(width: 40, height: 40)
                            .background(JGColor.brand, in: .circle)
                            .accessibilityHidden(true)
                        Text(user.username)
                            .scaledFont(17, weight: .semibold, upTo: 28)
                        Spacer()
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .frame(minHeight: 56)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
