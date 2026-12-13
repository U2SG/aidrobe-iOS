import Foundation
import PDFKit

/// Local-only extraction. Never send the PDF binary, render pages, run OCR,
/// or silently truncate text. The UI calls this off the main actor.
public enum AskDocumentReadError: Error, Sendable, Equatable {
    case unsupportedFormat
    case tooLarge
    case unreadablePDF
    case encryptedPDF
    case tooManyPages
    case noPDFText
    case tooMuchText
}

public enum AskDocumentReader {
    public static let maxPDFBytes = 10 * 1024 * 1024

    public static func read(_ url: URL, allowPDF: Bool) throws -> AskTextMaterial {
        let ext = url.pathExtension.lowercased()
        let limit = ext == "pdf" && allowPDF ? maxPDFBytes : AskTextMaterial.maxBytes
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw AskDocumentReadError.tooLarge }
        switch ext {
        case "pdf" where allowPDF:
            return try extractPDFText(bytes)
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

    public static func extractPDFText(_ bytes: Data) throws -> AskTextMaterial {
        guard bytes.count <= maxPDFBytes else { throw AskDocumentReadError.tooLarge }
        guard let document = PDFDocument(data: bytes) else { throw AskDocumentReadError.unreadablePDF }
        guard !document.isEncrypted, !document.isLocked else { throw AskDocumentReadError.encryptedPDF }
        let total = document.pageCount
        guard total > 0 else { throw AskDocumentReadError.unreadablePDF }
        guard total <= AskPDFTextSource.maxPages else { throw AskDocumentReadError.tooManyPages }

        var text = ""
        var pages: [Int] = []
        for index in 0..<total {
            try Task.checkCancellation()
            guard let raw = document.page(at: index)?.string else { continue }
            let pageText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pageText.isEmpty else { continue }
            // PDF text may use form-feed as a separator. Preserve all other
            // visible characters and let the existing UTF-8 validator reject
            // unsupported control characters.
            guard pageText.utf8.count <= AskTextMaterial.maxBytes,
                  pageText.unicodeScalars.count <= AskTextMaterial.maxCharacters else {
                throw AskDocumentReadError.tooMuchText
            }
            let normalized = pageText.replacingOccurrences(of: "\u{000C}", with: "\n")
            text += (pages.isEmpty ? "" : "\n\n") + "[PDF page \(index + 1)]\n" + normalized
            guard text.utf8.count <= AskTextMaterial.maxBytes,
                  text.unicodeScalars.count <= AskTextMaterial.maxCharacters else {
                throw AskDocumentReadError.tooMuchText
            }
            pages.append(index + 1)
        }
        guard !pages.isEmpty else { throw AskDocumentReadError.noPDFText }
        let source = try AskPDFTextSource(totalPages: total, textPages: pages)
        return try AskTextMaterial(bytes: Data(text.utf8), mimeType: "text/plain", pdfTextSource: source)
    }
}
