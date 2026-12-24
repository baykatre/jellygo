import SwiftUI

/// Name, server and the user's picture in a glass circle; opens the accounts, Quick Connect and the settings.
struct ProfileMenu: View {
    @EnvironmentObject private var appState: AppState
    /// A bar clips what grows out of its buttons, so the system presents the menu there.
    var isInToolbar = false
    /// Off where the row is full without it: the menu says who it is.
    var showsName = true
    let openSettings: () -> Void

    @State private var isOpen = false
    @State private var showAddAccount = false
    @State private var showQuickConnect = false
    @State private var showQuickConnectOff = false
    /// Runs once the system's menu is gone: nothing else can be presented before that.
    @State private var next: (() -> Void)?
    @Namespace private var glass

    private var currentId: String { "\(appState.userId)@\(appState.serverURL)" }

    /// One person has an account per address of the server.
    private var people: [[SavedAccount]] {
        appState.savedAccounts.reduce(into: []) { people, account in
            if let i = people.firstIndex(where: { $0[0].userId == account.userId }) { people[i].append(account) } else { people.append([account]) }
        }
    }

    var body: some View {
        Group {
            if isInToolbar {
                HStack(spacing: 10) { caption; button }.popover(isPresented: $isOpen) {
                    menu
                        .presentationCompactAdaptation(.popover)
                        .onDisappear { runNext() }
                }
            } else {
                HStack(spacing: 10) {
                    if showsName { caption.opacity(isOpen ? 0 : 1) }
                    Color.clear
                        .frame(width: 44, height: 44)
                        .overlay(alignment: .topTrailing) { growingMenu }
                }
            }
        }
        .sheet(isPresented: $showQuickConnect) {
            QuickConnectView(asSheet: true)
                .environmentObject(appState)
                .fittedSheet()
        }
        .alert(String(localized: "Quick Connect", bundle: AppState.currentBundle), isPresented: $showQuickConnectOff) {
            Button(String(localized: "OK", bundle: AppState.currentBundle), role: .cancel) {}
        } message: {
            Text(String(localized: "Quick Connect is turned off on this server.", bundle: AppState.currentBundle))
        }
        .addAccountSheet(isPresented: $showAddAccount)
    }

    private func open() { withAnimation(.smooth(duration: 0.35)) { isOpen = true } }

