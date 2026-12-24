import Combine
import StoreKit
import SwiftUI

/// Manages JellyGo Pro lifetime IAP via StoreKit 2.
/// Single non-consumable product. No subscriptions, no tiers.
@MainActor
final class StoreManager: ObservableObject {
    static let shared = StoreManager()

    static let lifetimeProductID = "com.baykatre.JellyGo.pro.lifetime"
    private static let proKey = "jellygo.isPro"

    #if DEBUG
    /// Debug builds are Pro by default so the paywall doesn't block development. The scheme launch
    /// argument `-jellygo.debugShowPaywall YES` makes them honour the real entitlement.
    static let debugShowPaywall = UserDefaults.standard.bool(forKey: "jellygo.debugShowPaywall")
    #endif

    enum Activity { case buying, restoring }

    @Published private(set) var product: Product?
    @Published private(set) var isPro: Bool
    @Published private(set) var activity: Activity?
    @Published private(set) var isLoadingProduct = false
    /// True once a load attempt has finished without producing a product: the paywall then offers a retry.
    @Published private(set) var productLoadFailed = false
    @Published private(set) var purchaseError: String?
    /// Ask to Buy: nobody reports a refusal, so this lasts until the app is closed.
    @Published private(set) var isAwaitingApproval = false

    private var transactionListener: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    /// Goes up with every answer, so a slower, older check cannot undo a newer one.
    private var answers = 0

    private init() {
        #if DEBUG
        isPro = !Self.debugShowPaywall
        #else
        isPro = UserDefaults.standard.bool(forKey: Self.proKey)
        #endif
        transactionListener = Task { [weak self] in
            for await result in StoreKit.Transaction.updates { _ = await self?.deliver(result) }
        }
        Task { await refreshEntitlement() }
        Task { await loadProductIfNeeded() }
    }

    private func text(_ key: String) -> String {
        AppState.currentBundle.localizedString(forKey: key, value: nil, table: nil)
    }

    // MARK: - Product

    /// Joins an attempt that is under way instead of starting a second one. Also backs Retry.
    func loadProductIfNeeded() async {
        guard product == nil else { return }
        let task = loadTask ?? Task { await loadProduct() }
        loadTask = task
        await task.value
        if loadTask == task { loadTask = nil }
    }

    /// StoreKit can answer with nothing while the App Store account or the network is still settling,
    /// so one attempt is not enough.
    private func loadProduct() async {
        isLoadingProduct = true
        productLoadFailed = false
        defer { isLoadingProduct = false }
        for attempt in 1...3 {
            do {
                if let found = try await Product.products(for: [Self.lifetimeProductID]).first {
                    product = found
                    return
                }
                print("[StoreManager] Attempt \(attempt): no product returned for \(Self.lifetimeProductID)")
            } catch {
                print("[StoreManager] Attempt \(attempt) failed: \(error)")
            }
            if attempt < 3 { try? await Task.sleep(for: .seconds(attempt)) }
        }
        productLoadFailed = true
    }

    /// Real price from StoreKit, or nil when the product hasn't loaded. Never a price from the code:
    /// one that is not charged is exactly what App Review flags.
    var displayPrice: String? { product?.displayPrice }

    // MARK: - Purchase

    /// `buy` is the page's `PurchaseAction`, which knows the window to confirm in.
    func purchase(_ buy: (Product) async throws -> Product.PurchaseResult) async {
        guard activity == nil, let product else { return }
        activity = .buying
        purchaseError = nil
        defer { activity = nil }
        do {
            switch try await buy(product) {
            case .success(let result):
                isAwaitingApproval = false
                if await !deliver(result) {
                    purchaseError = text("The purchase couldn't be verified. Tap Restore to try again.")
                }
            case .pending:
                isAwaitingApproval = true
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch StoreKitError.userCancelled {
        } catch {
            purchaseError = message(for: error)
        }
    }

    /// StoreKit's own words are in the phone's language, not the app's, and mostly say only that
    /// something failed. Those about the purchase itself name a reason.
    private func message(for error: Error) -> String {
        if case StoreKitError.networkError = error {
            return text("Couldn't reach the App Store. Check your connection and try again.")
        }
        if let error = error as? Product.PurchaseError { return error.localizedDescription }
        return text("The purchase couldn't be completed. Try again.")
    }

    /// What an earlier visit to the paywall left behind says nothing about this one.
    func clearError() { purchaseError = nil }

    // MARK: - Restore

    func restore() async {
        guard activity == nil else { return }
        activity = .restoring
        purchaseError = nil
        defer { activity = nil }

        await refreshEntitlement()   // usually enough, and asks for no password
        guard !isPro else { return }
        var failure: Error?
        do { try await AppStore.sync() } catch StoreKitError.userCancelled { return } catch { failure = error }
        await refreshEntitlement()   // also after an error: the purchase may have arrived all the same
        for await result in StoreKit.Transaction.unfinished where !isPro { _ = await deliver(result) }
        guard !isPro else { return }
        if case StoreKitError.networkError? = failure {
            purchaseError = text("Couldn't reach the App Store. Check your connection and try again.")
        } else {
            purchaseError = text("No JellyGo Pro purchase was found for this Apple Account.")
        }
    }

    // MARK: - Entitlement

    /// The signed transaction is the proof. It unlocks Pro by itself and is finished only afterwards:
    /// `currentEntitlements` reads the system's own copy, which can still be empty right after the payment.
    /// False: not verified. It stays unfinished, so StoreKit hands it over again at the next launch.
    private func deliver(_ result: VerificationResult<StoreKit.Transaction>) async -> Bool {
        guard case .verified(let transaction) = result else { return false }
        guard transaction.productID == Self.lifetimeProductID else { return true }
        if transaction.revocationDate == nil {
            setPro(true)
        } else {
            // Refunded, unless it was bought again since.
            let before = answers
            let isBoughtAgain = await ownsLifetime(besides: transaction.id)
            if before == answers { setPro(isBoughtAgain) }
        }
        await transaction.finish()
        return true
    }

    /// Finding nothing does not mean "not bought": the list is also empty while StoreKit is behind or
    /// signed out. Pro goes away only when the App Store says that the purchase was taken back.
    func refreshEntitlement() async {
        let before = answers
        let isOwned = await ownsLifetime()
        guard !isOwned else {
            if before == answers { setPro(true) }
            return
        }
        guard case .verified(let latest)? = await StoreKit.Transaction.latest(for: Self.lifetimeProductID),
              before == answers else { return }
        setPro(latest.revocationDate == nil)
    }

    private func ownsLifetime(besides refunded: UInt64? = nil) async -> Bool {
        for await result in StoreKit.Transaction.currentEntitlements(for: Self.lifetimeProductID) {
            if case .verified(let transaction) = result, transaction.revocationDate == nil,
               transaction.id != refunded { return true }
        }
        return false
    }

    private func setPro(_ isEntitled: Bool) {
        answers += 1
        #if DEBUG
        // Not saved: a Release build installed over this one must not inherit it.
        let isEntitled = Self.debugShowPaywall ? isEntitled : true
        #else
        UserDefaults.standard.set(isEntitled, forKey: Self.proKey)
        #endif
        if isEntitled { isAwaitingApproval = false; purchaseError = nil }
        isPro = isEntitled
        AppState.shared?.isPro = isEntitled
    }
}
