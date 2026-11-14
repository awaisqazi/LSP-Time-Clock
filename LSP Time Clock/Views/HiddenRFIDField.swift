import SwiftUI
import UIKit

/// Invisible UITextField that captures input from a USB 125KHz RFID reader
/// (which behaves as a HID keyboard). The on-screen virtual keyboard is
/// suppressed by assigning a blank `inputView`, so hardware keystrokes are
/// still routed to the field but no keyboard is drawn.
///
/// Note on focus management: `@FocusState` only binds to SwiftUI's own
/// focus-eligible views (TextField / SecureField). Because we wrap a
/// UIKit field, we expose SwiftUI-native focus controls instead:
///
/// 1. `isActive` — Bool binding tracking whether the field *should* be
///    focused. Setting it to false explicitly resigns first responder.
/// 2. `refocusGeneration` — bumping counter that forces a resign+become
///    cycle even when `isActive` hasn't changed. Callers bump it from
///    `scenePhase` transitions, foreground-app taps, and `.onAppear`,
///    which is what makes the kiosk recover focus after the iPad has
///    slept overnight (iOS often hands first responder to nothing on
///    foregrounding from `.background`).
/// 3. `isFocused` (optional) — written by the field whenever it gains or
///    loses first responder, so a screen can show "Reader ready" vs
///    "Tap to reconnect reader".
///
/// Stale-buffer protection: a real reader types a whole tag in well under
/// 200 ms. If more than `staleInterval` passes between keystrokes, whatever
/// partial read was sitting in the field (a badge pulled away mid-read, no
/// Return) is thrown away before the new keystrokes are taken, so it can't
/// be glued onto the front of the next scan.
struct HiddenRFIDField: UIViewRepresentable {
    @Binding var isActive: Bool
    var refocusGeneration: Int
    var isFocused: Binding<Bool>?
    var onSubmit: (String) -> Void

    /// Gap between keystrokes after which an unterminated partial read is
    /// considered abandoned.
    static let staleInterval: CFTimeInterval = 1.0

    init(
        isActive: Binding<Bool>,
        refocusGeneration: Int = 0,
        isFocused: Binding<Bool>? = nil,
        onSubmit: @escaping (String) -> Void
    ) {
        self._isActive = isActive
        self.refocusGeneration = refocusGeneration
        self.isFocused = isFocused
        self.onSubmit = onSubmit
    }

    func makeUIView(context: Context) -> KioskTextField {
        let tf = KioskTextField()
        tf.delegate = context.coordinator
        tf.autocapitalizationType = .none
        tf.autocorrectionType = .no
        tf.spellCheckingType = .no
        tf.smartDashesType = .no
        tf.smartQuotesType = .no
        tf.smartInsertDeleteType = .no
        tf.keyboardType = .asciiCapable
        tf.returnKeyType = .done
        tf.inputView = UIView() // suppress software keyboard
        tf.inputAccessoryView = UIView()
        // With a hardware keyboard (the reader) attached, iPadOS otherwise
        // floats a small shortcuts / dictation pill over the bottom corner
        // of the screen. Empty bar groups suppress it; input is unaffected.
        tf.inputAssistantItem.leadingBarButtonGroups = []
        tf.inputAssistantItem.trailingBarButtonGroups = []
        tf.tintColor = .clear // hide caret
        tf.textColor = .clear
        tf.backgroundColor = .clear
        tf.isAccessibilityElement = false
        tf.addTarget(
            context.coordinator,
            action: #selector(Coordinator.editingDidEndOnExit(_:)),
            for: .editingDidEndOnExit
        )
        tf.addTarget(
            context.coordinator,
            action: #selector(Coordinator.editingChanged(_:)),
            for: .editingChanged
        )
        return tf
    }

