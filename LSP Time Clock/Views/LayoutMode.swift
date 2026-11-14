import SwiftUI

/// Which arrangement a screen should use, decided from the space it actually
/// has rather than from size classes.
///
/// On iPad both orientations report a *regular* horizontal size class, so
/// `horizontalSizeClass` can't tell portrait from landscape. `LayoutMode`
/// combines the size class (for iPhone / narrow split-view) with the
/// container's aspect ratio:
///
/// * `.compact`   – compact width, or narrower than `compactWidthLimit`:
///                  a single column.
/// * `.portrait`  – regular width, taller than wide (iPad portrait).
/// * `.landscape` – regular width, at least as wide as tall (iPad landscape).
///
/// Usage:
///
///     LayoutModeReader { mode, size in
///         switch mode {
///         case .landscape: sideBySide
///         case .portrait:  stacked
///         case .compact:   singleColumn
///         }
///     }
///
/// Descendants of a `LayoutModeReader` can also read the value with
/// `@Environment(\.layoutMode)`.
enum LayoutMode: Equatable, Sendable {
    case compact
    case portrait
    case landscape

    /// Below this width a regular-size-class container is still treated as
    /// compact (e.g. a narrow Slide Over / split-view column).
    static let compactWidthLimit: CGFloat = 600

    static func resolve(size: CGSize, horizontalSizeClass: UserInterfaceSizeClass?) -> LayoutMode {
        if horizontalSizeClass == .compact || size.width < compactWidthLimit {
            return .compact
        }
        return size.width >= size.height ? .landscape : .portrait
    }

    var isCompact: Bool { self == .compact }
    var isLandscape: Bool { self == .landscape }
}

/// A `GeometryReader` that hands its content the resolved `LayoutMode` (and
/// the container size) and publishes the mode in the environment.
struct LayoutModeReader<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private let content: (LayoutMode, CGSize) -> Content

    init(@ViewBuilder content: @escaping (LayoutMode, CGSize) -> Content) {
        self.content = content
    }

    var body: some View {
        GeometryReader { geo in
            let mode = LayoutMode.resolve(size: geo.size, horizontalSizeClass: horizontalSizeClass)
            content(mode, geo.size)
                .environment(\.layoutMode, mode)
        }
    }
}

extension EnvironmentValues {
    /// Set by the nearest enclosing `LayoutModeReader`; `.portrait` outside one.
    @Entry var layoutMode: LayoutMode = .portrait
}