    private var caption: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(appState.username).font(.subheadline.weight(.semibold))
            // Offline the page is not the server's, and the "Offline" mark needs the room.
            if !appState.manualOffline, !appState.serverUnreachable {
                Text(appState.savedAccounts.first { $0.id == currentId }?.displayLabel ?? URL(string: appState.serverURL)?.host ?? appState.serverURL)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
                    .truncationMode(.middle)
            }
        }
        .lineLimit(1)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.6), radius: 3, x: 0, y: 1)
        .contentShape(.rect)
        .onTapGesture { open() }
        .accessibilityHidden(true)
    }

    private var button: some View {
        Button { open() } label: {
            UserAvatar(userId: appState.userId, username: appState.username, serverURL: appState.serverURL,
                       token: appState.token, size: 38)
                .padding(3)
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("menu", in: glass)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(appState.username)
    }

    /// The button itself grows into the menu.
    private var growingMenu: some View {
        ZStack(alignment: .topTrailing) {
            if isOpen {
                Color.clear
                    .contentShape(.rect)
                    .frame(width: 4000, height: 4000)
                    .onTapGesture { close() }
                    .accessibilityHidden(true)
                    .frame(width: 44, height: 44)
            }
            GlassEffectContainer {
                if isOpen {
                    menu
                        .frame(maxHeight: 560)
                        .fixedSize(horizontal: false, vertical: true)
                        .glassEffect(.regular, in: .rect(cornerRadius: 34))
                        .glassEffectID("menu", in: glass)
                        .accessibilityAddTraits(.isModal)
                        .accessibilityAction(.escape) { close() }
                } else {
                    button
                }
            }
        }
        .fixedSize()
    }

    private func close() {
        var transaction = Transaction(animation: .smooth(duration: 0.3))
        // The system's menu counts as closing for more than a second after it is out of sight, and holds back
        // what it opens: that takes its place at once.
        transaction.disablesAnimations = isInToolbar && next != nil
        withTransaction(transaction) { isOpen = false }
        if !isInToolbar { runNext() }
    }

    private func runNext() {
        next?()
        next = nil
    }

    private var menu: some View {
        ScrollView {
            VStack(spacing: 4) {
                ForEach(people, id: \.[0].userId) { accounts in
                    let account = accounts[0]
                    let isCurrent = account.userId == appState.userId
                    row(account.username, detail: accounts.count == 1 ? account.displayLabel : nil) {
                        if !isCurrent { _ = appState.switchAccount(account) }
                    } icon: {
                        UserAvatar(userId: account.userId, username: account.username, serverURL: account.serverURL,
                                   token: KeychainService.shared.getToken(forAccountId: account.tokenKey) ?? "", size: 36)
                    } mark: {
                        if isCurrent {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title2)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, JGColor.success)
                        }
                    }
                    .background(isCurrent ? AnyShapeStyle(.white.opacity(0.1)) : AnyShapeStyle(.clear), in: .capsule)
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                    if accounts.count > 1 {
                        ForEach(accounts) { address($0) }
                    }
                }
                row(String(localized: "Add Account", bundle: AppState.currentBundle)) {
                    next = {
                        if appState.isPro || appState.savedAccounts.isEmpty { showAddAccount = true } else { appState.showPaywall = true }
                    }
                } icon: { symbol("plus") }
                Divider().padding(.horizontal, 12).padding(.vertical, 4)
                if !appState.manualOffline {
                    row(String(localized: "Quick Connect", bundle: AppState.currentBundle)) { next = openQuickConnect } icon: { symbol("bolt.fill") }
                }
                row(String(localized: "Settings", bundle: AppState.currentBundle)) { next = openSettings } icon: { symbol("gearshape.fill") }
            }
            .padding(10)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 290)
    }

    private func openQuickConnect() {
        Task {
            let isOff = try? await JellyfinAPI.shared.quickConnectEnabled(serverURL: appState.serverURL) == false
            if isOff == true { showQuickConnectOff = true } else { showQuickConnect = true }
        }
    }

    /// One of the addresses of the person above.
    private func address(_ account: SavedAccount) -> some View {
        let isCurrent = account.id == currentId
        return Button {
            if !isCurrent { _ = appState.switchAccount(account) }
            close()
        } label: {
            HStack {
                Text(account.displayLabel).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if isCurrent { Image(systemName: "checkmark").fontWeight(.semibold) }
            }
            .font(.subheadline)
            .foregroundStyle(isCurrent ? .primary : .secondary)
            .padding(.leading, 60)
            .padding(.trailing, 17)
            .padding(.vertical, 8)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.body.weight(.semibold))
            .frame(width: 36, height: 36)
            .background(.white.opacity(0.1), in: .circle)
    }

    private func row(_ title: String, detail: String? = nil, action: @escaping () -> Void,
                     @ViewBuilder icon: () -> some View, @ViewBuilder mark: () -> some View = { EmptyView() }) -> some View {
        Button {
            action()
            close()
        } label: {
            HStack(spacing: 14) {
                icon()
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.body)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                mark()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }
}

/// Profile picture: the copy on this device, else the server's, else the first letter of the name.
struct UserAvatar: View {
    @EnvironmentObject private var appState: AppState
    let userId: String
    let username: String
    let serverURL: String
    let token: String
    let size: CGFloat

    private var url: URL? {
        if let local = DownloadManager.localUserAvatarURL(userId: userId) { return local }
        guard !appState.manualOffline else { return nil }
        // AsyncImage cannot send headers → token as `ApiKey` query.
        return JellyfinMediaRequestBuilder.mediaURL(
            serverURL: serverURL, path: "Users/\(userId)/Images/Primary",
            queryItems: [URLQueryItem(name: "maxWidth", value: "200")], token: token)
    }

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Color.white.opacity(0.2).overlay {
                    Text(username.prefix(1).uppercased())
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
    }
}

extension View {
    /// Signing in to one more account; closes itself when it was added or is already there.
    func addAccountSheet(isPresented: Binding<Bool>) -> some View {
        modifier(AddAccountSheet(isPresented: isPresented))
    }
}

private struct AddAccountSheet: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresented) {
                ServerView(compact: true)
                    .environmentObject(appState)
                    .fittedSheet()
                    .onAppear { appState.isAddingAccount = true }
                    .onDisappear { appState.isAddingAccount = false }
            }
            .onChange(of: appState.savedAccounts.count) { _, _ in isPresented = false }
            .onChange(of: appState.closeAddAccountSheet) { _, close in
                guard close, isPresented else { return }
                isPresented = false
                appState.closeAddAccountSheet = false
            }
    }
}
