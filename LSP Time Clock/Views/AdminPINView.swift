import SwiftUI

/// Admin PIN pad reached by triple-tapping the logo on the welcome screen.
/// Wears the kiosk theme (it is still a lobby-facing screen); the keypad,
/// dots and wrong-PIN shake are the shared `PINPadView`.
struct AdminPINView: View {
    @Environment(AppCoordinator.self) private var coordinator

    var body: some View {
        ZStack {
            KioskBackground()

            PINPadView(
                title: "Admin access",
                subtitle: "Enter the admin PIN",
                onActivity: { coordinator.userActivity() },
                onSuccess: { coordinator.go(to: .admin) },
                onCancel: { coordinator.goHome() }
            )
        }
        .contentShape(Rectangle())
        .onTapGesture { coordinator.userActivity() }
    }
}
