import Foundation
import UIKit
import AudioToolbox

/// Sound + haptic cues for the kiosk.
///
/// iPads have no Taptic Engine, so on the studio's kiosk the haptic calls
/// are silent and the *sound* is what tells staff what happened. Each
/// outcome therefore gets its own distinct system sound; haptics are still
/// fired for devices that have them (iPhone).
///
/// Sounds come from the OS's own UI sound set when the file is present and
/// fall back to a stock system sound ID otherwise.
enum Feedback {
    private enum Cue: CaseIterable {
        case cardRecognized, cardUnknown, clockIn, clockOut, warning, error, tap

        /// File in /System/Library/Audio/UISounds, then the fallback ID.
        var source: (file: String?, fallback: SystemSoundID) {
            switch self {
            case .cardRecognized: ("Tock.caf", 1104)
            case .cardUnknown: ("jbl_ambiguous.caf", 1052)
            case .clockIn: ("PaymentReceived.caf", 1054)
            case .clockOut: ("SentMessage.caf", 1001)
            case .warning: ("PINUnexpected.caf", 1073)
            case .error: ("SIMToolkitNegativeACK.caf", 1053)
            case .tap: (nil, 0)
            }
        }
    }

    private static var soundIDs: [Cue: SystemSoundID] = [:]

    private static func play(_ cue: Cue) {
        if let id = soundIDs[cue] {
            if id != 0 { AudioServicesPlaySystemSound(id) }
            return
        }
        let source = cue.source
        var id = source.fallback
        if let file = source.file {
            let url = URL(fileURLWithPath: "/System/Library/Audio/UISounds").appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: url.path) {
                var created: SystemSoundID = 0
                if AudioServicesCreateSystemSoundID(url as CFURL, &created) == kAudioServicesNoError {
                    id = created
                }
            }
        }
        soundIDs[cue] = id
        if id != 0 { AudioServicesPlaySystemSound(id) }
    }

    /// A badge read that matched someone on the roster.
    static func cardRecognized() {
        play(.cardRecognized)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    /// A badge read nobody owns yet (heads to registration). Deliberately a
    /// different sound from a recognised card.
    static func cardUnknown() {
        play(.cardUnknown)
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
    }

    static func clockedIn() {
        play(.clockIn)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func clockedOut() {
        play(.clockOut)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    /// Generic positive outcome (e.g. a correct PIN, a registration).
    static func success() {
        play(.clockIn)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func warning() {
        play(.warning)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    static func error() {
        play(.error)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    static func tap() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}
