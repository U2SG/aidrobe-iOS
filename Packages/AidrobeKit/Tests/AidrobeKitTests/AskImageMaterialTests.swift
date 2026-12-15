import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AidrobeKit

func referencePhotoFixture(alternate: Bool = false) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: 1536, height: 1152, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(red: alternate ? 0.85 : 0.1, green: 0.16, blue: 0.3, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 1536, height: 1152))
    context.setFillColor(red: 0.7, green: 0.62, blue: 0.47, alpha: 1)
    context.fill(CGRect(x: 768, y: 0, width: 768, height: 1152))
    let image = try #require(context.makeImage())
    let buffer = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(
        buffer as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
    ))
    CGImageDestinationAddImage(destination, image, [
        kCGImageDestinationLossyCompressionQuality: 0.9,
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "PRIVATE_TEST_EXIF"]
    ] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return buffer as Data
}

@Suite struct AskImageMaterialTests {
    @Test func preparesBoundedPixelsWithoutPrivateEXIF() throws {
        let original = try referencePhotoFixture()
        let material = try AskImageMaterial.prepare(from: original)
        #expect(material.jpeg.count <= AskImageMaterial.maxBytes)
        let source = try #require(CGImageSourceCreateWithData(material.jpeg as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(max(decoded.width, decoded.height) <= AskImageMaterial.maxEdge)
        #expect(min(decoded.width, decoded.height) >= 32)
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifUserComment] == nil)
        #expect(material.contentPart["type"] == .string("image"))
        #expect(material.contentPart["source"]?["value"] == .string(material.jpeg.base64EncodedString()))
        #expect(material.jpeg != original)
    }

    @Test func allowsTwoDistinctPhotosWithinCombinedBudgetAndRejectsDuplicates() throws {
        let first = try AskImageMaterial.prepare(from: referencePhotoFixture())
        let second = try AskImageMaterial.prepare(
            from: referencePhotoFixture(alternate: true), byteLimit: 48 * 1024
        )
        #expect(first.jpeg != second.jpeg)
        #expect(second.jpeg.count <= 48 * 1024)
        try AskImageMaterial.validate([first, second])
        #expect(throws: (any Error).self) { try AskImageMaterial.validate([first, first]) }
        #expect(throws: (any Error).self) { try AskImageMaterial.validate([first, second, first]) }
        #expect(throws: (any Error).self) {
            try AskImageMaterial.prepare(from: referencePhotoFixture(), byteLimit: 0)
        }
    }

    @Test func rejectsInvalidOrOversizedSource() {
        #expect(throws: (any Error).self) {
            try AskImageMaterial.prepare(from: Data("not a photo".utf8))
        }
        #expect(throws: (any Error).self) {
            try AskImageMaterial.prepare(from: Data(repeating: 0, count: AskImageMaterial.maxSourceBytes + 1))
        }
    }
}
