import SwiftUI

/// Modal PIN re-prompt used to gate destructive or mutating admin actions
/// (e.g. saving an edit) even after the dashboard has already been
/// unlocked. Shares `PINPadView` with `AdminPINView` so muscle memory
/// carries over, but reports its result through callbacks rather than
/// mutating the global app mode.
///
/// It is presented from admin screens, so it always uses the light Classic
/// look whatever kiosk theme is selected. The pad sizes its keys to the
/// sheet and goes side by side in a wide sheet, so nothing clips in
/// landscape.
struct PINConfirmationView: View {
    var title: String = "Confirm with PIN"
    var subtitle: String = "Enter the admin PIN to apply changes."
    var onSuccess: () -> Void
    var onCancel: () -> Void

    var body: some View {
        ZStack {
            KioskBackground()

            PINPadView(
                title: title,
                subtitle: subtitle,
                onSuccess: onSuccess,
                onCancel: onCancel
            )
        }
        .environment(\.kioskTheme, .classic)
    }
}
