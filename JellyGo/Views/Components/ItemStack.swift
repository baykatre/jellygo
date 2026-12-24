import Combine
import SwiftUI

/// The pages of one navigation stack. Everything opens through it by value: a page pushed with
/// `isPresented` or `item` stays above whatever the path gets later, so the next title opened from it
/// landed underneath, and the old page came up again and started playing.
@MainActor
final class StackNavigator: ObservableObject {
    @Published var path = NavigationPath()

    func open(_ page: some Hashable, animated: Bool = true) {
        var transaction = Transaction()
        transaction.disablesAnimations = !animated
        withTransaction(transaction) { path.append(page) }
    }

    /// Back to the first page, unseen unless `animated`.
    func closeAll(animated: Bool = false) {
        var transaction = Transaction()
        transaction.disablesAnimations = !animated
        withTransaction(transaction) { path = NavigationPath() }
    }

    /// Opens an item's page out of the card registered as `zoomSource(sourceId)`.
    func open(_ page: some Hashable, itemId: String, from sourceId: String) {
        ZoomContext.announce(itemId: itemId, sourceId: sourceId)
        open(page)
    }
}

extension EnvironmentValues {
    /// The stack a page is in, for what is not a link on the page itself (a title picked in a sheet).
    @Entry var navigator: StackNavigator? = nil
}

/// A navigation stack that owns its pages (see `StackNavigator`).
struct ItemStack<Content: View>: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var navigator = StackNavigator()
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack(path: $navigator.path) { content }
            .environment(\.navigator, navigator)
            // What someone had open does not stay for the next person.
            .onChange(of: appState.userId) { navigator.closeAll() }
    }
}

/// Opens a title's page and starts it.
struct AutoPlay: Hashable {
    let item: JellyfinItem
    var fromStart = false
}
