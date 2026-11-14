import SwiftUI
import UIKit
import ImageIO

/// Off-main, cached thumbnail decoding for staff photos.
///
/// `PhotoStorage.load` is a synchronous, uncached full-size JPEG decode.
/// Calling it from a view body (as the admin avatars used to) re-decodes the
/// photo on every render — every keystroke in a search field, every 30 s
/// ticker. This decodes a thumbnail with ImageIO on a background task once
/// per (file, size bucket) and keeps it in an NSCache, so views only ever
/// read from memory after the first appearance.
///
/// Photo files are never rewritten in place (`PhotoStorage.save` always
/// picks a fresh UUID file name), so the file name is a safe cache key.
@MainActor
enum AvatarThumbnailCache {
    /// Two buckets keep the cache small while staying sharp: list/tile
    /// avatars (up to ~96 pt at 2x) and the larger profile photos.
    nonisolated static let smallPixel: CGFloat = 192
    nonisolated static let largePixel: CGFloat = 480

    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 400
        return c
    }()

    /// The bucket used for an avatar drawn at `pointSize`.
    static func pixelBucket(forPointSize pointSize: CGFloat) -> CGFloat {
        pointSize * 2 > smallPixel ? largePixel : smallPixel
    }

    private static func key(_ fileName: String, _ pixel: CGFloat) -> NSString {
        "\(fileName)@\(Int(pixel))" as NSString
    }

    static func cached(_ fileName: String, maxPixel: CGFloat = smallPixel) -> UIImage? {
        cache.object(forKey: key(fileName, maxPixel))
    }

    static func load(_ fileName: String, maxPixel: CGFloat = smallPixel) async -> UIImage? {
        guard !fileName.isEmpty else { return nil }
        if let hit = cached(fileName, maxPixel: maxPixel) { return hit }
        let url = PhotoStorage.url(for: fileName)
        let decoded = await Task.detached(priority: .utility) {
            decodeThumbnail(at: url, maxPixel: maxPixel)
        }.value
        if let decoded { cache.setObject(decoded, forKey: key(fileName, maxPixel)) }
        return decoded
    }

    nonisolated private static func decodeThumbnail(at url: URL, maxPixel: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
