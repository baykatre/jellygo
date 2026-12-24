import SwiftUI

// The three forms of the entry screen: the server's address, the user, and the Quick Connect code.
// They sit on the glass card of the first page and directly on the "Add Account" sheet.

enum EntryField { case host, port, username, password }

// MARK: - Address

struct AddressForm: View {
    @Bindable var model: SignInModel
    var focus: FocusState<EntryField?>.Binding

    @ScaledMetric(relativeTo: .body) private var portWidth: CGFloat = 54

    var body: some View {
        let hasAddress = !model.address.isEmpty
        VStack(spacing: 10) {
            HStack(spacing: 0) {
                ConnectionTypeButton(isSecure: model.address.isSecure, action: model.toggleSecure)

                TextField(String(localized: "Server Address", bundle: AppState.currentBundle), text: $model.host,
                          prompt: Text(verbatim: "192.168.1.1").foregroundStyle(.white.opacity(0.5)))
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .submitLabel(.go)
                    .focused(focus, equals: .host)
                    .accessibilityLabel(String(localized: "Server Address", bundle: AppState.currentBundle))
                    .onSubmit { Task { await model.connect() } }
                    .padding(.leading, 12)
                    .frame(minHeight: 50)

                if hasAddress {
                    Button { model.host = ""; focus.wrappedValue = .host } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.6))
                            .frame(width: 44, height: 50)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Clear", bundle: AppState.currentBundle))
                }

                Text(verbatim: ":")
                    .foregroundStyle(.white.opacity(0.6))
                    .accessibilityHidden(true)
                TextField(String(localized: "Port", bundle: AppState.currentBundle), text: $model.port,
                          prompt: Text(verbatim: model.address.isSecure ? ServerAddress.securePort : ServerAddress.plainPort)
                              .foregroundStyle(.white.opacity(0.5)))
                    .keyboardType(.numberPad)
                    .focused(focus, equals: .port)
                    .accessibilityLabel(String(localized: "Port", bundle: AppState.currentBundle))
                    .frame(width: min(portWidth, 80))
                    .frame(minHeight: 50)
                    .padding(.leading, 3)
            }
            // An address reads from left to right in every language.
            .environment(\.layoutDirection, .leftToRight)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .entryFields(isFocused: focus.wrappedValue == .host || focus.wrappedValue == .port)
            .disabled(model.isLoading)

            if let notice = model.notice {
                EntryNotice(notice: notice)
            }

            EntryButtonPair {
                EntryButton(title: model.isScanning
                                ? String(localized: "Scanning\u{2026}", bundle: AppState.currentBundle)
                                : String(localized: "Scan", bundle: AppState.currentBundle),
                            systemImage: "dot.radiowaves.left.and.right",
                            isProminent: !hasAddress, isBusy: model.isScanning) {
                    focus.wrappedValue = nil
                    model.toggleScan()
                }
                .disabled(model.isLoading)

                EntryButton(title: String(localized: "Connect", bundle: AppState.currentBundle),
                            systemImage: "arrow.forward",
                            isProminent: hasAddress, isBusy: model.isLoading) {
                    if hasAddress {
                        focus.wrappedValue = nil
                        Task { await model.connect() }
                    } else {
                        focus.wrappedValue = .host
                    }
                }
                .disabled(model.isLoading)
            }
        }
    }
}

private struct ConnectionTypeButton: View {
    let isSecure: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: isSecure ? "lock.fill" : "lock.open")
                    .scaledFont(13, weight: .semibold, upTo: 20)
                Text(verbatim: isSecure ? "https" : "http")
                    .scaledFont(15, weight: .semibold, upTo: 22)
            }
            .foregroundStyle(isSecure ? JGColor.success : .white)
            .padding(.leading, 10)
            .padding(.trailing, 12)
            .frame(minHeight: 32)
            .background(.white.opacity(0.12), in: .capsule)
            .fixedSize()
            .padding(.leading, 9)
            .frame(minHeight: 50)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Connection type", bundle: AppState.currentBundle))
        .accessibilityValue(Text(verbatim: isSecure ? "https" : "http"))
    }
}

// MARK: - User

struct SignInForm: View {
    @Bindable var model: SignInModel
    var focus: FocusState<EntryField?>.Binding

    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 0) {
                SignInRow(systemImage: "person") {
                    TextField(String(localized: "Username", bundle: AppState.currentBundle), text: $model.username,
                              prompt: Text(String(localized: "Username", bundle: AppState.currentBundle)).foregroundStyle(.white.opacity(0.6)))
                        .textContentType(.username)
                        .submitLabel(.next)
                        .focused(focus, equals: .username)
                        .accessibilityLabel(String(localized: "Username", bundle: AppState.currentBundle))
                        .onSubmit { focus.wrappedValue = .password }
                }
                Rectangle()
                    .fill(.white.opacity(0.14))
                    .frame(height: 1)
                    .padding(.leading, 50)
                SignInRow(systemImage: "lock") {
                    SecureField(String(localized: "Password", bundle: AppState.currentBundle), text: $model.password,
                                prompt: Text(String(localized: "Password", bundle: AppState.currentBundle)).foregroundStyle(.white.opacity(0.6)))
                        .textContentType(.password)
                        .submitLabel(.go)
                        .focused(focus, equals: .password)
                        .accessibilityLabel(String(localized: "Password", bundle: AppState.currentBundle))
                        .onSubmit(signIn)
                }
            }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .entryFields(isFocused: focus.wrappedValue == .username || focus.wrappedValue == .password)
            .disabled(model.isLoading)

            if let notice = model.notice {
                EntryNotice(notice: notice)
            }

            EntryButtonPair {
                EntryButton(title: String(localized: "Sign In", bundle: AppState.currentBundle),
                            systemImage: "arrow.forward", isProminent: true, isBusy: model.isLoading, action: signIn)
                    .disabled(model.isLoading)

                if model.offersQuickConnect {
                    EntryButton(title: String(localized: "Quick Connect", bundle: AppState.currentBundle),
                                systemImage: "bolt.fill", isProminent: false) {
                        focus.wrappedValue = nil
                        Task { await model.startQuickConnect(appState: appState) }
                    }
                    .disabled(model.isLoading)
                }
            }
        }
    }

    private func signIn() {
        guard !model.username.isEmpty else { focus.wrappedValue = .username; return }
        focus.wrappedValue = nil
        Task { await model.signIn(appState: appState) }
    }
}

