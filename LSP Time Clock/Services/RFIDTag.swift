import Foundation

/// The one place that knows what an RFID badge number looks like.
///
/// Every read from the USB reader (public punch screen, Badge Station) and
/// every tag that arrives through a CSV import goes through `normalize`, so
/// a badge enrolled one way always matches when it is scanned another way.
enum RFIDTag {

    // MARK: - Normalization

    /// Trim surrounding whitespace/newlines and keep only letters, numbers
    /// and hyphens.
    ///
    /// This is byte-for-byte the rule the kiosk has always used (it used to
    /// live as a private `sanitize` in ScanView and BulkOnboardingView). Do
    /// not change it: every tag already stored on the iPad was produced by
    /// it, and for the studio's 10-digit decimal badges it is the identity —
    /// `normalize("0012345678") == "0012345678"`. Changing case, stripping
    /// leading zeros, or narrowing the character set would orphan live
    /// badges.
    static func normalize(_ raw: String) -> String {
        raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    /// True for the `PENDING:<uuid>` placeholder given to staff who have no
    /// badge yet. Normalized reads can never look like this (`:` is
    /// stripped), so a placeholder is never mistaken for a real badge.
    static func isPlaceholder(_ tag: String) -> Bool {
        tag.isEmpty || tag.hasPrefix(Employee.pendingTagPrefix)
    }

    // MARK: - Format heuristic

    enum CharacterClass: Equatable {
        /// Only ASCII 0–9 (the studio's badges).
        case digits
        /// Only ASCII letters.
        case letters
        /// Anything else: letters mixed with digits, hyphens, non-ASCII.
        case mixed
    }

    struct Format: Equatable {
        var length: Int
        var characterClass: CharacterClass

        var description: String {
            switch characterClass {
            case .digits:  "\(length)-digit number"
            case .letters: "\(length)-letter code"
            case .mixed:   "\(length)-character code"
            }
        }
    }

    static func format(of tag: String) -> Format {
        var hasDigit = false
        var hasLetter = false
        var hasOther = false
        for scalar in tag.unicodeScalars {
            switch scalar.value {
            case 0x30...0x39: hasDigit = true
            case 0x41...0x5A, 0x61...0x7A: hasLetter = true
            default: hasOther = true
            }
        }
        let cls: CharacterClass
        if hasOther || (hasDigit && hasLetter) {
            cls = .mixed
        } else if hasLetter {
            cls = .letters
        } else {
            cls = .digits
        }
        return Format(length: tag.count, characterClass: cls)
    }

    /// Fewer real badges than this and the roster can't tell us what
    /// "normal" is, so every read is treated as normal.
    static let minimumSampleForHeuristic = 5

    /// The most common format among the badges already handed out, if one
    /// format clearly dominates (at least half of them). `nil` means "not
    /// enough evidence — don't second-guess any read".
    static func dominantFormat<S: Sequence>(among tags: S) -> Format? where S.Element == String {
        var counts: [Format: Int] = [:]
        var total = 0
        for tag in tags where !isPlaceholder(tag) {
            counts[format(of: tag), default: 0] += 1
            total += 1
        }
        guard total >= minimumSampleForHeuristic,
              let (best, count) = counts.max(by: { $0.value < $1.value }),
              count * 2 >= total else { return nil }
        return best
    }

    enum Assessment: Equatable {
        case normal
        /// `reason` is a short, operator-facing sentence.
        case unusual(reason: String)

        var isUnusual: Bool {
            if case .unusual = self { return true }
            return false
        }
    }

    /// Does a freshly scanned (already normalized) tag look like the others?
    static func assess(_ tag: String, against dominant: Format?) -> Assessment {
        guard let dominant else { return .normal }
        let observed = format(of: tag)
        if observed == dominant { return .normal }

        if dominant.length > 0, observed.length == dominant.length * 2 {
            return .unusual(reason: "This read is twice as long as a normal badge — it may be two reads run together.")
        }
        if observed.length != dominant.length {
            let unit = dominant.characterClass == .digits ? "digits" : "characters"
            return .unusual(reason: "This read is \(observed.length) characters long; your other badges are \(dominant.length) \(unit).")
        }
        return .unusual(reason: "This read contains different characters from your other badges (\(dominant.description)).")
    }
}

extension RFIDTag.Format: Hashable {}
extension RFIDTag.CharacterClass: Hashable {}
