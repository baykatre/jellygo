import SwiftUI

extension View {
    /// Asks before signing out, and says what else goes with it: the person's other addresses, and who comes next.
    func signOutAlert(isPresented: Binding<Bool>, signOut: @escaping (_ onlyThisAddress: Bool) -> Void) -> some View {
        modifier(SignOutAlert(isPresented: isPresented, signOut: signOut))
    }
}

private struct SignOutAlert: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Binding var isPresented: Bool
    let signOut: (_ onlyThisAddress: Bool) -> Void

    private func loc(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: AppState.currentBundle)
    }

    private var message: String {
        let accounts = appState.currentAccounts
        var parts = [String(format: loc("Sign out of %@?"), appState.username)]
        if accounts.count > 1 {
            // The same host twice (http and https, two ports) is told apart by the whole address.
            let isClear = Set(accounts.map(\.displayLabel)).count == accounts.count
            parts[0] += " " + loc("All its saved addresses are removed from this device:")
            for account in accounts {
                parts[0] += "\n• " + (isClear ? account.displayLabel : account.serverURL)
                if account.id == appState.currentAccountId { parts[0] += " (\(loc("Active")))" }
            }
        }
        if let next = appState.nextPerson {
            parts.append(String(format: loc("You will continue as %@."), next.username))
        }
        return parts.joined(separator: "\n\n")
    }

    func body(content: Content) -> some View {
        content.alert(loc("Sign Out"), isPresented: $isPresented) {
            Button(loc("Sign Out"), role: .destructive) { signOut(false) }
            if appState.currentAccounts.count > 1 {
                Button(loc("Remove Only This Address")) { signOut(true) }
            }
            Button(loc("Cancel"), role: .cancel) {}
        } message: {
            Text(message)
        }
    }
}
