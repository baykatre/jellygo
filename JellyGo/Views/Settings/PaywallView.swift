import StoreKit
import SwiftUI

/// JellyGo Pro in the entry screen's form: the logo and what Pro adds, and one card at the bottom with
/// the price. The card also says that the family's approval is awaited and that Pro was bought.
struct PaywallView: View {
    private enum Stage { case offer, waiting, owned }

    @ObservedObject private var store = StoreManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.purchase) private var purchase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isRedeeming = false
    /// Nobody reports a refusal: who comes back to this page can ask once more.
    @State private var canAskAgain = false
    @State private var pageHeight: CGFloat = 0
    @State private var scroll = ScrollPosition(edge: .top)

    private var stage: Stage { store.isPro ? .owned : store.isAwaitingApproval ? .waiting : .offer }

    /// With very large text the card would cover the page: only its button stays in place then.
    private var isCardShort: Bool { horizontalSizeClass != .regular && dynamicTypeSize.isAccessibilitySize }

    /// A small phone: everything moves closer together, so that the three features still fit.
    private var isTight: Bool { pageHeight > 0 && pageHeight < 480 }

    private func loc(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: AppState.currentBundle)
    }

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                VStack(spacing: 32) {
                    words
                    card
                }
                .padding(.top, 52)
                .padding(.bottom, 16)
                .overlay(alignment: .topTrailing) { closeButton }
                .fittedSheet()
            } else {
                phonePage
            }
        }
        .foregroundStyle(.white)
        .animation(.smooth(duration: 0.35), value: stage)
        .animation(.smooth(duration: 0.3), value: store.purchaseError)
        .animation(.smooth(duration: 0.3), value: store.productLoadFailed)
        .offerCodeRedemption(isPresented: $isRedeeming) { _ in
            // Only how the sheet went: the purchase itself comes to the store's listener.
            Task { await store.refreshEntitlement() }
        }
        .task {
            canAskAgain = store.isAwaitingApproval
            store.clearError()
            await store.loadProductIfNeeded()
        }
        .onChange(of: stage) { _, stage in
            switch stage {
            case .offer: break
            case .waiting: AccessibilityNotification.Announcement(loc("Waiting for approval…")).post()
            case .owned: AccessibilityNotification.Announcement(loc("Pro is on")).post()
            }
        }
    }

    // MARK: Page

    private var phonePage: some View {
        ScrollView {
            VStack(spacing: 32) {
                words
                if isCardShort { cardWords.padding(.horizontal, 16) }
            }
            .padding(.top, isTight ? 24 : 52)
            .padding(.bottom, isTight ? 16 : 24)
            // In the middle of what the card leaves free.
            .frame(maxWidth: .infinity, minHeight: pageHeight)
        }
        .scrollPosition($scroll)
        .scrollBounceBehavior(.basedOnSize)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .onChange(of: problem) { if problem != nil { showNews(at: .bottom) } }
        .onChange(of: stage) { showNews(at: stage == .waiting ? .bottom : .top) }
        // Already without the card and the safe area.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        .safeAreaBar(edge: .bottom, spacing: 0) { card }
        .overlay(alignment: .topTrailing) { closeButton }
        .presentationBackground(JGColor.canvas)
    }

    /// With very large text what just happened stands outside the screen.
    private func showNews(at edge: Edge) {
        guard isCardShort else { return }
        withAnimation { scroll.scrollTo(edge: edge) }
    }

    @ViewBuilder
    private var closeButton: some View {
        if stage != .owned {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(loc("Cancel"))
            .padding(16)
        }
    }

    private var words: some View {
        VStack(spacing: isTight ? 22 : 32) {
            VStack(spacing: 6) {
                LogoMark(size: isTight ? 64 : 92)
                    .background { LogoGlow(scale: 0.82) }
                    .padding(.bottom, isTight ? 12 : 24)
                Text(stage == .owned ? loc("Pro is on") : loc("JellyGo Pro"))
                    .scaledFont(28, weight: .bold, upTo: 40)
                    .accessibilityAddTraits(.isHeader)
                Text(stage == .owned ? loc("Thank you.\nThis is where you find what it adds:")
                                     : loc("Browsing and watching are free.\nPro adds:"))
                    .scaledFont(15, upTo: 26)
                    .foregroundStyle(.white.opacity(0.8))
            }
            .multilineTextAlignment(.center)

            VStack(alignment: .leading, spacing: isTight ? 14 : 18) {
                feature("arrow.down", loc("Offline Downloads"),
                        stage == .owned ? loc("The download button on movie and episode pages")
                                        : loc("Watch movies and shows without internet."))
                feature("person.2.fill", loc("Multiple Servers & Accounts"),
                        stage == .owned ? loc("Add Account in the profile menu")
                                        : loc("Add as many servers and users as you like."))
                feature("tv.fill", loc("Live TV"),
                        stage == .owned ? loc("Settings") + " › " + loc("Live TV")
                                        : loc("Your server's channels and your own playlists."))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 28)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .background(.white.opacity(0.1), in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).scaledFont(17, weight: .semibold, upTo: 30)
                Text(detail).scaledFont(15, upTo: 28).foregroundStyle(.white.opacity(0.7))
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Card

    private var card: some View {
        VStack(spacing: 10) {
            if !isCardShort { cardWords }
            switch stage {
            case .offer:
                if store.product == nil, !store.isLoadingProduct {
                    EntryButton(title: loc("Retry"), systemImage: nil, isProminent: true) {
                        Task { await store.loadProductIfNeeded() }
                    }
                } else {
                    buyButton
                }
                if !isCardShort { links }
            case .waiting:
                EntryButton(title: loc("Done"), systemImage: nil, isProminent: false) { dismiss() }
                    .environment(\.isEntryButtonFullWidth, true)
                if canAskAgain { link("Ask Again") { buy() } }
            case .owned:
                EntryButton(title: loc("Done"), systemImage: nil, isProminent: true) { dismiss() }
            }
        }
        .padding(11)
        .glassEffect(.regular, in: .rect(cornerRadius: 34))
        .padding(.horizontal, 16)
        .padding(.bottom, horizontalSizeClass == .regular ? 0 : 8)
    }

    private var problem: String? {
        store.purchaseError ?? (store.productLoadFailed ? loc("Couldn't load pricing from the App Store.") : nil)
    }

    /// What the card says, without its buttons.
    @ViewBuilder
    private var cardWords: some View {
        switch stage {
        case .offer:
            VStack(spacing: 10) {
                if let problem { notice(problem) }
                price
                if isCardShort { links }
            }
        case .waiting:
            message("clock", .white, loc("Waiting for approval…"),
                    loc("Pro turns on by itself once it is approved. You can close this page."))
        case .owned:
            message("checkmark.circle.fill", JGColor.success, loc("Purchased"),
                    loc("Also unlocked on your other iPhones and iPads with the same Apple Account."))
        }
    }

    private var price: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(loc("One-time payment")).scaledFont(17, weight: .semibold, upTo: 28)
                Text(loc("No subscription")).scaledFont(15, upTo: 26).foregroundStyle(.white.opacity(0.7))
            }
            Spacer(minLength: 0)
            if let price = store.displayPrice {
                Text(price)
                    .scaledFont(22, weight: .bold, upTo: 32)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .frame(minHeight: 60)
        .background(.black.opacity(0.36), in: .rect(cornerRadius: 22))
        .accessibilityElement(children: .combine)
    }

    private var buyButton: some View {
        // With very large text the price box is further down the page: the button says it then.
        let title = [loc("Buy"), isCardShort ? store.displayPrice : nil].compactMap(\.self).joined(separator: " · ")
        return EntryButton(title: title, systemImage: nil, isProminent: true,
                           isBusy: store.activity == .buying || store.isLoadingProduct, action: buy)
            .accessibilityLabel([loc("Buy"), store.displayPrice, loc("One-time payment")].compactMap(\.self).joined(separator: ", "))
    }

    private func buy() {
        Task { await store.purchase { try await purchase($0) } }
    }

    private var links: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { restoreLink; redeemLink }
            VStack(spacing: 0) { restoreLink; redeemLink }
        }
    }

    private var restoreLink: some View {
        link("Restore") { Task { await store.restore() } }
            .opacity(store.activity == .restoring ? 0 : 1)
            .overlay { if store.activity == .restoring { ProgressView().controlSize(.small).tint(.white) } }
    }

    private var redeemLink: some View {
        link("Redeem Code") { isRedeeming = true }
    }

    private func link(_ title: String.LocalizationValue, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(loc(title))
                .scaledFont(15, weight: .medium, upTo: 26)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.8))
    }

    /// As the notice on the entry screen's card.
    private func notice(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(JGColor.brandText)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(.white.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
        }
        .scaledFont(15, upTo: 26)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .transition(.opacity)
        .onChange(of: text, initial: true) { AccessibilityNotification.Announcement(text).post() }
    }

    private func message(_ symbol: String, _ color: Color, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Image(systemName: symbol)
                .scaledFont(20, weight: .semibold, upTo: 32)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).scaledFont(17, weight: .semibold, upTo: 28)
                Text(detail)
                    .scaledFont(15, upTo: 26)
                    .foregroundStyle(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black.opacity(0.36), in: .rect(cornerRadius: 22))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Presenting

extension EnvironmentValues {
    /// Whether the app's window is wide. Inside a sheet on iPad the size class says "compact".
    @Entry var isWindowWide = false
}

extension View {
    /// The purchase page over this one when something asks for Pro. For the page at the front: under
    /// another sheet, `isBlocked`, it could not come up.
    func paywallSheet(isBlocked: Bool = false) -> some View { modifier(PaywallSheet(isBlocked: isBlocked)) }
}

private struct PaywallSheet: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Environment(\.isWindowWide) private var isWindowWide
    let isBlocked: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { appState.showPaywall && !isBlocked },
                                           set: { appState.showPaywall = $0 }),
                      onDismiss: appState.paywallClosed) {
            PaywallView()
                .environment(\.horizontalSizeClass, isWindowWide ? .regular : .compact)
        }
    }
}
