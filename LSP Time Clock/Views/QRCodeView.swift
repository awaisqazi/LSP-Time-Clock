import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins

/// A QR code on a white rounded tile: always dark modules on white with a
/// quiet zone of about two modules, whatever the theme, so phones read it
/// on the green Mural Park ground as well as on Classic cream. The white
/// tile itself carries the quiet zone, so the code can fill most of it.
///
/// `size` is the side of the white tile. Each module is drawn as a whole
/// number of device pixels with no smoothing, so the code stays crisp.
struct QRCodeView: View {
    @Environment(\.displayScale) private var displayScale

    let url: URL
    var size: CGFloat
    var label: String = "QR code: open the shift checklist"

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: max(8, size * 0.06), style: .continuous)
        ZStack {
            tile.fill(Color.white)
            if let code = QRCodeRenderer.code(for: url.absoluteString) {
                let modules = CGFloat(code.modules)
                let scale = max(displayScale, 1)
                // `modules` already includes CoreImage's one-module white
                // border on each side; one more module per side of tile
                // makes about two in all. Whole pixels per module.
                let modulePixels = max(1, floor(size * scale / (modules + 2)))
                let side = modulePixels * modules / scale
                Image(decorative: code.image, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .antialiased(false)
                    .frame(width: side, height: side)
            }
        }
        .frame(width: size, height: size)
        .overlay(tile.stroke(Color.black.opacity(0.1), lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isImage)
    }
}

/// Builds QR images once per string and keeps them.
enum QRCodeRenderer {
    final class Code {
        let image: CGImage
        /// Modules per side in `image` (it is `modules * pixelsPerModule`
        /// pixels wide), including the one-module white border CoreImage
        /// puts around every code.
        let modules: Int

        init(image: CGImage, modules: Int) {
            self.image = image
            self.modules = modules
        }
    }

    /// Whole-number upscale applied when rendering.
    private static let pixelsPerModule: CGFloat = 8
    private static let cache = NSCache<NSString, Code>()
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    static func code(for string: String) -> Code? {
        let key = string as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let modules = Int(output.extent.width.rounded())
        let scaled = output
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: pixelsPerModule, y: pixelsPerModule))
        guard modules > 0, let image = context.createCGImage(scaled, from: scaled.extent) else { return nil }

        let code = Code(image: image, modules: modules)
        cache.setObject(code, forKey: key)
        return code
    }
}
