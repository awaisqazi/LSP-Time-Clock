import SwiftUI

/// The confirmation before every save, and its last page, the badge step.
/// For edits it is the second page of the editor sheet; for collected
/// ticks and one-tap actions it is `ShiftTaskConfirmationSheet`. Nothing
/// is written until a badge on the editors list is scanned.
struct ShiftTaskConfirmationContent: View {
    let model: ShiftTaskAdminModel
    /// True inside the editor's full-height sheet: the page fills it from
    /// the top instead of shrinking to its content.
    var fills = false

    var body: some View {
        if let confirmation = model.confirmation {
            if confirmation.step == .review {
                ShiftTaskReviewPage(model: model, confirmation: confirmation, fills: fills)
            } else {
                ShiftTaskBadgeStep(model: model, confirmation: confirmation, fills: fills)
            }
        }
    }
}

/// Its own small sheet, for collected ticks and one-tap actions.
struct ShiftTaskConfirmationSheet: View {
    let model: ShiftTaskAdminModel

    var body: some View {
        // No NavigationStack: it has no height of its own to offer, so a
        // fitted sheet around one collapses to its bottom bar.
        ShiftTaskConfirmationContent(model: model)
        .tint(Theme.goldInk)
        .interactiveDismissDisabled(!(model.confirmation?.buttonsEnabled ?? true))
        // As tall as its page (the review or the badge step), up to the
        // form sheet's full height, where the page scrolls.
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
    }
}

/// The page as it is when it fits, so the small sheet (`.fitted`) is as
/// tall as its content; in a scroll view when the page is taller than the
/// sheet can be, so nothing is clipped.
private struct ShiftTaskFittingScroll<Content: View>: View {
    var fills = false
    @ViewBuilder let content: Content

    var body: some View {
        if fills {
            ScrollView { content }
        } else {
            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }
            }
        }
    }
}

// MARK: - The review

private struct ShiftTaskReviewPage: View {
    let model: ShiftTaskAdminModel
    let confirmation: ShiftTaskAdminModel.Confirmation
    var fills = false

    var body: some View {
        ShiftTaskFittingScroll(fills: fills) {
            VStack(alignment: .leading, spacing: 20) {
                Text(confirmation.title)
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(confirmation.summary.enumerated()), id: \.offset) { index, line in
                        Text(verbatim: line)
                            .font(.system(size: index == 0 ? 18 : 15, weight: index == 0 ? .heavy : .semibold, design: .rounded))
                            .foregroundStyle(index == 0 ? Theme.text : Theme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                warning

                if confirmation.options.isEmpty {
                    if let sentence = confirmation.sentence {
                        Text(verbatim: sentence)
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Apply to")
                            .font(.system(size: 17, weight: .heavy, design: .rounded))
                            .foregroundStyle(Theme.text)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(confirmation.options) { option in
                            optionButton(option)
                        }
                    }
                }

                if let note = confirmation.note {
                    ShiftTaskBanner(icon: "info.circle.fill", text: note, tint: Theme.tan)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 12) {
                Button("Go back") { model.goBack() }
                    .buttonStyle(AdminActionButtonStyle())
                Button("Save change") { model.saveChange() }
                    .buttonStyle(AdminActionButtonStyle(prominent: true))
                    .disabled(!confirmation.canSave)
                    .opacity(confirmation.canSave ? 1 : 0.45)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(Theme.surface.shadow(color: Theme.tan.opacity(0.2), radius: 8, y: -2).ignoresSafeArea(edges: .bottom))
        }
    }

    private var warning: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(Theme.goldInk)
                .accessibilityHidden(true)
            Text(confirmation.warning)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.gold.opacity(0.2))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Theme.gold, lineWidth: 1.5)
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Warning. \(confirmation.warning)")
    }

