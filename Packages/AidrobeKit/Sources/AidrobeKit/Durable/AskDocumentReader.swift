import CoreGraphics
import Foundation
import PDFKit
import Vision

/// Local-only bounded text extraction. Original binaries and rendered page images
/// are never sent to the Ask service. The UI calls this off the main actor.
public enum AskDocumentReadError: Error, Sendable, Equatable {
    case unsupportedFormat
    case tooLarge
    case unreadablePDF
    case encryptedPDF
    case tooManyPages
    case tooManyScanPages
    case noPDFText
    case tooMuchText
    case unreadableDOCX
    case unsafeDOCX
    case noDOCXText
}

public enum AskDocumentReader {
    public static let maxPDFBytes = 10 * 1024 * 1024

    public static func read(
        _ url: URL, allowPDF: Bool, allowPDFOCR: Bool = false, allowDOCX: Bool = false
    ) throws -> AskTextMaterial {
        let ext = url.pathExtension.lowercased()
        let isLargeDocument = (ext == "pdf" && allowPDF) || (ext == "docx" && allowDOCX)
        let limit = isLargeDocument ? maxPDFBytes : AskTextMaterial.maxBytes
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw AskDocumentReadError.tooLarge }
        switch ext {
        case "pdf" where allowPDF:
            return try extractPDFText(bytes, allowOCR: allowPDFOCR)
        case "docx" where allowDOCX:
            return try AskDOCXReader.extract(bytes)
        case "txt":
            return try AskTextMaterial(bytes: bytes, mimeType: "text/plain")
        case "md", "markdown":
            return try AskTextMaterial(bytes: bytes, mimeType: "text/markdown")
        case "csv":
            return try AskTextMaterial(bytes: bytes, mimeType: "text/csv")
        default:
            throw AskDocumentReadError.unsupportedFormat
        }
    }

    public static func extractPDFText(_ bytes: Data, allowOCR: Bool = false) throws -> AskTextMaterial {
        guard bytes.count <= maxPDFBytes else { throw AskDocumentReadError.tooLarge }
        guard let document = PDFDocument(data: bytes) else { throw AskDocumentReadError.unreadablePDF }
        guard !document.isEncrypted, !document.isLocked else { throw AskDocumentReadError.encryptedPDF }
        let total = document.pageCount
        guard total > 0 else { throw AskDocumentReadError.unreadablePDF }
        guard total <= AskPDFTextSource.maxPages else { throw AskDocumentReadError.tooManyPages }

        var text = ""
        var native: [Int] = []
        var ocr: [Int] = []
        var scanAttempts = 0
        for index in 0..<total {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { continue }
            var pageText = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var recognized = false
            if pageText.isEmpty && allowOCR {
                scanAttempts += 1
                guard scanAttempts <= AskPDFTextSource.maxOCRPages else {
                    throw AskDocumentReadError.tooManyScanPages
                }
                // Failed or blank OCR remains uncovered. Never silently call it read.
                pageText = (try? recognizePageText(page)) ?? ""
                try Task.checkCancellation()
                recognized = !pageText.isEmpty
            }
            guard !pageText.isEmpty else { continue }
            let normalized = pageText.replacingOccurrences(of: "\u{000C}", with: "\n")
            let label = recognized ? "[PDF page \(index + 1), OCR]" : "[PDF page \(index + 1)]"
            text += (text.isEmpty ? "" : "\n\n") + label + "\n" + normalized
            guard text.utf8.count <= AskTextMaterial.maxBytes,
                  text.unicodeScalars.count <= AskTextMaterial.maxCharacters else {
                throw AskDocumentReadError.tooMuchText
            }
            if recognized { ocr.append(index + 1) } else { native.append(index + 1) }
        }
        guard !native.isEmpty || !ocr.isEmpty else { throw AskDocumentReadError.noPDFText }
        let source = try AskPDFTextSource(totalPages: total, textPages: native, ocrPages: ocr)
        return try AskTextMaterial(bytes: Data(text.utf8), mimeType: "text/plain", pdfTextSource: source)
    }

    private static func recognizePageText(_ page: PDFPage) throws -> String {
        guard let ref = page.pageRef else { return "" }
        let bounds = page.bounds(for: .cropBox)
        let edge = max(bounds.width, bounds.height)
        guard edge.isFinite, edge > 0, bounds.width > 0, bounds.height > 0 else { return "" }
        let scale = 1800 / edge
        let width = max(1, Int((bounds.width * scale).rounded(.up)))
        let height = max(1, Int((bounds.height * scale).rounded(.up)))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return "" }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(rect)
        context.concatenate(ref.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(ref)
        guard let image = context.makeImage() else { return "" }
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let supported = try request.supportedRecognitionLanguages()
        let languages = ["zh-Hans", "en-US"].filter { supported.contains($0) }
        if !languages.isEmpty { request.recognitionLanguages = languages }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        // OCR is best effort, not exact source text. Ignore very low confidence
        // lines, and retain page-level provenance even when others are missed.
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.45 else {
                return nil
            }
            return candidate.string
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
