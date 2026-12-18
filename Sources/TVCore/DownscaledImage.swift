import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// A picked picture kept small: a 48-megapixel photo would otherwise be decoded at full size wherever it is drawn
/// (a profile avatar, a playlist's artwork).
public enum DownscaledImage {
    /// The picked image's data (JPEG, HEIC, PNG…) as a JPEG no larger than `maxPixels` on its longer side, upright.
    public static func prepare(_ data: Data, maxPixels: Int) -> Data? {
        guard let image = decode(data, maxPixels: maxPixels) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// Decodes image data at most `maxPixels` on its longer side, ready to draw (decoded now, not on first draw).
    public static func decode(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

}