    private func optionButton(_ option: ShiftApplyOption) -> some View {
        let selected = confirmation.choice == option.choice
        return Button {
            model.chooseApply(option.choice)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(selected ? Theme.goldInk : Theme.textFaint)
                    .accessibilityHidden(true)
                Text(verbatim: option.label)
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(selected ? Theme.gold.opacity(0.18) : Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(selected ? Theme.goldInk : Theme.surfaceStroke, lineWidth: selected ? 2.5 : 1.5)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(AdminRowButtonStyle())
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

// MARK: - The badge step

/// "Scan your badge to save". The only input is the hidden reader field
/// (and, in a DEBUG demo, two buttons standing in for a reader). The tag
/// goes straight to the model and is never shown, stored or logged here.
private struct ShiftTaskBadgeStep: View {
    let model: ShiftTaskAdminModel
    let confirmation: ShiftTaskAdminModel.Confirmation
    var fills = false

    @Environment(\.scenePhase) private var scenePhase
    @State private var fieldActive = false
    @State private var refocusGeneration = 0
    @State private var readerReady = false

    private var isWaiting: Bool {
        if case .waitingForScan = confirmation.step { return true }
        return false
    }

    private var problem: String? {
        if case .waitingForScan(let problem) = confirmation.step { return problem }
        return nil
    }

    var body: some View {
        ZStack {
            ShiftTaskFittingScroll(fills: fills) {
                VStack(spacing: 18) {
                    Image(systemName: "person.badge.key.fill")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundStyle(Theme.goldInk)
                        .frame(width: 96, height: 96)
                        .background(Circle().fill(Theme.gold.opacity(0.22)))
                        .accessibilityHidden(true)
                        .padding(.top, 12)

                    Text(ShiftAdmin.scanTitle)
                        .font(.system(size: 26, weight: .black, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)

                    Text(ShiftAdmin.scanHint)
                        .font(.system(size: 15, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.textMuted)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    if let headline = confirmation.summary.first {
                        Text(verbatim: headline)
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(Theme.text)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surfaceSubtle))
                    }

                    readerPill

                    stateLine

                    #if DEBUG
                    if model.showsDemoBadgeButtons && isWaiting {
                        VStack(spacing: 10) {
                            ShiftTaskPillButton(title: "Demo: scan an editor's badge", icon: "ladybug") {
                                Task { await model.demoScanEditorBadge() }
                            }
                            ShiftTaskPillButton(title: "Demo: scan another badge", icon: "ladybug") {
                                Task { await model.demoScanOtherBadge() }
                            }
                        }
                        .padding(.top, 4)
                    }
                    #endif
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }

            HiddenRFIDField(
                isActive: $fieldActive,
                refocusGeneration: refocusGeneration,
                isFocused: $readerReady
            ) { scanned in
                Task { await model.badgeScanned(scanned) }
            }
            .frame(width: 1, height: 1)
            .opacity(0)
            .allowsHitTesting(false)
        }
        .background(Theme.backgroundGradient.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            Button("Go back") { model.goBack() }
                .buttonStyle(AdminActionButtonStyle())
                .disabled(!confirmation.buttonsEnabled)
                .opacity(confirmation.buttonsEnabled ? 1 : 0.45)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(Theme.surface.shadow(color: Theme.tan.opacity(0.2), radius: 8, y: -2).ignoresSafeArea(edges: .bottom))
        }
        .simultaneousGesture(TapGesture().onEnded {
            if !readerReady { refocus() }
        })
        .onAppear { refocus() }
        .onDisappear { fieldActive = false }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refocus() }
        }
    }

    private func refocus() {
        fieldActive = true
        refocusGeneration &+= 1
    }

    private var readerPill: some View {
        Button {
            refocus()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(readerReady ? Theme.success : Theme.danger)
                    .frame(width: 9, height: 9)
                Text(readerReady ? "Reader ready" : "Tap to reconnect reader")
                    .font(.system(size: 14, weight: .heavy, design: .rounded))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(readerReady ? Theme.success : Theme.danger)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(Capsule().fill((readerReady ? Theme.success : Theme.danger).opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(readerReady ? "Reader ready" : "Reader not connected. Tap to reconnect.")
    }

    @ViewBuilder
    private var stateLine: some View {
        switch confirmation.step {
        case .checking, .saving:
            HStack(spacing: 10) {
                ProgressView()
                Text(confirmation.stepLine ?? "")
                    .font(.system(size: 17, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.text)
            }
            .frame(minHeight: 44)
            .accessibilityElement(children: .combine)
        default:
            if let problem {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "xmark.octagon.fill")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(Theme.danger)
                        .accessibilityHidden(true)
                    Text(problem)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Theme.danger.opacity(0.1))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(Theme.danger.opacity(0.5), lineWidth: 1)
                        )
                )
                .accessibilityElement(children: .combine)
            }
        }
    }
}