private struct SignInRow<Field: View>: View {
    let systemImage: String
    @ViewBuilder let field: Field

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: systemImage)
                .foregroundStyle(.white.opacity(0.6))
                .frame(width: 36, alignment: .leading)
                .accessibilityHidden(true)
            field
                .frame(minHeight: 50)
        }
        .padding(.leading, 16)
        .padding(.trailing, 14)
    }
}

// MARK: - Quick Connect

struct QuickConnectForm: View {
    let code: String
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                ForEach(Array(code.enumerated()), id: \.offset) { _, digit in
                    Text(verbatim: String(digit))
                        .scaledFont(28, weight: .bold, design: .rounded, upTo: 34)
                        .frame(maxWidth: 48, minHeight: 54)
                        .background(.black.opacity(0.36), in: .rect(cornerRadius: 14))
                }
            }
            .padding(.top, 6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "Quick Connect", bundle: AppState.currentBundle))
            // Read out one by one, not as a number.
            .accessibilityValue(Text(verbatim: code.map(String.init).joined(separator: " ")))

            Text(String(localized: "Enter this code in your Jellyfin dashboard to sign in.", bundle: AppState.currentBundle))
                .scaledFont(15, upTo: 24)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white.opacity(0.7))
                Text(String(localized: "Waiting for approval\u{2026}", bundle: AppState.currentBundle))
                    .scaledFont(15, upTo: 24)
                    .foregroundStyle(.white.opacity(0.6))
            }

            EntryButton(title: String(localized: "Cancel", bundle: AppState.currentBundle),
                        systemImage: nil, isProminent: false, action: cancel)
                .environment(\.isEntryButtonFullWidth, true)
        }
    }
}

// MARK: - Pieces

/// What went wrong, between the fields and the buttons.
struct EntryNotice: View {
    let notice: SignInModel.Notice

    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: isError ? "exclamationmark.circle.fill" : "wifi.exclamationmark")
                    .foregroundStyle(isError ? JGColor.brandText : .white.opacity(0.6))
                    .accessibilityHidden(true)
                Text(message)
                    .foregroundStyle(.white.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .scaledFont(15, upTo: 26)

            if notice == .localNetworkNotAllowed, let settings = URL(string: UIApplication.openSettingsURLString) {
                Button(String(localized: "Settings", bundle: AppState.currentBundle)) { openURL(settings) }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(JGColor.brandText)
                    .frame(minHeight: 44)
                    .padding(.leading, 26)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .transition(.opacity)
        .onAppear { AccessibilityNotification.Announcement(message).post() }
    }

    private var isError: Bool {
        if case .error = notice { true } else { false }
    }

    private var message: String {
        switch notice {
        case .error(let message): message
        case .noServerFound:
            String(localized: "No server found. Is this device on the same network as the server? You can also enter the address.", bundle: AppState.currentBundle)
        case .localNetworkNotAllowed:
            String(localized: "JellyGo isn't allowed to look for devices on your network. You can change this in Settings.", bundle: AppState.currentBundle)
        }
    }
}

private extension EnvironmentValues {
    @Entry var isEntryButtonFullWidth = false
}

/// White for the next step, grey for the other one.
struct EntryButton: View {
    let title: String
    let systemImage: String?
    let isProminent: Bool
    var isBusy = false
    let action: () -> Void

    @Environment(\.isEntryButtonFullWidth) private var isFullWidth

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(isProminent ? .black : .white)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .scaledFont(16, weight: .semibold, upTo: 24)
                }
                Text(title)
                    .scaledFont(17, weight: .semibold, upTo: 26)
                    .lineLimit(1)
            }
            .padding(.horizontal, 18)
            .frame(minWidth: 120, maxWidth: isProminent || isFullWidth ? .infinity : nil, minHeight: 48)
        }
        .buttonStyle(EntryButtonStyle(isProminent: isProminent))
    }
}

private struct EntryButtonStyle: ButtonStyle {
    let isProminent: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isProminent ? .black : .white)
            .background(isProminent ? .white : .white.opacity(0.12), in: .capsule)
            .contentShape(.capsule)
            .opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// Two buttons side by side; below each other when their words do not fit.
struct EntryButtonPair<Buttons: View>: View {
    @ViewBuilder let buttons: Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { buttons }
            VStack(spacing: 10) { buttons }
                .environment(\.isEntryButtonFullWidth, true)
        }
    }
}

private struct EntryFields: ViewModifier {
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .scaledFont(17, upTo: 28)
            .foregroundStyle(.white)
            .tint(JGColor.brandText)
            .background(.black.opacity(0.36), in: .rect(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22)
                    .strokeBorder(.white.opacity(isFocused ? 0.42 : 0), lineWidth: 1.5)
            }
            .animation(.easeOut(duration: 0.15), value: isFocused)
    }
}

private extension View {
    func entryFields(isFocused: Bool) -> some View { modifier(EntryFields(isFocused: isFocused)) }
}
