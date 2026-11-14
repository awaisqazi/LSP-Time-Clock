import SwiftUI

// MARK: - Ground

/// Full-bleed themed background for a kiosk screen.
struct KioskBackground: View {
    @Environment(\.kioskTheme) private var theme

    var body: some View {
        Rectangle()
            .fill(theme.palette.background)
            .ignoresSafeArea()
    }
}

// MARK: - Shared formatters

/// Formatters are expensive to build; kiosk screens share these instead of
/// creating one per render.
enum KioskFormatters {
    static let clockTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm:ss a"
        return f
    }()

    static let longDate: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE, MMMM d, yyyy"
        return f
    }()

    static let shortTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()

    static let mediumDateTime: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    static let ordinal: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .ordinal
        return f
    }()

    static func ordinal(_ n: Int) -> String {
        ordinal.string(from: NSNumber(value: n)) ?? "\(n)"
    }
}

// MARK: - Choice chip

/// Large, kiosk-sized single-choice button (role, class count, yes/no).
/// At least 56 pt tall; exposes its selected state to VoiceOver.
struct ChoiceChip: View {
    @Environment(\.kioskTheme) private var theme

    let label: String
    var systemImage: String?
    var isSelected: Bool
    var minHeight: CGFloat = 56
    var accessibilityHint: String?
    let action: () -> Void

    var body: some View {
        let p = theme.palette
        Button(action: action) {
            Group {
                if let systemImage {
                    VStack(spacing: 6) {
                        Image(systemName: systemImage)
                            .font(.system(size: 26, weight: .bold))
                        Text(label)
                            .font(theme.type.title(16))
                    }
                    .padding(.vertical, 14)
                } else {
                    Text(label)
                        .font(theme.type.title(18))
                }
            }
            .foregroundStyle(isSelected ? p.chipSelectedText : p.chipText)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isSelected ? p.chipSelectedFill : AnyShapeStyle(p.chipFill))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(isSelected ? Color.clear : p.chipStroke, lineWidth: 1.5)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityHint(accessibilityHint ?? "")
    }
}

// MARK: - Shake

/// Horizontal shake whose resting position is always zero: the offset is a
/// sine of `animatableData`, which is 0 at every whole number. Bump an
/// integer counter inside `withAnimation` to play one shake; every bump
/// shakes again, and the view always comes to rest centred.
struct ShakeEffect: GeometryEffect {
    var amplitude: CGFloat = 12
    var shakesPerUnit: CGFloat = 3
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(
            translationX: amplitude * sin(animatableData * .pi * shakesPerUnit * 2),
            y: 0
        ))
    }
}

// MARK: - PIN pad

