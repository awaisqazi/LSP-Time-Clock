import SwiftUI
import UIKit
import CoreText
import os

/// Registers the bundled Public Sans variable font (SIL OFL 1.1, see
/// Resources/Fonts/LICENSE-public-sans.txt) and hands out weights of it.
///
/// The Info.plist is generated, so `UIAppFonts` isn't used: the font is
/// registered for this process at launch with
/// `CTFontManagerRegisterFontsForURL`. The file is a single variable font
/// whose default instance is Thin, so weights are requested through the
/// `wght` variation axis rather than by named-instance PostScript names.
///
/// If the file is missing or registration fails, every call falls back to
/// the matching system font weight, so screens still render normally.
nonisolated enum BrandFonts {
    private static let log = Logger(subsystem: "com.fez.LSP-Time-Clock", category: "BrandFonts")

    /// `'wght'` as an OpenType axis tag.
    private static let weightAxis = 0x7767_6874

    private struct State: Sendable {
        var baseName: String?
        var registered = false
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    private static let cache = OSAllocatedUnfairLock(initialState: [String: Font]())

    /// True once Public Sans is registered and usable.
    static var isAvailable: Bool { state.withLock { $0.baseName != nil } }

    /// Call once at launch. Safe to call again (no-op).
    static func register() {
        let already = state.withLock { s -> Bool in
            if s.registered { return true }
            s.registered = true
            return false
        }
        guard !already else { return }

        guard let url = Bundle.main.url(forResource: "PublicSans", withExtension: "ttf")
                ?? Bundle.main.url(forResource: "PublicSans", withExtension: "ttf", subdirectory: "Fonts")
        else {
            log.error("PublicSans.ttf is not in the bundle; using the system font.")
            return
        }

        var error: Unmanaged<CFError>?
        let ok = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        if !ok {
            // "Already registered" is fine (e.g. a second scene); anything
            // else falls back to the system font.
            let cfError = error?.takeRetainedValue()
            let code = cfError.map { CFErrorGetCode($0) } ?? 0
            if code != CTFontManagerError.alreadyRegistered.rawValue {
                log.error("Public Sans registration failed (\(code)); using the system font.")
                return
            }
        }

        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let first = descriptors.first,
              let name = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String,
              UIFont(name: name, size: 12) != nil
        else {
            log.error("Public Sans registered but could not be instantiated; using the system font.")
            return
        }
        state.withLock { $0.baseName = name }
        log.info("Registered Public Sans (\(name)).")
    }

    /// Public Sans at an OpenType weight (100–900), fixed size (kiosk type
    /// is laid out for a fixed-size screen, like the `.system(size:)` fonts
    /// it replaces). Falls back to the system font if unavailable.
    static func font(size: CGFloat, weight: CGFloat) -> Font {
        let key = "\(Int(weight))@\(size)"
        if let hit = cache.withLock({ $0[key] }) { return hit }

        let result: Font
        if let base = state.withLock({ $0.baseName }) {
            let descriptor = UIFontDescriptor(fontAttributes: [
                .name: base,
                UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [weightAxis: weight],
            ])
            result = Font(UIFont(descriptor: descriptor, size: size) as CTFont)
        } else {
            result = .system(size: size, weight: systemWeight(for: weight))
        }
        cache.withLock { $0[key] = result }
        return result
    }

    private static func systemWeight(for weight: CGFloat) -> Font.Weight {
        switch weight {
        case ..<250: .light
        case ..<450: .regular
        case ..<550: .medium
        case ..<650: .semibold
        case ..<750: .bold
        case ..<850: .heavy
        default: .black
        }
    }
}
