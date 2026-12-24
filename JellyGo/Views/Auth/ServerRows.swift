import SwiftUI

struct SavedServer: Identifiable, Equatable {
    let name: String
    let url: String
    var id: String { url }
}

/// The servers signed in to before, and those that answered the scan.
struct ServerSections: View {
    let model: SignInModel
    let saved: [SavedServer]
    var tileWidth: CGFloat = 64

    @State private var chosenURL: String?

    var body: some View {
        let found = model.scanner.servers.filter { server in !saved.contains { $0.url == server.url } }
        VStack(alignment: .leading, spacing: 28) {
            if !saved.isEmpty {
                ServerSection(title: String(localized: "Saved Servers", bundle: AppState.currentBundle)) {
                    ForEach(saved) { server in
                        ServerRow(name: server.name, url: server.url, tileWidth: tileWidth,
                                  isReachable: model.reachableURLs.contains(server.url)
                                      || model.scanner.servers.contains { $0.url == server.url },
                                  isConnecting: model.isLoading && chosenURL == server.url) { connect(to: server.url) }
                    }
                }
            }
            if !found.isEmpty {
                ServerSection(title: String(localized: "Found on Network", bundle: AppState.currentBundle)) {
                    ForEach(found) { server in
                        ServerRow(name: server.name, url: server.url, tileWidth: tileWidth, isReachable: true,
                                  isConnecting: model.isLoading && chosenURL == server.url) { connect(to: server.url) }
                    }
                }
            }
        }
        .disabled(model.isLoading)
    }

    private func connect(to url: String) {
        chosenURL = url
        Task { await model.connect(to: url) }
    }
}

private struct ServerSection<Rows: View>: View {
    let title: String
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .scaledFont(20, weight: .bold, upTo: 32)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 14) { rows }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }
}

private struct ServerRow: View {
    let name: String
    let url: String
    let tileWidth: CGFloat
    let isReachable: Bool
    let isConnecting: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 13) {
                ServerTile(url: url, width: tileWidth, isReachable: isReachable)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name)
                        .scaledFont(17, weight: .semibold, upTo: 28)
                        .foregroundStyle(.white)
                    Text(url)
                        .scaledFont(15, upTo: 24)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if isConnecting {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

/// A server in the shape of a poster: three units of a rack, the first with a light that is green
/// when the server answers.
struct ServerTile: View {
    let url: String
    let width: CGFloat
    var isReachable = true

    private static let tints: [(red: Double, green: Double, blue: Double)] = [(92, 54, 76), (104, 72, 56), (100, 50, 58)]

    var body: some View {
        // The same server keeps its colour.
        let tint = Self.tints[url.utf8.reduce(0) { $0 + Int($1) } % Self.tints.count]
        let unit = width / 64
        VStack(spacing: 3.2 * unit) {
            ForEach(0..<3) { index in
                RackUnit(unit: unit, isLit: isReachable && index == 0)
            }
        }
        .frame(width: width, height: width * 1.5)
        .background(LinearGradient(colors: [
            Color(red: tint.red / 255, green: tint.green / 255, blue: tint.blue / 255),
            Color(red: (tint.red * 0.42 + 5) / 255, green: (tint.green * 0.42 + 5) / 255, blue: (tint.blue * 0.42 + 5) / 255),
        ], startPoint: .topLeading, endPoint: UnitPoint(x: 0.35, y: 1)))
        .clipShape(.rect(cornerRadius: cornerRadius))
        .overlay { RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(.white.opacity(0.10), lineWidth: 1) }
        .accessibilityHidden(true)
    }

    private var cornerRadius: CGFloat { width < 100 ? 7 : 12 }
}

private struct RackUnit: View {
    let unit: CGFloat
    let isLit: Bool

    var body: some View {
        HStack(spacing: 0) {
            Capsule()
                .fill(.white.opacity(0.62))
                .frame(width: 14.7 * unit, height: 1.7 * unit)
            Spacer(minLength: 0)
            Circle()
                .fill(isLit ? JGColor.success : .white.opacity(0.34))
                .frame(width: 3.8 * unit, height: 3.8 * unit)
                .background {
                    if isLit {
                        SoftLight(color: JGColor.success, strength: 0.75, radii: CGSize(width: 4 * unit, height: 4 * unit))
                    }
                }
        }
        .padding(.horizontal, 5.1 * unit)
        .frame(width: 40 * unit, height: 16.4 * unit)
        .background(LinearGradient(colors: [.white.opacity(0.26), .white.opacity(0.12)], startPoint: .top, endPoint: .bottom),
                    in: .rect(cornerRadius: 4.6 * unit))
        .overlay { RoundedRectangle(cornerRadius: 4.6 * unit).strokeBorder(.white.opacity(0.20), lineWidth: 0.7) }
    }
}
