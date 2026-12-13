import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import AidrobeKit

@Suite struct AskDocumentReaderTests {
    private func pdf(_ pages: [String?]) throws -> Data {
        let buffer = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: buffer as CFMutableData))
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        for text in pages {
            context.beginPDFPage(nil)
            if let text {
                let attributed = NSAttributedString(
                    string: text,
                    attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
                )
                let line = CTLineCreateWithAttributedString(attributed)
                context.textMatrix = .identity
                context.textPosition = CGPoint(x: 30, y: 740)
                CTLineDraw(line, context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return buffer as Data
    }

    @Test func extractsRealPDFTextAndReportsMissingPageCoverage() throws {
        let original = try pdf(["Dress code: dark suit.", nil, "Dinner at 7 pm."])
        let material = try AskDocumentReader.extractPDFText(original)
        let text = String(decoding: material.bytes, as: UTF8.self)
        let source = try #require(material.pdfTextSource)
        #expect(source.totalPages == 3)
        #expect(source.textPages == [1, 3])
        #expect(!source.isComplete)
        #expect(text.contains("[PDF page 1]"))
        #expect(text.contains("Dress code: dark suit."))
        #expect(text.contains("[PDF page 3]"))
        #expect(text.contains("Dinner at 7 pm."))
        #expect(!text.contains("[PDF page 2]"))
        #expect(material.mimeType == "text/plain")
        #expect(material.contentPart["source"]?["value"] == .string(material.bytes.base64EncodedString()))
        #expect(material.contentPart["source"]?["value"] != .string(original.base64EncodedString()))
        #expect(material.contentPart["metadata"]?["aidrobe_pdf_text"] == .object([
            "version": .number(1), "total_pages": .number(3),
            "text_pages": .array([.number(1), .number(3)])
        ]))
    }

    @Test func rejectsEmptyCorruptAndOversizedPDFInsteadOfPretendingToReadThem() throws {
        let blank = try pdf([nil])
        #expect(throws: AskDocumentReadError.noPDFText) { try AskDocumentReader.extractPDFText(blank) }
        #expect(throws: AskDocumentReadError.unreadablePDF) {
            try AskDocumentReader.extractPDFText(Data("not a PDF".utf8))
        }
        let manyPages = try pdf(Array(repeating: "text", count: 21))
        #expect(throws: AskDocumentReadError.tooManyPages) { try AskDocumentReader.extractPDFText(manyPages) }
        #expect(throws: AskDocumentReadError.tooLarge) {
            try AskDocumentReader.extractPDFText(Data(repeating: 0, count: AskDocumentReader.maxPDFBytes + 1))
        }
    }

    @Test func refusesInvalidPDFSourceMetadata() throws {
        #expect(throws: (any Error).self) {
            try AskPDFTextSource(totalPages: 3, textPages: [1, 1])
        }
        #expect(throws: (any Error).self) {
            try AskPDFTextSource(totalPages: 3, textPages: [4])
        }
        let source = try AskPDFTextSource(totalPages: 2, textPages: [1, 2])
        #expect(source.isComplete)
        #expect(throws: (any Error).self) {
            try AskTextMaterial(bytes: Data("text".utf8), mimeType: "text/csv", pdfTextSource: source)
        }
    }
}
