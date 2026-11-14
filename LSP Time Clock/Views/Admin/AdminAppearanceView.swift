import SwiftUI

/// Admin › Appearance: per-device look-and-feel settings for the kiosk
/// (welcome theme, welcome-screen behaviour).
///
/// Registered in `AdminSection.appearance` / `AdminDashboardView.detail`.
/// Changes are stored in `UserDefaults` by `KioskSettings` and take effect
/// immediately: the next kiosk screen (Lock › welcome) wears the new look.
struct AdminAppearanceView: View {
    @Environment(KioskSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        ScrollView {
            VStack(spacing: 20) {
                DashboardCard("Welcome theme") {
                    Text("The look of the staff-facing screens on this iPad: welcome, scan, verification, registration and the PIN pad. Admin screens are not affected.")
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 16) {
                        ForEach(KioskThemeID.allCases) { id in
                            themeOption(id)
                        }
                    }
                }

                DashboardCard("Welcome screen") {
                    Toggle(isOn: $settings.acceptsWelcomeBadgeTaps) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Accept badge taps on the welcome screen")
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                                .foregroundStyle(Theme.text)
                            Text("Staff can tap their badge without pressing Clock In / Out first. The button always works too.")
                                .font(.system(size: 13, weight: .medium, design: .rounded))
                                .foregroundStyle(Theme.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(Theme.goldInk)
                }
            }
            .padding(24)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .navigationTitle("Appearance")
    }

    private func themeOption(_ id: KioskThemeID) -> some View {
        let isSelected = settings.themeID == id
        let theme = id.theme
        return Button {
            Feedback.tap()
            settings.themeID = id
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                swatch(theme)
                    .frame(height: 120)
                HStack(spacing: 8) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(isSelected ? Theme.goldInk : Theme.textFaint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(id.displayName)
                            .font(.system(size: 16, weight: .heavy, design: .rounded))
                            .foregroundStyle(Theme.text)
                        Text(id == .muralPark ? "Green and cream, Public Sans" : "Cream and gold, the original look")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(Theme.textMuted)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Theme.surfaceSubtle)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(isSelected ? Theme.goldInk : Theme.surfaceStroke, lineWidth: isSelected ? 2.5 : 1)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(id.displayName) theme")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    /// A miniature welcome screen drawn with the theme's own tokens.
    private func swatch(_ theme: KioskTheme) -> some View {
        let p = theme.palette
        return ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(p.background)
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Image(theme.assets.logoImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 28, height: 28)
                    Text(theme.assets.heroHeadline ?? "9:41:00 AM")
                        .font(theme.type.display(20))
                        .tracking(theme.type.displayTracking(20))
                        .foregroundStyle(p.text)
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(p.primaryFill)
                    .frame(width: 76, height: 26)
                    .overlay(
                        Text("CLOCK IN")
                            .font(theme.type.button(10))
                            .foregroundStyle(p.primaryText)
                    )
            }
            .padding(12)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.surfaceStroke, lineWidth: 1)
        )
        .accessibilityHidden(true)
    }
}
