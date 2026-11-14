import SwiftUI
import SwiftData

/// "Ready for your badge": the reader screen behind the Clock In / Out
/// button. Portrait stacks the ring over the copy; landscape puts the ring
/// on the left and the copy and actions on the right.
struct ScanView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.kioskTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let purpose: ScanPurpose

    @State private var isFieldActive = true
    @State private var readerFocused = false
    @State private var pulse = false
    /// Bumped every time we want HiddenRFIDField to perform a fresh
    /// resign+become first-responder cycle. Critical for recovering
    /// scanner input after the iPad has slept overnight: iOS sometimes
    /// keeps the field's `isFirstResponder` flag set while the actual
    /// keyboard input pipeline is detached, so just toggling `isActive`
    /// isn't enough — we need to force iOS to re-grant focus.
    @State private var refocusGeneration: Int = 0
    @State private var showingTroubleshooting = false
    /// Re-entrancy guard: set by the first accepted read.
    @State private var hasHandledScan = false

    private var heading: String {
        switch purpose {
        case .punch: "Ready for your badge"
        }
    }

    private var subheading: String {
        switch purpose {
        case .punch: "Hold your badge against the reader"
        }
    }

    var body: some View {
        ZStack {
            KioskBackground()

            LayoutModeReader { mode, size in
                switch mode {
                case .landscape:
                    HStack(spacing: 56) {
                        ring(size: min(340, size.height * 0.46))
                            .frame(maxWidth: .infinity)
                        VStack(alignment: .leading, spacing: 36) {
                            headingBlock(alignment: .leading, compact: false)
                            actions(alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 64)
                    .frame(width: size.width, height: size.height)
                case .portrait, .compact:
                    let compact = mode == .compact
                    VStack(spacing: compact ? 24 : 40) {
                        Spacer(minLength: 0)
                        ring(size: compact ? min(260, size.width * 0.7) : 320)
                        headingBlock(alignment: .center, compact: compact)
                        Spacer(minLength: 0)
                        actions(alignment: .center)
                            .padding(.bottom, compact ? 16 : 32)
                    }
                    .padding(.horizontal, compact ? 24 : 48)
                    .frame(width: size.width, height: size.height)
                }
            }

            // Outside the layout switch: one stable identity, so rotating
            // never tears the field down and focus survives.
            HiddenRFIDField(
                isActive: $isFieldActive,
                refocusGeneration: refocusGeneration,
                isFocused: $readerFocused
            ) { scanned in
                handleScan(scanned)
            }
            .frame(width: 1, height: 1)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        // Full-screen, invisible tap target. Every tap forces a fresh
        // focus grant on the hidden field — useful when iOS has
        // detached the input pipeline while the device slept.
        .contentShape(Rectangle())
        .onTapGesture {
            if !hasHandledScan { forceRefocus() }
            coordinator.userActivity()
        }
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { _ in
            // Rotation: make sure the reader is still listening.
            if !hasHandledScan, !readerFocused { forceRefocus() }
        }
        .onAppear {
            pulse = true
            hasHandledScan = false
            isFieldActive = true
            forceRefocus()
        }
        .onDisappear { isFieldActive = false }
        .onChange(of: scenePhase) { _, phase in
            // Recover input after the iPad has been backgrounded or
            // asleep — the most common cause of "scanner beeps but the
            // app shows nothing" after an overnight idle.
            if phase == .active, !hasHandledScan {
                isFieldActive = true
                forceRefocus()
            }
        }
        .sheet(isPresented: $showingTroubleshooting, onDismiss: {
            // Restore the auto-reset timer and reclaim first responder
            // (the sheet briefly steals it during dismissal).
            coordinator.setPresentingSystemModal(false)
            if !hasHandledScan { forceRefocus() }
        }) {
            TroubleshootingView()
                // Bigger than the default form sheet so the tutorial videos
                // are legible on an iPad.
                .presentationSizing(.page)
        }
    }

    // MARK: - Pieces

    /// The reader target. Pulsing rings draw the eye; with Reduce Motion
    /// they sit still.
    private func ring(size: CGFloat) -> some View {
        let p = theme.palette
        let inner = size * 0.56
        let animate = pulse && !reduceMotion
        return ZStack {
            ForEach(0..<3) { i in
                Circle()
                    .stroke(p.ringStroke.opacity(0.45 - Double(i) * 0.12), lineWidth: 2)
                    .scaleEffect(animate ? 1.4 + CGFloat(i) * 0.3 : (reduceMotion ? 1 + CGFloat(i) * 0.14 : 1))
                    .opacity(animate ? 0 : 1)
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: 1.8)
                            .repeatForever(autoreverses: false)
                            .delay(Double(i) * 0.25),
                        value: animate
                    )
            }

            Circle()
                .fill(p.ringFill)
                .frame(width: inner, height: inner)
                .shadow(color: p.primaryShadow, radius: 24, y: 10)

            Image(systemName: "wave.3.right")
                .font(.system(size: size * 0.225, weight: .black))
                .foregroundStyle(p.ringGlyph)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func headingBlock(alignment: HorizontalAlignment, compact: Bool) -> some View {
        let headingSize: CGFloat = compact ? 32 : 48
        return VStack(alignment: alignment, spacing: 12) {
            Text(heading)
                .font(theme.type.display(headingSize))
                .tracking(theme.type.displayTracking(headingSize))
                .foregroundStyle(theme.palette.text)
                .multilineTextAlignment(alignment == .center ? .center : .leading)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Text(subheading)
                .font(theme.type.body(compact ? 16 : 20))
                .foregroundStyle(theme.palette.textMuted)
                .multilineTextAlignment(alignment == .center ? .center : .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func actions(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 14) {
            Button(role: .cancel) {
                switch purpose {
                case .punch:
                    coordinator.goHome()
                }
            } label: {
                Text("Cancel")
            }
            .buttonStyle(SecondaryButtonStyle())
            .frame(maxWidth: 300)

            Button {
                // Mark the troubleshooting sheet as a "system modal" so the
                // 30s scan-screen auto-reset doesn't kick the kiosk back to
                // Idle while the user is mid-video. Cleared in onDismiss.
                coordinator.setPresentingSystemModal(true)
                showingTroubleshooting = true
                coordinator.userActivity()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 17, weight: .bold))
                        .accessibilityHidden(true)
                    Text("Having trouble?")
                        .font(theme.type.title(16))
                }
                .foregroundStyle(theme.palette.textMuted)
                .padding(.horizontal, 20)
                .frame(minHeight: 48)
                .background(
                    Capsule()
                        .fill(theme.palette.surface)
                        .overlay(Capsule().stroke(theme.palette.surfaceStroke, lineWidth: 1))
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows how to get the card reader working again")
        }
    }

    // MARK: - Reader

    /// Bumps the refocus counter so HiddenRFIDField forces a clean
    /// resign+become cycle on its underlying UITextField.
    private func forceRefocus() {
        isFieldActive = true
        refocusGeneration &+= 1  // wraps cleanly on overflow
    }

    private func handleScan(_ raw: String) {
        // One scan per visit to this screen. The view lingers for the
        // length of the transition animation and the reader can fire again
        // (or a second badge can be tapped) in that window; without this a
        // second read would push a second, conflicting navigation.
        guard !hasHandledScan else { return }
        guard !RFIDTag.normalize(raw).isEmpty else { return }
        hasHandledScan = true
        isFieldActive = false

        switch purpose {
        case .punch:
            // Shared with the welcome screen's direct badge taps: known
            // staff → verification, deactivated → refusal, unknown →
            // registration, each with its own sound.
            PunchResolver.handle(rawScan: raw, in: modelContext, coordinator: coordinator)
        }
    }
}