    func updateUIView(_ uiView: KioskTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self

        guard isActive else {
            if uiView.isFirstResponder { uiView.resignFirstResponder() }
            coordinator.reportFocus(false)
            return
        }

        let generationAdvanced = coordinator.lastSeenGeneration != refocusGeneration
        coordinator.lastSeenGeneration = refocusGeneration

        // Hop the runloop so the responder cycle isn't fighting a SwiftUI
        // layout pass. When the generation has been bumped, force a fresh
        // resign+become — iOS sometimes reports `isFirstResponder == true`
        // while the actual keyboard input pipeline is detached (the
        // overnight-sleep failure mode), and only a clean resign breaks it.
        //
        // Each block re-reads `isActive` from the *current* parent when it
        // runs: the screen may have deactivated the field (e.g. presented a
        // sheet with its own text fields) between queueing and running, and
        // grabbing first responder then would steal the sheet's focus.
        if generationAdvanced {
            DispatchQueue.main.async { [weak uiView, weak coordinator] in
                guard let uiView, let coordinator, coordinator.parent.isActive else { return }
                if uiView.isFirstResponder { uiView.resignFirstResponder() }
                uiView.becomeFirstResponder()
                coordinator.reportFocus(uiView.isFirstResponder)
            }
        } else if !uiView.isFirstResponder {
            DispatchQueue.main.async { [weak uiView, weak coordinator] in
                guard let uiView, let coordinator, coordinator.parent.isActive else { return }
                if !uiView.isFirstResponder { uiView.becomeFirstResponder() }
                coordinator.reportFocus(uiView.isFirstResponder)
            }
        }
    }

    static func dismantleUIView(_ uiView: KioskTextField, coordinator: Coordinator) {
        coordinator.reportFocus(false)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: HiddenRFIDField
        // Sentinel below any plausible starting value so the first
        // `updateUIView` always treats focus as needing a fresh grant.
        var lastSeenGeneration: Int = .min
        private var lastChangeAt: CFTimeInterval?
        private var lastLength = 0
        private var lastReportedFocus: Bool?

        init(_ parent: HiddenRFIDField) { self.parent = parent }

        /// Publishes focus changes to the optional binding. Always deferred
        /// a runloop hop: several call sites run inside `updateUIView`, and
        /// writing SwiftUI state synchronously from there is undefined
        /// behaviour ("Modifying state during view update").
        func reportFocus(_ focused: Bool) {
            guard parent.isFocused != nil, lastReportedFocus != focused else { return }
            lastReportedFocus = focused
            DispatchQueue.main.async { [weak self] in
                guard let self, let binding = self.parent.isFocused else { return }
                if binding.wrappedValue != focused { binding.wrappedValue = focused }
            }
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            reportFocus(true)
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            reportFocus(false)
        }

        /// Fired after *every* change to the buffer, however the text got
        /// there (hardware keystrokes, the simulator's text injection,
        /// dictation). If the previous change was more than
        /// `staleInterval` ago, everything that was already in the field is
        /// an abandoned partial read: keep only what arrived after the pause.
        ///
        /// Done here rather than in `shouldChangeCharactersIn` because that
        /// delegate isn't called for every insertion path, and rewriting
        /// `text` inside it then returning true would apply a range computed
        /// against the old text. Here the edit has already been applied, so
        /// trimming the old prefix is a plain string operation. The caret is
        /// always at the end (the field is invisible and can't be tapped),
        /// so the old buffer is always a prefix.
        @objc func editingChanged(_ textField: UITextField) {
            let now = CACurrentMediaTime()
            let text = textField.text ?? ""
            if let last = lastChangeAt,
               now - last > HiddenRFIDField.staleInterval,
               lastLength > 0,
               text.count > lastLength {
                textField.text = String(text.dropFirst(lastLength))
            }
            lastChangeAt = now
            lastLength = (textField.text ?? "").count
        }

        @objc func editingDidEndOnExit(_ sender: UITextField) {
            submit(sender)
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            submit(textField)
            return false
        }

        private func submit(_ textField: UITextField) {
            let raw = (textField.text ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            textField.text = ""
            lastChangeAt = nil
            lastLength = 0
            guard !raw.isEmpty else {
                if parent.isActive { textField.becomeFirstResponder() }
                return
            }
            parent.onSubmit(raw)
            // Stay focused so the next card can be read without another tap.
            if parent.isActive { textField.becomeFirstResponder() }
        }
    }
}

final class KioskTextField: UITextField {
    override var canBecomeFirstResponder: Bool { true }
    override func caretRect(for position: UITextPosition) -> CGRect { .zero }
    override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
    // Disable all editing menu actions so the field is truly invisible
    // and cannot be interacted with via long-press.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }
}
