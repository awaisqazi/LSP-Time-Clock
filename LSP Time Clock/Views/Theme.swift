import SwiftUI

/// Admin (light) palette. `nonisolated` so the kiosk theme values, which
/// are built outside the main actor, can reuse these exact colours.
nonisolated enum Theme {
    // Brand palette (from latinasweatproject.com)
    static let gold  = Color(red: 1.000, green: 0.741, blue: 0.349)   // #ffbd59
    static let tan   = Color(red: 0.710, green: 0.631, blue: 0.553)   // #b5a18d
    static let cream = Color(red: 0.953, green: 0.933, blue: 0.918)   // #f3eeea

    /// Gold-toned ink for TEXT and small icons on light surfaces (#8a5700,
    /// the website's `brand-ink`). `gold` itself is ~1.7:1 on white and must
    /// only be used for fills, never for text.
    static let goldInk = Color(red: 0.541, green: 0.341, blue: 0.000)

    // Semantic aliases
    static let accent      = gold
    static let accentSoft  = tan

    // Text colors (warm dark for high contrast on cream)
    static let text        = Color(red: 0.157, green: 0.125, blue: 0.102) // #28201A
    static let textMuted   = Color(red: 0.302, green: 0.255, blue: 0.212) // #4D4136
    static let textFaint   = Color(red: 0.510, green: 0.439, blue: 0.369) // #82705E

    // Surfaces
    static let surface       = Color.white
    static let surfaceSubtle = Color(red: 0.98, green: 0.965, blue: 0.950)
    static let surfaceStroke = Color(red: 0.863, green: 0.820, blue: 0.780)

    // Gradients
    static let brandGradient = LinearGradient(
        colors: [gold, tan],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let backgroundGradient = LinearGradient(
        colors: [
            Color(red: 0.970, green: 0.955, blue: 0.940),
            cream,
            Color(red: 0.933, green: 0.898, blue: 0.870)
        ],
        startPoint: .top,
        endPoint: .bottom
    )

    // Status colors (warm-tinted for palette cohesion)
    static let success = Color(red: 0.262, green: 0.557, blue: 0.345) // warm green
    static let warning = gold
    static let danger  = Color(red: 0.780, green: 0.275, blue: 0.235) // warm red
}

struct StudioLogo: View {
    @Environment(\.kioskTheme) private var theme
    var size: CGFloat = 96
    var showsTitle: Bool = false

    var body: some View {
        VStack(spacing: 10) {
            Image(theme.assets.logoImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .accessibilityLabel("Latina Sweat Project")

            if showsTitle {
                Text("STAFF TIME CLOCK")
                    .font(theme.type.eyebrow(size * 0.12))
                    .tracking(theme.type.eyebrowTracking(size * 0.12))
                    .foregroundStyle(theme.palette.textMuted)
            }
        }
    }
}

/// Primary call to action. Reads the kiosk theme from the environment; the
/// default (`.classic`) is the original gold gradient, so admin screens are
/// unchanged. Disabled buttons get a real flat, low-emphasis look driven by
/// `isEnabled`, so call sites don't need to hand-roll `.opacity(...)`.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.kioskTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        let isCompact = hSizeClass == .compact
        let p = theme.palette
        return configuration.label
            .font(theme.type.button(isCompact ? 18 : 22))
            .foregroundStyle(isEnabled ? p.primaryText : p.primaryDisabledText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, isCompact ? 16 : 22)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(isEnabled ? p.primaryFill : p.primaryDisabledFill)
            )
            .shadow(color: isEnabled ? p.primaryShadow : .clear, radius: 18, y: 8)
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.kioskTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        let isCompact = hSizeClass == .compact
        let p = theme.palette
        return configuration.label
            .font(theme.type.body(isCompact ? 16 : 18, weight: .semibold))
            .foregroundStyle(isEnabled ? p.secondaryText : p.secondaryDisabledText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, isCompact ? 13 : 16)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(p.secondaryFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(p.secondaryStroke.opacity(isEnabled ? 1 : 0.5), lineWidth: 1.5)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct CardBackground: ViewModifier {
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.kioskTheme) private var theme

    func body(content: Content) -> some View {
        let pad: CGFloat = hSizeClass == .compact ? 20 : 28
        let p = theme.palette
        return content
            .padding(pad)
            .background(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(p.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .stroke(p.surfaceStroke, lineWidth: 1)
                    )
                    .shadow(color: p.cardShadow, radius: 20, y: 6)
            )
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
}