/// The keypad shared by the admin PIN screen and the PIN re-prompt sheet.
/// Owns the digits and the wrong-PIN shake; the caller decides what a
/// correct PIN does. Lays itself out side by side when it is wider than
/// tall, so the whole pad (Cancel included) always fits.
struct PINPadView: View {
    @Environment(\.kioskTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var title: String
    var subtitle: String
    var expectedPIN: String = AppCoordinator.adminPIN
    var onActivity: () -> Void = {}
    var onSuccess: () -> Void
    var onCancel: () -> Void

    @State private var entered = ""
    @State private var failedAttempts = 0

    private var pinLength: Int { expectedPIN.count }

    var body: some View {
        LayoutModeReader { mode, size in
            let sideBySide = mode == .landscape
            // Fit 4 rows of keys plus everything else into the height we have.
            let keyFromHeight: CGFloat = sideBySide
                ? (size.height - 80) / 4.6
                : (size.height - 360) / 4.6
            let keyFromWidth: CGFloat = sideBySide
                ? (size.width * 0.5 - 60) / 3.4
                : (size.width - 72) / 3.4
            let key = max(52, min(96, keyFromHeight, keyFromWidth))
            let spacing = max(10, min(18, key * 0.18))

            Group {
                if sideBySide {
                    HStack(spacing: 48) {
                        VStack(spacing: 28) {
                            header(compact: false)
                            dots(compact: false)
                            cancelButton
                        }
                        .frame(maxWidth: 380)
                        keypad(key: key, spacing: spacing)
                    }
                } else {
                    VStack(spacing: mode == .compact ? 22 : 32) {
                        header(compact: mode == .compact)
                        dots(compact: mode == .compact)
                        keypad(key: key, spacing: spacing)
                        cancelButton
                    }
                }
            }
            .padding(.horizontal, mode == .compact ? 20 : 32)
            .padding(.vertical, 16)
            .frame(width: size.width, height: size.height)
        }
    }

    private func header(compact: Bool) -> some View {
        let p = theme.palette
        return VStack(spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: compact ? 40 : 50, weight: .black))
                .foregroundStyle(p.accentText)
                .accessibilityHidden(true)
            Text(title)
                .font(theme.type.display(compact ? 26 : 34))
                .tracking(theme.type.displayTracking(compact ? 26 : 34))
                .foregroundStyle(p.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(theme.type.body(compact ? 15 : 17))
                .foregroundStyle(p.textMuted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func dots(compact: Bool) -> some View {
        let p = theme.palette
        let d: CGFloat = compact ? 18 : 22
        return HStack(spacing: compact ? 16 : 20) {
            ForEach(0..<pinLength, id: \.self) { i in
                Circle()
                    .fill(i < entered.count ? p.pinDotFilled : AnyShapeStyle(p.pinDotEmpty))
                    .frame(width: d, height: d)
            }
        }
        .modifier(ShakeEffect(animatableData: CGFloat(failedAttempts)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("PIN")
        .accessibilityValue("\(entered.count) of \(pinLength) digits entered")
    }

    private var cancelButton: some View {
        Button(role: .cancel, action: onCancel) {
            Text("Cancel")
        }
        .buttonStyle(SecondaryButtonStyle())
        .frame(maxWidth: 300)
    }

    private func keypad(key: CGFloat, spacing: CGFloat) -> some View {
        VStack(spacing: spacing) {
            ForEach(0..<3) { row in
                HStack(spacing: spacing) {
                    ForEach(1..<4) { col in
                        let digit = row * 3 + col
                        digitKey("\(digit)", size: key)
                    }
                }
            }
            HStack(spacing: spacing) {
                Color.clear.frame(width: key, height: key)
                    .accessibilityHidden(true)
                digitKey("0", size: key)
                keyButton(size: key, label: "Delete", action: backspace) {
                    Image(systemName: "delete.left")
                        .font(.system(size: key * 0.28, weight: .semibold))
                }
                .disabled(entered.isEmpty)
            }
        }
    }

    private func digitKey(_ digit: String, size: CGFloat) -> some View {
        keyButton(size: size, label: digit, action: { append(digit) }) {
            Text(digit)
                .font(theme.type.title(size * 0.36))
                .monospacedDigit()
        }
    }

    private func keyButton<Label: View>(
        size: CGFloat,
        label: String,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Label
    ) -> some View {
        let p = theme.palette
        return Button {
            Feedback.tap()
            action()
        } label: {
            content()
                .foregroundStyle(p.keyText)
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(p.keyFill)
                        .overlay(Circle().stroke(p.keyStroke, lineWidth: 1))
                )
                .contentShape(Circle())
        }
        .buttonStyle(PINKeyButtonStyle())
        .accessibilityLabel(label)
    }

    private func append(_ ch: String) {
        guard entered.count < pinLength else { return }
        entered += ch
        onActivity()
        if entered.count == pinLength { submit() }
    }

    private func backspace() {
        if !entered.isEmpty { entered.removeLast() }
        onActivity()
    }

    private func submit() {
        if entered == expectedPIN {
            Feedback.success()
            onSuccess()
        } else {
            Feedback.error()
            entered = ""
            if reduceMotion {
                failedAttempts += 1
            } else {
                withAnimation(.linear(duration: 0.45)) { failedAttempts += 1 }
            }
            UIAccessibility.post(notification: .announcement, argument: "Incorrect PIN. Try again.")
        }
    }
}

private struct PINKeyButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
    }
}

// MARK: - Sync status

/// Small, calm sync indicator for the welcome screen, bound to
/// `SyncEngine.health`. Invisible when everything is fine (or sync is not
/// set up); a quiet pill when the kiosk is offline or needs attention,
/// with how many punches are saved on the iPad. No admin detail.
struct SyncStatusIndicator: View {
    @Environment(SyncEngine.self) private var syncEngine
    @Environment(\.kioskTheme) private var theme

    private var effective: (state: SyncHealth.State, punches: Int) {
        #if DEBUG
        // `-previewSyncState offline|needsAttention`: lets the simulator show
        // the indicator without a configured, failing cloud connection.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-previewSyncState"), i + 1 < args.count,
           let forced = SyncHealth.State(rawValue: args[i + 1]) {
            return (forced, 3)
        }
        #endif
        return (syncEngine.health.state, syncEngine.pendingPunches)
    }

    var body: some View {
        let (state, punches) = effective
        if let content = content(for: state, punches: punches) {
            HStack(spacing: 8) {
                Image(systemName: content.icon)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(content.tint)
                    .accessibilityHidden(true)
                Text(content.text)
                    .font(theme.type.body(13, weight: .semibold))
                    .foregroundStyle(theme.palette.textMuted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                Capsule().fill(theme.palette.surface.opacity(0.9))
                    .overlay(Capsule().stroke(theme.palette.surfaceStroke, lineWidth: 1))
            )
            .accessibilityElement(children: .combine)
            .transition(.opacity)
        }
    }

    private struct Content {
        var icon: String
        var tint: Color
        var text: String
    }

    private func waiting(_ punches: Int) -> String {
        switch punches {
        case 0: "Punches are saved on this iPad"
        case 1: "1 punch saved on this iPad"
        default: "\(punches) punches saved on this iPad"
        }
    }

    private func content(for state: SyncHealth.State, punches: Int) -> Content? {
        switch state {
        case .healthy, .syncing, .notConfigured:
            return nil
        case .offline:
            return Content(
                icon: "wifi.slash",
                tint: theme.palette.textFaint,
                text: "Offline · \(waiting(punches))"
            )
        case .needsAttention:
            return Content(
                icon: "exclamationmark.circle",
                tint: theme.palette.accentText,
                text: punches > 0
                    ? "Sync paused · \(waiting(punches)). Let a coordinator know."
                    : "Sync paused. Let a coordinator know."
            )
        }
    }
}

// MARK: - Toast

/// Bottom toast, shared by every screen through `ContentView`. Rounded
/// rectangle (not a capsule) so multi-line messages wrap cleanly.
struct KioskToastView: View {
    @Environment(\.kioskTheme) private var theme
    let toast: AppCoordinator.ToastMessage

    var body: some View {
        let style = colors(for: toast.style)
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon(for: toast.style))
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(style.icon)
                .accessibilityHidden(true)
            Text(toast.text)
                .font(theme.type.body(16, weight: .semibold))
                .foregroundStyle(style.text)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: 560)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(style.fill)
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
    }

    private struct ToastColors {
        var fill: Color
        var text: Color
        var icon: Color
    }

    private func colors(for style: AppCoordinator.ToastMessage.Style) -> ToastColors {
        let p = theme.palette
        switch style {
        case .success: return ToastColors(fill: p.toastSuccessFill, text: p.toastSuccessText, icon: p.toastSuccessIcon ?? p.toastSuccessText)
        case .warning: return ToastColors(fill: p.toastWarningFill, text: p.toastWarningText, icon: p.toastWarningIcon ?? p.toastWarningText)
        case .error: return ToastColors(fill: p.toastErrorFill, text: p.toastErrorText, icon: p.toastErrorIcon ?? p.toastErrorText)
        case .info: return ToastColors(fill: p.toastInfoFill, text: p.toastInfoText, icon: p.toastInfoIcon ?? p.toastInfoText)
        }
    }

    private func icon(for style: AppCoordinator.ToastMessage.Style) -> String {
        switch style {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .info: "info.circle.fill"
        }
    }
}
