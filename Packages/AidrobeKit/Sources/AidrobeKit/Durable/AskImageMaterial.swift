import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A single, downsampled, metadata-free reference image. Never an import.
public struct AskImageMaterial: Sendable, Equatable {
    public static let maxBytes = 96 * 1024
    public static let maxCount = 2
    public static let maxCombinedBytes = 144 * 1024
    public static let maxEdge = 1024
    public static let maxSourceBytes = 20 * 1024 * 1024
    public let jpeg: Data

    public static func prepare(from original: Data, byteLimit: Int = maxBytes) throws -> Self {
        guard (1...maxBytes).contains(byteLimit) else {
            throw DurableError.invalidRequest("Invalid reference image byte limit")
        }
        guard !original.isEmpty, original.count <= maxSourceBytes,
              let source = CGImageSourceCreateWithData(original as CFData, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary), CGImageSourceGetCount(source) == 1 else {
            throw DurableError.invalidRequest("Unsupported or oversized reference photo")
        }
        for edge in [maxEdge, 768, 640, 512] {
            try Task.checkCancellation()
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary), min(thumbnail.width, thumbnail.height) >= 32 else { continue }
            for quality in [0.82, 0.68, 0.52] {
                let output = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(
                    output as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
                ) else { continue }
                // Re-encode pixels only, omitting source EXIF/location metadata.
                CGImageDestinationAddImage(destination, thumbnail, [
                    kCGImageDestinationLossyCompressionQuality: quality
                ] as CFDictionary)
                guard CGImageDestinationFinalize(destination) else { continue }
                let jpeg = output as Data
                if !jpeg.isEmpty, jpeg.count <= byteLimit { return Self(jpeg: jpeg) }
            }
        }
        throw DurableError.invalidRequest("Reference photo cannot fit the supported size")
    }

    public static func validate(_ images: [Self]) throws {
        guard images.count <= maxCount,
              images.reduce(0, { $0 + $1.jpeg.count }) <= maxCombinedBytes,
              Set(images.map(\.jpeg)).count == images.count else {
            throw DurableError.invalidRequest("Too many, duplicate, or oversized reference images")
        }
    }

    private init(jpeg: Data) {
        self.jpeg = jpeg
    }

    public var contentPart: JSONValue {
        .object([
            "type": .string("image"),
            "source": .object([
                "type": .string("data"), "mimeType": .string("image/jpeg"),
                "value": .string(jpeg.base64EncodedString())
            ])
        ])
    }
}
