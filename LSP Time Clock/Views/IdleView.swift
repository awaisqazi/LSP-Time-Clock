import SwiftUI
import SwiftData

/// The welcome screen: where the kiosk spends most of its life.
///
/// Layout by `LayoutMode`:
/// * landscape – brand panel (photo hero in Mural Park, logo in Classic) on
///   the left; logo, clock, announcements and the action on the right.
/// * portrait  – brand band on top, clock and action below.
/// * compact   – one column, no photo.
///
/// Cheap by construction: only `WelcomeClock` re-renders every second, the
/// announcement list re-filters once a minute, and the photo is a static,
/// pre-sized asset with a plain gradient scrim (no blur or material).
struct IdleView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(SyncEngine.self) private var syncEngine
    @Environment(KioskSettings.self) private var settings
    @Environment(\.kioskTheme) private var theme
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    // Direct badge taps (Admin › Appearance › "Accept badge taps…").
    @State private var readerWanted = true
    @State private var readerFocused = false
    @State private var refocusGeneration = 0
    /// Re-entrancy guard: one accepted read per visit to this screen.
    @State private var hasHandledScan = false
    @State private var showsChecklist = false

    private var acceptsBadgeTaps: Bool { settings.acceptsWelcomeBadgeTaps }

    /// The reader field is live only while this is the screen on display;
    /// the moment the coordinator leaves Idle (button, triple-tap, a scan)
    /// it lets go so the next screen's own field can take focus.
    private var readerActive: Binding<Bool> {
        Binding(
            get: { readerWanted && acceptsBadgeTaps && !hasHandledScan && coordinator.mode == .idle },
            set: { readerWanted = $0 }
        )
    }

    var body: some View {
        ZStack {
            KioskBackground()

            LayoutModeReader { mode, size in
                switch mode {
                case .landscape: landscape(size: size)
                case .portrait: portrait(size: size)
                case .compact: compact(size: size)
                }
            }
            ShiftTasksChecklistOverlay(isPresented: $showsChecklist)

            // Kept outside the layout switch so it has one stable identity:
            // rotating never tears the field down, so focus survives.
            if acceptsBadgeTaps {
                HiddenRFIDField(
                    isActive: readerActive,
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
        }
        // A tap anywhere re-grants reader focus if iOS dropped it (the
        // overnight-sleep failure mode). Simultaneous, so it never competes
        // with the logo's triple-tap or the button.
        .simultaneousGesture(
            TapGesture().onEnded {
                if acceptsBadgeTaps, !readerFocused, !hasHandledScan { forceRefocus() }
            }
        )
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { _ in
            // Rotation: make sure the reader is still listening.
            if acceptsBadgeTaps, !readerFocused, !hasHandledScan { forceRefocus() }
        }
        // The Idle screen owns the slow background poll that keeps
        // portal-side edits trickling in even when nobody touches the iPad
        // all afternoon.
        .onAppear {
            syncEngine.startIdlePolling()
            hasHandledScan = false
            readerWanted = true
            forceRefocus()
        }
        .onDisappear {
            syncEngine.stopIdlePolling()
            readerWanted = false
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, acceptsBadgeTaps, !hasHandledScan {
                readerWanted = true
                forceRefocus()
            }
        }
    }

    // MARK: - Layouts

    private func landscape(size: CGSize) -> some View {
        HStack(spacing: 0) {
            brandPanel(isLandscape: true)
                .frame(width: size.width * 0.5, height: size.height)
                .overlay { ShiftTasksIdlePanel(placement: .brandPanel, showsList: $showsChecklist) }

            actionPanel(clockSize: 84, showsLogo: theme.assets.heroImage != nil, bodyLines: 2)
                .padding(.horizontal, 48)
                .padding(.vertical, 36)
                .frame(width: size.width * 0.5, height: size.height)
        }
        .ignoresSafeArea(edges: theme.assets.heroImage != nil ? [.top, .leading, .bottom] : [])
    }

    private func portrait(size: CGSize) -> some View {
        let hasHero = theme.assets.heroImage != nil
        return VStack(spacing: 0) {
            brandPanel(isLandscape: false)
                .frame(height: hasHero ? size.height * 0.42 : size.height * 0.30)
                .overlay { ShiftTasksIdlePanel(placement: .brandPanel, showsList: $showsChecklist) }

            actionPanel(clockSize: 96, showsLogo: hasHero, bodyLines: 3)
                .padding(.horizontal, 56)
                .padding(.top, hasHero ? 12 : 0)
                .padding(.bottom, 32)
                .frame(maxHeight: .infinity)
        }
        .ignoresSafeArea(edges: hasHero ? .top : [])
    }

    private func compact(size: CGSize) -> some View {
        VStack(spacing: 20) {
            Spacer(minLength: 0)
            logo(size: min(120, size.width * 0.32))
            eyebrow(size: 12)
            WelcomeClock(clockSize: min(64, size.width * 0.16), dateSize: 13, alignment: .center)
                .modifier(AdminEntryGesture())
            AnnouncementBanner(bodyLines: 2, compact: true)
            ShiftTasksIdlePanel(placement: .compact, showsList: $showsChecklist)
            Spacer(minLength: 0)
            primaryAction(compact: true)
            hint(compact: true)
            SyncStatusIndicator()
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
    }

    // MARK: - Brand panel

    /// Mural Park: a static photo with a gradient scrim and the opening
    /// copy. Classic: the logo and eyebrow, as on today's welcome screen.
    @ViewBuilder
    private func brandPanel(isLandscape: Bool) -> some View {
        if let hero = theme.assets.heroImage {
            WelcomeHero(imageName: hero, isLandscape: isLandscape)
        } else {
            VStack(spacing: 28) {
                logo(size: isLandscape ? 220 : 180)
                eyebrow(size: isLandscape ? 18 : 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, isLandscape ? 0 : 24)
        }
    }

    // MARK: - Action panel

    private func actionPanel(clockSize: CGFloat, showsLogo: Bool, bodyLines: Int) -> some View {
        VStack(spacing: 28) {
            if showsLogo {
                logoRow
            }
            Spacer(minLength: 0)
            WelcomeClock(clockSize: clockSize, dateSize: 18, alignment: .center)
                .modifier(AdminEntryGesture())
            AnnouncementBanner(bodyLines: bodyLines, compact: false)
            ShiftTasksIdlePanel(placement: .actionPanel, showsList: $showsChecklist)
            Spacer(minLength: 0)
            VStack(spacing: 14) {
                primaryAction(compact: false)
                hint(compact: false)
                SyncStatusIndicator()
            }
        }
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    /// Mural Park: mark + wordmark + staff eyebrow, left-aligned like the
    /// brand's own lockup.
    private var logoRow: some View {
        HStack(spacing: 16) {
            logo(size: 64)
            VStack(alignment: .leading, spacing: 4) {
                if let wordmark = theme.assets.wordmark {
                    Text(wordmark)
                        .font(theme.type.wordmark(24))
                        .foregroundStyle(theme.palette.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                eyebrow(size: 13)
            }
        }
        .frame(maxWidth: .infinity)
        // The mark is small in this arrangement, so the whole row (and the
        // clock) opens admin, not just the 64 pt logo.
        .modifier(AdminEntryGesture())
    }

    private func logo(size: CGFloat) -> some View {
        Image(theme.assets.logoImage)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            // Hidden admin entry: triple-tap the logo.
            .modifier(AdminEntryGesture())
            .accessibilityLabel("Latina Sweat Project")
            .accessibilityAddTraits(.isImage)
    }

    private func eyebrow(size: CGFloat) -> some View {
        Text("STAFF TIME CLOCK")
            .font(theme.type.eyebrow(size))
            .tracking(theme.type.eyebrowTracking(size))
            .foregroundStyle(theme.palette.textMuted)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
    }

    private func primaryAction(compact: Bool) -> some View {
        Button {
            Feedback.tap()
            readerWanted = false
            coordinator.go(to: .scanning(.punch))
        } label: {
            HStack(spacing: compact ? 10 : 14) {
                Image(systemName: "wave.3.right.circle.fill")
                    .font(.system(size: compact ? 26 : 32, weight: .bold))
                    .accessibilityHidden(true)
                Text("CLOCK IN / OUT")
                    .font(theme.type.button(compact ? 18 : 22))
                    .tracking(compact ? 2 : 3)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .buttonStyle(PrimaryButtonStyle())
        .frame(maxWidth: 520)
        .accessibilityLabel("Clock in or out")
        .accessibilityHint("Opens the card reader screen")
    }

    private func hint(compact: Bool) -> some View {
        Text(acceptsBadgeTaps
             ? "Tap your badge on the reader, or press the button"
             : "Tap the button and scan your card")
            .font(theme.type.body(compact ? 13 : 16))
            .foregroundStyle(theme.palette.textMuted)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
    }

    // MARK: - Reader

    private func forceRefocus() {
        readerWanted = true
        refocusGeneration &+= 1
    }

    private func handleScan(_ raw: String) {
        guard !hasHandledScan, coordinator.mode == .idle else { return }
        hasHandledScan = true
        let handled = PunchResolver.handle(rawScan: raw, in: modelContext, coordinator: coordinator)
        // An empty read, or a refused (deactivated) badge, leaves the kiosk
        // on this screen: start listening again.
        if !handled || coordinator.mode == .idle {
            hasHandledScan = false
            forceRefocus()
        }
    }
}

// MARK: - Clock

/// The live clock and date. The only part of the welcome screen that
/// changes every second, isolated in its own `TimelineView` so the rest of
/// the screen is not re-rendered with it.
private struct WelcomeClock: View {
    @Environment(\.kioskTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var clockSize: CGFloat
    var dateSize: CGFloat
    var alignment: HorizontalAlignment

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: alignment, spacing: 10) {
                Text(KioskFormatters.clockTime.string(from: context.date))
                    .font(theme.type.clock(clockSize))
                    .tracking(theme.type.displayTracking(clockSize) * 0.5)
                    .foregroundStyle(theme.palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .contentTransition(.numericText(countsDown: false))
                    .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: context.date)

                Text(KioskFormatters.longDate.string(from: context.date).uppercased())
                    .font(theme.type.eyebrow(dateSize))
                    .tracking(theme.type.eyebrowTracking(dateSize))
                    .foregroundStyle(theme.palette.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                Text("\(context.date, format: .dateTime.hour().minute()), \(context.date, format: .dateTime.weekday(.wide).month(.wide).day())")
            )
        }
    }
}

// MARK: - Hero

/// Static welcome photograph with a gradient scrim that fades into the
/// ground, and the Mural Park opening copy on top. No blur, no material:
/// the scrim alone guarantees the copy's contrast.
private struct WelcomeHero: View {
    @Environment(\.kioskTheme) private var theme
    let imageName: String
    let isLandscape: Bool

    var body: some View {
        let ground = theme.palette.ground
        let a = theme.assets
        ZStack(alignment: .bottomLeading) {
            GeometryReader { geo in
                Image(imageName)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
                    .clipped()
            }
            .accessibilityHidden(true)

            // Bottom scrim: copy sits on ≥ 80% ground.
            LinearGradient(
                stops: [
                    .init(color: ground.opacity(0.35), location: 0),
                    .init(color: ground.opacity(0), location: 0.1),
                    .init(color: ground.opacity(0.1), location: 0.2),
                    .init(color: ground.opacity(0.84), location: 0.4),
                    .init(color: ground.opacity(0.95), location: 0.62),
                    .init(color: ground, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            if isLandscape {
                // Soft seam into the action panel on the right.
                LinearGradient(
                    stops: [
                        .init(color: ground.opacity(0), location: 0.8),
                        .init(color: ground, location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }

            VStack(alignment: .leading, spacing: isLandscape ? 14 : 12) {
                if let eyebrow = a.heroEyebrow {
                    Text(eyebrow.uppercased())
                        .font(theme.type.eyebrow(isLandscape ? 13 : 14))
                        .tracking(theme.type.eyebrowTracking(13))
                        .foregroundStyle(theme.palette.textMuted)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                }
                if let headline = a.heroHeadline {
                    Text(headline)
                        .font(theme.type.display(isLandscape ? 76 : 80))
                        .tracking(theme.type.displayTracking(isLandscape ? 76 : 80))
                        .foregroundStyle(theme.palette.text)
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                }
                if let accent = a.heroAccent {
                    Text(accent)
                        .font(theme.type.title(isLandscape ? 28 : 30))
                        .foregroundStyle(theme.palette.accentText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                if let tagline = a.heroTagline {
                    Text(tagline)
                        .font(theme.type.body(isLandscape ? 18 : 19))
                        .foregroundStyle(theme.palette.textMuted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, isLandscape ? 52 : 56)
            .padding(.bottom, isLandscape ? 52 : 28)
            .padding(.trailing, isLandscape ? 24 : 0)
        }
        .clipped()
    }
}

// MARK: - Announcements

/// Up to two studio-wide announcements. Deliberately understated: it sits
/// between the clock and the primary action and must never compete with
/// either. Line-limited so a long notice can't push the button off screen.
private struct AnnouncementBanner: View {
    @Environment(\.kioskTheme) private var theme

    @Query(sort: [SortDescriptor(\KioskMessage.sortOrder)])
    private var cachedMessages: [KioskMessage]

    var bodyLines: Int
    var compact: Bool

    var body: some View {
        // Only everyone-messages are shown here: nobody has scanned a card
        // yet, so anything role-specific or personally targeted would be
        // broadcast to the wrong audience. Re-filtered once a minute so
        // scheduled notices appear and expire on time.
        TimelineView(.everyMinute) { context in
            let messages = Array(cachedMessages.filter { $0.isStudioWide(on: context.date) }.prefix(2))
            if !messages.isEmpty {
                banner(messages)
            }
        }
    }

    private func banner(_ messages: [KioskMessage]) -> some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            ForEach(messages) { message in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "megaphone.fill")
                        .font(.system(size: compact ? 12 : 15, weight: .bold))
                        .foregroundStyle(p.accentText)
                        .padding(.top, 2)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        if !message.title.isEmpty {
                            Text(message.title)
                                .font(theme.type.title(compact ? 14 : 16))
                                .foregroundStyle(p.text)
                                .lineLimit(1)
                        }
                        if !message.body.isEmpty {
                            Text(message.body)
                                .font(theme.type.body(compact ? 12 : 14))
                                .foregroundStyle(p.textMuted)
                                .lineLimit(bodyLines)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, compact ? 14 : 18)
        .padding(.vertical, compact ? 10 : 14)
        .frame(maxWidth: 560)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(p.surface.opacity(0.85))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(p.accent.opacity(0.45), lineWidth: 1)
                )
        )
    }
}

/// Hidden admin entry: triple-tap. Applied to the logo, the logo row and the
/// clock so the target stays generous whichever theme or orientation is up.
private struct AdminEntryGesture: ViewModifier {
    @Environment(AppCoordinator.self) private var coordinator

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onTapGesture(count: 3) {
                Feedback.tap()
                coordinator.go(to: .adminPIN)
            }
    }
}
