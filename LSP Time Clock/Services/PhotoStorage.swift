import Foundation
import UIKit
import ImageIO

enum PhotoStorage {
    /// Decoded, display-ready thumbnails keyed by file name + pixel size.
    /// File names are UUIDs and never reused for different content, so the
    /// only invalidation needed is on delete.
    nonisolated(unsafe) private static let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        return cache
    }()

    nonisolated static var directory: URL {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let photos = docs.appendingPathComponent("EmployeePhotos", isDirectory: true)
        if !fm.fileExists(atPath: photos.path) {
            try? fm.createDirectory(at: photos, withIntermediateDirectories: true)
        }
        return photos
    }

    nonisolated static func url(for fileName: String) -> URL {
        directory.appendingPathComponent(fileName)
    }

    static func save(_ image: UIImage) throws -> String {
        let normalized = image.normalizedForStorage()
        let fileName = "\(UUID().uuidString).jpg"
        let destination = url(for: fileName)
        guard let data = normalized.jpegData(compressionQuality: 0.82) else {
            throw NSError(
                domain: "PhotoStorage",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not encode JPEG."]
            )
        }
        try data.write(to: destination, options: .atomic)
        return fileName
    }

    static func load(fileName: String) -> UIImage? {
        guard !fileName.isEmpty,
              let data = try? Data(contentsOf: url(for: fileName)) else { return nil }
        return UIImage(data: data)
    }

    /// A downsampled, already-decoded image no larger than `maxPixel` on its
    /// long edge, cached in memory. Use this from views instead of `load`,
    /// which reads and decodes the full-size JPEG on every call.
    nonisolated static func thumbnail(fileName: String, maxPixel: CGFloat) -> UIImage? {
        guard !fileName.isEmpty else { return nil }
        let key = "\(fileName)@\(Int(maxPixel))" as NSString
        if let hit = thumbnailCache.object(forKey: key) { return hit }

        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url(for: fileName) as CFURL, options as CFDictionary) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        let image = UIImage(cgImage: cg)
        thumbnailCache.setObject(image, forKey: key)
        return image
    }

    /// Off-main-thread variant of `thumbnail` for views that load on appear.
    static func loadThumbnail(fileName: String, maxPixel: CGFloat) async -> UIImage? {
        guard !fileName.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) {
            thumbnail(fileName: fileName, maxPixel: maxPixel)
        }.value
    }

    static func delete(fileName: String) {
        guard !fileName.isEmpty else { return }
        try? FileManager.default.removeItem(at: url(for: fileName))
        thumbnailCache.removeAllObjects()
    }
}

private extension UIImage {
    func normalizedForStorage(maxDimension: CGFloat = 1024) -> UIImage {
        let size = self.size
        let longest = max(size.width, size.height)
        let scale = longest > maxDimension ? maxDimension / longest : 1
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            self.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
