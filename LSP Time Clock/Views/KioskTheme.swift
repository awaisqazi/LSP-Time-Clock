import SwiftUI
import Observation

// MARK: - Theme identity & per-device settings

/// The two looks the staff-facing ("kiosk") screens can wear. Admin screens
/// never read this; they keep the light `Theme` look.
enum KioskThemeID: String, CaseIterable, Identifiable, Sendable {
    /// Deep green ground, cream Public Sans type: the Mural Park opening look.
    case muralPark
    /// The original cream and gold look, kept as a fallback.
    case classic

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .muralPark: "Mural Park"
        case .classic: "Classic"
        }
    }

    var theme: KioskTheme {
        switch self {
        case .muralPark: .muralPark
        case .classic: .classic
        }
    }
}

/// Per-device kiosk preferences, persisted in `UserDefaults` and edited in
/// Admin › Appearance. Injected once at the app root with
/// `.environment(kioskSettings)`; read with `@Environment(KioskSettings.self)`.
@Observable
final class KioskSettings {
    static let themeKey = "kiosk.theme"
    static let welcomeBadgeTapsKey = "kiosk.welcomeBadgeTaps"

    @ObservationIgnored private let defaults: UserDefaults

    var themeID: KioskThemeID {
        didSet { defaults.set(themeID.rawValue, forKey: Self.themeKey) }
    }

