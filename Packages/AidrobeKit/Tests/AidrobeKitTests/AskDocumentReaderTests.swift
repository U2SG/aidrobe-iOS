import CoreGraphics
import CoreText
import Foundation
import Testing
import ZIPFoundation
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

    private func scannedPDF() throws -> Data {
        let raster = try #require(CGContext(
            data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        raster.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        raster.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 64, nil)
        for (index, text) in ["DRESS CODE", "DARK SUIT"].enumerated() {
            let attr = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ])
            raster.textPosition = CGPoint(x: 90, y: 550 - index * 130)
            CTLineDraw(CTLineCreateWithAttributedString(attr), raster)
        }
        let image = try #require(raster.makeImage())
        let buffer = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: buffer as CFMutableData))
        var box = CGRect(x: 0, y: 0, width: 600, height: 400)
        let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        pdf.beginPDFPage(nil)
        pdf.draw(image, in: box)
        pdf.endPDFPage()
        pdf.beginPDFPage(nil) // deliberately unreadable/blank second page
        pdf.endPDFPage()
        pdf.closePDF()
        return buffer as Data
    }

    @Test func recognizesRasterPDFWithRealVisionAndReportsOCRPageCoverage() throws {
        let bytes = try scannedPDF()
        #expect(throws: AskDocumentReadError.noPDFText) { try AskDocumentReader.extractPDFText(bytes) }
        let material = try AskDocumentReader.extractPDFText(bytes, allowOCR: true)
        let source = try #require(material.pdfTextSource)
        #expect(source.textPages.isEmpty)
        #expect(source.ocrPages == [1])
        #expect(source.totalPages == 2)
        #expect(!source.isComplete)
        let text = String(decoding: material.bytes, as: UTF8.self).uppercased()
        #expect(text.contains("DRESS CODE"))
        #expect(text.contains("DARK SUIT"))
        #expect(text.contains("[PDF PAGE 1, OCR]"))
        #expect(material.contentPart["metadata"]?["aidrobe_pdf_text"]?["ocr_pages"] == .array([.number(1)]))
        #expect(material.bytes != bytes)
    }

    @Test func rejectsMoreThanFourScannedPages() throws {
        let bytes = try pdf([nil, nil, nil, nil, nil])
        #expect(throws: AskDocumentReadError.tooManyScanPages) {
            try AskDocumentReader.extractPDFText(bytes, allowOCR: true)
        }
    }

    private func docx(_ body: String, extra: [(String, String)] = []) throws -> Data {
        let archive = try Archive(accessMode: .create)
        let entries = [
            ("[Content_Types].xml", "<Types/>"),
            ("word/document.xml", body)
        ] + extra
        for (path, text) in entries {
            let bytes = Data(text.utf8)
            try archive.addEntry(
                with: path, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate
            ) { position, size in
                bytes.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return try #require(archive.data)
    }

    private func wordXML(_ body: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        <w:body>\(body)</w:body></w:document>
        """
    }

    @Test func readsWordMainBodyAndTableWithoutHiddenParts() throws {
        let xml = wordXML("""
        <w:p><w:r><w:t>Dress code: </w:t></w:r><w:r><w:t>business casual.</w:t></w:r></w:p>
        <w:tbl><w:tr><w:tc><w:p><w:r><w:t>Time: 19:00</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
        <w:p><w:del><w:r><w:t>DELETED_PRIVATE</w:t></w:r></w:del>
        <w:r><w:object><w:t>EMBEDDED_PRIVATE</w:t></w:object><w:t>Bring a jacket.</w:t></w:r></w:p>
        """)
        let bytes = try docx(xml, extra: [("word/header1.xml", "HEADER_PRIVATE")])
        let material = try AskDOCXReader.extract(bytes)
        let body = String(decoding: material.bytes, as: UTF8.self)
        #expect(body.contains("Dress code: business casual."))
        #expect(body.contains("Time: 19:00"))
        #expect(body.contains("Bring a jacket."))
        #expect(!body.contains("PRIVATE"))
        #expect(material.docxTextSource)
        #expect(material.pdfTextSource == nil)
        #expect(material.contentPart["metadata"]?["aidrobe_docx_text"] == .object([
            "version": .number(1), "coverage": .string("main_document_body")
        ]))
        #expect(material.bytes != bytes)
    }

    @Test func rejectsUnsafeMalformedAndOversizedWordFiles() throws {
        let dtd = try docx("<!DOCTYPE w:document [<!ENTITY a SYSTEM 'file:///private'>]>" + wordXML("<w:p/>"))
        #expect(throws: AskDocumentReadError.unsafeDOCX) { try AskDOCXReader.extract(dtd) }
        let macro = try docx(wordXML("<w:p/>"), extra: [("word/vbaProject.bin", "fake macro")])
        #expect(throws: AskDocumentReadError.unsafeDOCX) { try AskDOCXReader.extract(macro) }
        let alternateEncoding = try docx(wordXML("<w:p/>").replacingOccurrences(of: "UTF-8", with: "ISO-8859-1"))
        #expect(throws: AskDocumentReadError.unsafeDOCX) { try AskDOCXReader.extract(alternateEncoding) }
        let blank = try docx(wordXML("<w:p/>"))
        #expect(throws: AskDocumentReadError.noDOCXText) { try AskDOCXReader.extract(blank) }
        let large = try docx(wordXML("<w:p><w:r><w:t>" + String(repeating: "a", count: 7000) + "</w:t></w:r></w:p>"))
        #expect(throws: AskDocumentReadError.tooMuchText) { try AskDOCXReader.extract(large) }
        let bomb = try docx(wordXML("<w:p><w:r><w:t>" + String(repeating: "a", count: 1024 * 1024) + "</w:t></w:r></w:p>"))
        #expect(throws: AskDocumentReadError.unsafeDOCX) { try AskDOCXReader.extract(bomb) }
        #expect(throws: AskDocumentReadError.unreadableDOCX) { try AskDOCXReader.extract(Data("bad".utf8)) }
    }

}
