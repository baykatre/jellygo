import SwiftUI

extension View {
    /// Put on the first page of a tab view that can take the place of another page (signing in, going
    /// offline and back). An upright iPad then works out the page's bar before the new tab bar has
    /// its width, finds no room next to it, and leaves the buttons in a row below until something
    /// lays the tabs out again. This does it as soon as the page is there.
    func settlesTabBar() -> some View {
        background { if AppDelegate.isPad { TabBarSettler().accessibilityHidden(true) } }
    }
}

private struct TabBarSettler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private var isSettled = false

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !isSettled, let tabs = tabBarController else { return }
            isSettled = true
            // The size of the page has to change for the bar to be worked out again.
            for inset in [1.0, 0.0] {
                tabs.additionalSafeAreaInsets.top = inset
                tabs.view.layoutIfNeeded()
            }
        }
    }
}