    /// "Accept badge taps on the welcome screen". When on, the welcome
    /// screen listens to the reader directly; the Clock In / Out button stays
    /// as the fallback path either way.
    var acceptsWelcomeBadgeTaps: Bool {
        didSet { defaults.set(acceptsWelcomeBadgeTaps, forKey: Self.welcomeBadgeTapsKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.themeID = defaults.string(forKey: Self.themeKey).flatMap(KioskThemeID.init(rawValue:)) ?? .muralPark
        self.acceptsWelcomeBadgeTaps = defaults.object(forKey: Self.welcomeBadgeTapsKey) as? Bool ?? true
    }

    var theme: KioskTheme { themeID.theme }
}

// MARK: - Theme value

/// Everything a kiosk screen needs to draw itself: colours, type, and the
/// few brand assets that differ between looks. Screens read it with
/// `@Environment(\.kioskTheme)` and never switch on the theme themselves.
///
/// `ContentView` injects the selected theme for kiosk screens only; the
/// environment default is `.classic`, which is pixel-for-pixel today's look,
/// so admin screens and anything outside the kiosk tree are unaffected.
nonisolated struct KioskTheme: Sendable {
    var id: KioskThemeID
    var palette: KioskPalette
    var type: KioskTypography
    var assets: KioskAssets
    /// Status bar / system-control appearance for kiosk screens.
    var colorScheme: ColorScheme
}

nonisolated struct KioskAssets: Sendable {
    /// Logo artwork intended for this ground.
    var logoImage: String
    /// Optional static welcome photograph (asset name).
    var heroImage: String?
    /// Brand welcome copy. `nil` means the theme shows no hero copy.
    var heroEyebrow: String?
    var heroHeadline: String?
    var heroAccent: String?
    var heroTagline: String?
    var wordmark: String?
}

/// Colour tokens. Every pair used for text was chosen to meet WCAG 4.5:1
/// against the surface it is drawn on (see the notes on each theme).
nonisolated struct KioskPalette: Sendable {
    // Ground
    var background: AnyShapeStyle
    /// Solid colour matching the ground, for scrims that fade into it.
    var ground: Color

    // Text on the ground and on cards
    var text: Color
    var textMuted: Color
    var textFaint: Color
    /// Gold-toned text and small icons on this ground.
    var accentText: Color

    // Accent fills
    var accent: Color
    var onAccent: Color

    // Primary action
    var primaryFill: AnyShapeStyle
    var primaryText: Color
    var primaryShadow: Color
    var primaryDisabledFill: AnyShapeStyle
    var primaryDisabledText: Color

    // Secondary action
    var secondaryFill: Color
    var secondaryStroke: Color
    var secondaryText: Color
    var secondaryDisabledText: Color

    // Cards / surfaces
    var surface: Color
    var surfaceStroke: Color
    var cardShadow: Color

    // Choice chips (role, class count, yes/no)
    var chipFill: Color
    var chipText: Color
    var chipStroke: Color
    var chipSelectedFill: AnyShapeStyle
    var chipSelectedText: Color

    // Checkbox
    var checkOn: Color
    var checkOff: Color

    // PIN pad
    var keyFill: Color
    var keyStroke: Color
    var keyText: Color
    var pinDotFilled: AnyShapeStyle
    var pinDotEmpty: Color

    // Scan ring
    var ringStroke: Color
    var ringFill: AnyShapeStyle
    var ringGlyph: Color

    // Status
    var successText: Color
    var dangerText: Color
    var warningFill: Color
    var onWarning: Color

    // Toast
    var toastSuccessFill: Color
    var toastWarningFill: Color
    var toastErrorFill: Color
    var toastInfoFill: Color
    var toastSuccessText: Color
    var toastWarningText: Color
    var toastErrorText: Color
    var toastInfoText: Color
    /// Icon tint inside toasts (nil = same as the toast's text).
    var toastSuccessIcon: Color?
    var toastWarningIcon: Color?
    var toastErrorIcon: Color?
    var toastInfoIcon: Color?
}

/// Type tokens. Mural Park sets headlines in Public Sans Black with tight
/// tracking; Classic keeps today's SF Rounded. Body text stays SF in both.
nonisolated struct KioskTypography: Sendable {
    var usesBrandFace: Bool

    /// Big headline (welcome headline, scan heading, success title).
    func display(_ size: CGFloat) -> Font {
        usesBrandFace ? BrandFonts.font(size: size, weight: 900) : .system(size: size, weight: .black, design: .rounded)
    }

    /// Tracking that goes with `display`.
    func displayTracking(_ size: CGFloat) -> CGFloat {
        usesBrandFace ? -size * 0.025 : 0
    }

    /// Section titles, names, card titles.
    func title(_ size: CGFloat) -> Font {
        usesBrandFace ? BrandFonts.font(size: size, weight: 800) : .system(size: size, weight: .heavy, design: .rounded)
    }

    /// "Latina Sweat Project" wordmark.
    func wordmark(_ size: CGFloat) -> Font {
        usesBrandFace ? BrandFonts.font(size: size, weight: 700) : .system(size: size, weight: .bold, design: .rounded)
    }

    /// Small all-caps labels.
    func eyebrow(_ size: CGFloat) -> Font {
        usesBrandFace ? BrandFonts.font(size: size, weight: 800) : .system(size: size, weight: .heavy, design: .rounded)
    }

    func eyebrowTracking(_ size: CGFloat) -> CGFloat {
        usesBrandFace ? size * 0.14 : size * 0.2
    }

    /// Button labels.
    func button(_ size: CGFloat) -> Font {
        usesBrandFace ? BrandFonts.font(size: size, weight: 800) : .system(size: size, weight: .bold, design: .rounded)
    }

    /// Running text. SF in both themes (rounded in Classic, as today).
    func body(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        usesBrandFace ? .system(size: size, weight: weight) : .system(size: size, weight: weight, design: .rounded)
    }

    /// The live clock.
    func clock(_ size: CGFloat) -> Font {
        display(size).monospacedDigit()
    }
}

// MARK: - The two looks

nonisolated private extension Color {
    init(kioskHex hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

nonisolated extension KioskTheme {
    /// Mural Park opening palette (from the studio website's brand kit).
    ///
    /// Contrast on the #17241D ground: cream 15.6:1, textMuted #C9D3C6
    /// 10.5:1, textFaint #9FB0A2 6.9:1, gold #FFBD59 9.9:1, dangerText
    /// #FF9B85 7.8:1. Ink #1D3329 on gold 8.1:1 and on cream 12.9:1.
    static let muralPark: KioskTheme = {
        let ground = Color(kioskHex: 0x17241D)
        let cream = Color(kioskHex: 0xFAF7EF)
        let ink = Color(kioskHex: 0x1D3329)
        let hairline = Color(kioskHex: 0xC0AB7F)
        let gold = Color(kioskHex: 0xFFBD59)
        let raised = Color(kioskHex: 0x213529)
        let muted = Color(kioskHex: 0xC9D3C6)
        let faint = Color(kioskHex: 0x9FB0A2)

        let palette = KioskPalette(
            background: AnyShapeStyle(ground),
            ground: ground,
            text: cream,
            textMuted: muted,
            textFaint: faint,
            accentText: gold,
            accent: gold,
            onAccent: ink,
            primaryFill: AnyShapeStyle(gold),
            primaryText: ink,
            primaryShadow: .clear,
            primaryDisabledFill: AnyShapeStyle(cream.opacity(0.12)),
            primaryDisabledText: faint,
            secondaryFill: .clear,
            secondaryStroke: hairline.opacity(0.7),
            secondaryText: cream,
            secondaryDisabledText: faint,
            surface: raised,
            surfaceStroke: hairline.opacity(0.35),
            cardShadow: .clear,
            chipFill: Color(kioskHex: 0x1B2B22),
            chipText: muted,
            chipStroke: hairline.opacity(0.45),
            chipSelectedFill: AnyShapeStyle(gold),
            chipSelectedText: ink,
            checkOn: gold,
            checkOff: faint,
            keyFill: raised,
            keyStroke: hairline.opacity(0.4),
            keyText: cream,
            pinDotFilled: AnyShapeStyle(gold),
            pinDotEmpty: cream.opacity(0.18),
            ringStroke: gold,
            ringFill: AnyShapeStyle(gold),
            ringGlyph: ink,
            successText: Color(kioskHex: 0x8FD6A0),
            dangerText: Color(kioskHex: 0xFF9B85),
            warningFill: gold,
            onWarning: ink,
            toastSuccessFill: cream,
            toastWarningFill: gold,
            toastErrorFill: cream,
            toastInfoFill: cream,
            toastSuccessText: ink,
            toastWarningText: ink,
            toastErrorText: ink,
            toastInfoText: ink,
            toastSuccessIcon: Color(kioskHex: 0x2F6B40),
            toastWarningIcon: nil,
            toastErrorIcon: Color(kioskHex: 0xB23A30),
            toastInfoIcon: Theme.goldInk
        )

        return KioskTheme(
            id: .muralPark,
            palette: palette,
            type: KioskTypography(usesBrandFace: true),
            assets: KioskAssets(
                logoImage: "logoCream",
                heroImage: "muralParkHero",
                heroEyebrow: "LSP at Mural Park · 924 W 19th Place · 4th floor",
                heroHeadline: "Pilsen, we're back.",
                heroAccent: "Pilsen, volvimos.",
                heroTagline: "Empowering through movement.",
                wordmark: "Latina Sweat Project"
            ),
            colorScheme: .dark
        )
    }()

    /// Today's cream and gold look, token for token.
    static let classic: KioskTheme = {
        let palette = KioskPalette(
            background: AnyShapeStyle(Theme.backgroundGradient),
            ground: Theme.cream,
            text: Theme.text,
            textMuted: Theme.textMuted,
            textFaint: Theme.textFaint,
            accentText: Theme.goldInk,
            accent: Theme.gold,
            onAccent: Theme.text,
            primaryFill: AnyShapeStyle(Theme.brandGradient),
            primaryText: Theme.text,
            primaryShadow: Theme.gold.opacity(0.35),
            primaryDisabledFill: AnyShapeStyle(Color(red: 0.902, green: 0.871, blue: 0.839)),
            primaryDisabledText: Theme.textFaint,
            secondaryFill: Theme.surface,
            secondaryStroke: Theme.surfaceStroke,
            secondaryText: Theme.text,
            secondaryDisabledText: Theme.textFaint,
            surface: Theme.surface,
            surfaceStroke: Theme.surfaceStroke,
            cardShadow: Theme.tan.opacity(0.15),
            chipFill: Theme.surface,
            chipText: Theme.textMuted,
            chipStroke: Theme.surfaceStroke,
            chipSelectedFill: AnyShapeStyle(Theme.brandGradient),
            chipSelectedText: Theme.text,
            // Gold on white is ~1.7:1; the checked box uses gold ink.
            checkOn: Theme.goldInk,
            checkOff: Theme.textFaint,
            keyFill: Theme.surface,
            keyStroke: Theme.surfaceStroke,
            keyText: Theme.text,
            pinDotFilled: AnyShapeStyle(Theme.brandGradient),
            pinDotEmpty: Theme.tan.opacity(0.25),
            ringStroke: Theme.gold,
            ringFill: AnyShapeStyle(Theme.brandGradient),
            ringGlyph: Theme.text,
            successText: Color(red: 0.184, green: 0.420, blue: 0.251),
            dangerText: Color(red: 0.659, green: 0.208, blue: 0.169),
            warningFill: Theme.gold,
            onWarning: Theme.text,
            // White on the stock success/danger tones is ~4.0:1 / 4.6:1, so
            // the toast uses slightly deeper versions of both.
            toastSuccessFill: Color(red: 0.184, green: 0.420, blue: 0.251),
            toastWarningFill: Theme.gold,
            toastErrorFill: Color(red: 0.698, green: 0.227, blue: 0.188),
            toastInfoFill: Theme.text,
            toastSuccessText: .white,
            toastWarningText: Theme.text,
            toastErrorText: .white,
            toastInfoText: .white,
            toastSuccessIcon: nil,
            toastWarningIcon: nil,
            toastErrorIcon: nil,
            toastInfoIcon: nil
        )
        return KioskTheme(
            id: .classic,
            palette: palette,
            type: KioskTypography(usesBrandFace: false),
            assets: KioskAssets(
                logoImage: "logo",
                heroImage: nil,
                heroEyebrow: nil,
                heroHeadline: nil,
                heroAccent: nil,
                heroTagline: nil,
                wordmark: nil
            ),
            colorScheme: .light
        )
    }()
}

extension EnvironmentValues {
    /// The look for kiosk screens. Defaults to `.classic` (today's look) so
    /// anything outside the kiosk tree, admin included, is unaffected.
    @Entry var kioskTheme: KioskTheme = .classic
}
