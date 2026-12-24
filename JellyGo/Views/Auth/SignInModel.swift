import Foundation
import Observation

/// What the entry screen knows and does: find a server, connect to it, sign in.
@Observable
final class SignInModel {
    enum Notice: Equatable {
        case error(String)
        case noServerFound
        case localNetworkNotAllowed
    }

    let scanner = ServerScanner()

    private(set) var address = ServerAddress()
    private(set) var isScanning = false
    /// Saved servers that answered: the light on their picture is green.
    private(set) var reachableURLs: Set<String> = []

    /// The server that was connected to; from then on the page is about signing in.
    private(set) var server: JellyfinServerInfo?
    private(set) var offersQuickConnect = false
    private(set) var quickConnectCode: String?
    private(set) var isLoading = false
    private(set) var notice: Notice?

    var username = "" { didSet { if username != oldValue { notice = nil } } }
    var password = "" { didSet { if password != oldValue { notice = nil } } }

    /// The user who was to be added but is on the list already.
    private(set) var duplicateUsername: String?
    var isDuplicate: Bool {
        get { duplicateUsername != nil }
        set { if !newValue { duplicateUsername = nil } }
    }

    /// http or https was picked by hand, or came with the address: typing no longer changes it.
    private var isConnectionChosen = false
    private var scanTask: Task<Void, Never>?
    private var quickConnectTask: Task<Void, Never>?

    // MARK: - Address

    var host: String {
        get { address.host }
        set {
            guard newValue != address.host else { return }
            notice = nil
            if newValue.contains("://") {
                address = ServerAddress(newValue)
                isConnectionChosen = true
            } else {
                address.host = newValue
                if newValue.isEmpty { isConnectionChosen = false }
                if !isConnectionChosen { address.guessConnection() }
            }
        }
    }

    var port: String {
        get { address.port }
        set {
            guard newValue != address.port else { return }
            notice = nil
            address.port = String(newValue.filter(\.isNumber).prefix(5))
            isConnectionChosen = true
        }
    }

    func toggleSecure() {
        notice = nil
        address.setSecure(!address.isSecure)
        isConnectionChosen = true
    }

    private func setAddress(_ url: String) {
        address = ServerAddress(url)
        isConnectionChosen = true
    }

    // MARK: - Servers

    func toggleScan() {
        if isScanning { return stopScan() }
        notice = nil
        isScanning = true
        scanTask = Task {
            let outcome = await scanner.scan()
            guard !Task.isCancelled else { return }
            isScanning = false
            switch outcome {
            case .nothingFound: notice = .noServerFound
            case .notAllowed: notice = .localNetworkNotAllowed
            case .found, nil: break
            }
        }
    }

    func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
    }

    /// The first server that is found is written into the address field, unless something is there.
    func suggest(_ url: String) {
        guard address.isEmpty else { return }
        setAddress(url)
    }

    func checkSavedServers(_ urls: [String]) async {
        await withTaskGroup(of: String?.self) { group in
            for url in urls {
                group.addTask { (try? await JellyfinAPI.shared.checkServer(url: url)) == nil ? nil : url }
            }
            for await url in group {
                if let url { reachableURLs.insert(url) }
            }
        }
    }

    // MARK: - Connecting

    func connect(to url: String) async {
        setAddress(url)
        await connect()
    }

    func connect() async {
        guard !address.isEmpty, !isLoading else { return }
        address.tidy()
        stopScan()
        notice = nil
        isLoading = true
        defer { isLoading = false }

        let url = address.url
        do {
            async let quickConnect = try? JellyfinAPI.shared.quickConnectEnabled(serverURL: url)
            let info = try await JellyfinAPI.shared.checkServer(url: url)
            offersQuickConnect = await quickConnect ?? false
            server = info
        } catch {
            notice = .error(connectionMessage(for: error))
        }
    }

    func backToServers() {
        cancelQuickConnect()
        server = nil
        offersQuickConnect = false
        username = ""
        password = ""
        notice = nil
    }

    // MARK: - Signing in

    func signIn(appState: AppState) async {
        guard !username.isEmpty, !isLoading else { return }
        notice = nil
        isLoading = true
        defer { isLoading = false }
        do {
            let response = try await JellyfinAPI.shared.login(serverURL: address.url, username: username, password: password)
            finish(response, appState: appState)
        } catch {
            notice = .error(signInMessage(for: error))
        }
    }

    /// Adds a user of this server who is signed in under another address of it.
    func add(_ account: SavedAccount, appState: AppState) {
        let token = KeychainService.shared.getToken(forAccountId: account.tokenKey) ?? appState.token
        let isDuplicate = appState.addAccount(serverURL: address.url, serverName: server?.serverName ?? "",
                                              userId: account.userId, username: account.username,
                                              token: token, serverId: server?.id ?? "")
        if isDuplicate { duplicateUsername = account.username }
    }

    private func finish(_ response: JellyfinAuthResponse, appState: AppState) {
        let name = server?.serverName ?? ""
        if appState.isAddingAccount {
            let isDuplicate = appState.addAccount(serverURL: address.url, serverName: name,
                                                  userId: response.user.id, username: response.user.name,
                                                  token: response.accessToken, serverId: response.serverId)
            if isDuplicate { duplicateUsername = response.user.name }
        } else {
            appState.login(serverURL: address.url, serverName: name,
                           userId: response.user.id, username: response.user.name,
                           token: response.accessToken, serverId: response.serverId)
        }
    }

    // MARK: - Quick Connect

    func startQuickConnect(appState: AppState) async {
        guard !isLoading else { return }
        notice = nil
        isLoading = true
        defer { isLoading = false }
        let url = address.url
        do {
            let request = try await JellyfinAPI.shared.quickConnectInitiate(serverURL: url)
            quickConnectCode = request.code
            quickConnectTask = Task { await waitForApproval(secret: request.secret, url: url, appState: appState) }
        } catch {
            notice = .error(signInMessage(for: error))
        }
    }

    func cancelQuickConnect() {
        quickConnectTask?.cancel()
        quickConnectTask = nil
        quickConnectCode = nil
    }

    private func waitForApproval(secret: String, url: String, appState: AppState) async {
        while true {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            guard (try? await JellyfinAPI.shared.quickConnectCheck(serverURL: url, secret: secret)) == true else { continue }
            do {
                let response = try await JellyfinAPI.shared.quickConnectAuthenticate(serverURL: url, secret: secret)
                guard !Task.isCancelled else { return }
                finish(response, appState: appState)
            } catch {
                guard !Task.isCancelled else { return }
                notice = .error(signInMessage(for: error))
            }
            quickConnectCode = nil
            return
        }
    }

    // MARK: - Messages

    private func signInMessage(for error: Error) -> String {
        if case JellyfinAPIError.networkError = error { return connectionMessage(for: error) }
        return error.localizedDescription
    }

    private func connectionMessage(for error: Error) -> String {
        guard case JellyfinAPIError.networkError(let cause) = error else {
            // Something answers there and asks for a password of its own.
            if case JellyfinAPIError.unauthorized = error {
                return JellyfinAPIError.notAJellyfinServer.localizedDescription
            }
            return error.localizedDescription
        }
        switch (cause as? URLError)?.code {
        case .appTransportSecurityRequiresSecureConnection:
            return String(localized: "This address only works with https.", bundle: AppState.currentBundle)
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return String(localized: "No secure connection. Check the port and the server's certificate.", bundle: AppState.currentBundle)
        default:
            return String(localized: "The server can't be reached. Check the address and the port.", bundle: AppState.currentBundle)
        }
    }
}
