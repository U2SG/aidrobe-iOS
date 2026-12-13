import Foundation
import ZIPFoundation

/// Read only the standard main-document XML, without extracting an archive to disk.
enum AskDOCXReader {
    private static let maxEntries = 512
    private static let maxXMLBytes = 1024 * 1024

    static func extract(_ bytes: Data) throws -> AskTextMaterial {
        guard bytes.count <= AskDocumentReader.maxPDFBytes else { throw AskDocumentReadError.tooLarge }
        do {
            let archive = try Archive(data: bytes, accessMode: .read)
            var main: Entry?
            var hasContentTypes = false
            var count = 0
            for entry in archive {
                try Task.checkCancellation()
                count += 1
                guard count <= maxEntries else { throw AskDocumentReadError.unsafeDOCX }
                if entry.path.lowercased() == "word/vbaproject.bin" {
                    throw AskDocumentReadError.unsafeDOCX
                }
                if entry.path == "[Content_Types].xml" {
                    guard !hasContentTypes, entry.type == .file else { throw AskDocumentReadError.unsafeDOCX }
                    hasContentTypes = true
                }
                if entry.path == "word/document.xml" {
                    guard main == nil, entry.type == .file else { throw AskDocumentReadError.unsafeDOCX }
                    main = entry
                }
            }
            guard hasContentTypes, let main else { throw AskDocumentReadError.unreadableDOCX }
            guard main.uncompressedSize <= UInt64(maxXMLBytes) else { throw AskDocumentReadError.unsafeDOCX }
            var xml = Data()
            let crc = try archive.extract(main, bufferSize: 16 * 1024) { chunk in
                try Task.checkCancellation()
                guard chunk.count <= maxXMLBytes - xml.count else { throw AskDocumentReadError.unsafeDOCX }
                xml.append(chunk)
            }
            guard crc == main.checksum, UInt64(xml.count) == main.uncompressedSize,
                  !xml.contains(0), let text = String(data: xml, encoding: .utf8) else {
                throw AskDocumentReadError.unreadableDOCX
            }
            // No DTD, entity declarations or external relationships. Reject
            // them before handing the bounded UTF-8 XML to the system parser.
            guard !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY") else {
                throw AskDocumentReadError.unsafeDOCX
            }
            let xmlText = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
            if xmlText.hasPrefix("<?xml") {
                guard let end = xmlText.range(of: "?>") else { throw AskDocumentReadError.unreadableDOCX }
                let declaration = String(xmlText[..<end.upperBound])
                guard declaration.utf8.count <= 512 else { throw AskDocumentReadError.unsafeDOCX }
                if declaration.range(of: "encoding", options: .caseInsensitive) != nil {
                    guard declaration.range(
                        of: #"encoding\s*=\s*(?:"UTF-8"|'UTF-8')"#,
                        options: [.regularExpression, .caseInsensitive]
                    ) != nil else { throw AskDocumentReadError.unsafeDOCX }
                }
            }
            let delegate = WordBodyParser()
            let parser = XMLParser(data: xml)
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            parser.externalEntityResolvingPolicy = .never
            parser.delegate = delegate
            let parsed = parser.parse()
            if let failure = delegate.failure { throw failure }
            guard parsed, delegate.sawBody else { throw AskDocumentReadError.unreadableDOCX }
            try Task.checkCancellation()
            let body = delegate.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { throw AskDocumentReadError.noDOCXText }
            return try AskTextMaterial(bytes: Data(body.utf8), mimeType: "text/plain", docxTextSource: true)
        } catch let error as AskDocumentReadError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AskDocumentReadError.unreadableDOCX
        }
    }
}

private final class WordBodyParser: NSObject, XMLParserDelegate {
    private let namespaces: Set<String> = [
        "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
        "http://purl.oclc.org/ooxml/wordprocessingml/main",
    ]
    private var depth = 0
    private var nodes = 0
    private var bodyDepth: Int?
    private var skipDepth: Int?
    private var textDepth: Int?
    private var byteCount = 0
    private var charCount = 0
    private(set) var text = ""
    private(set) var sawBody = false
    private(set) var failure: AskDocumentReadError?

    private func stop(_ parser: XMLParser, _ error: AskDocumentReadError) {
        failure = error
        parser.abortParsing()
    }

    private func append(_ value: String, parser: XMLParser) {
        byteCount += value.utf8.count
        charCount += value.unicodeScalars.count
        guard byteCount <= AskTextMaterial.maxBytes, charCount <= AskTextMaterial.maxCharacters else {
            stop(parser, .tooMuchText)
            return
        }
        text += value
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes attributeDict: [String: String]
    ) {
        depth += 1
        nodes += 1
        guard depth <= 128, nodes <= 40_000 else { stop(parser, .unsafeDOCX); return }
        let word = namespaces.contains(namespaceURI ?? "")
        if depth == 1 && (!word || elementName != "document") {
            stop(parser, .unreadableDOCX); return
        }
        if word && elementName == "body" && depth == 2 {
            guard !sawBody else { stop(parser, .unsafeDOCX); return }
            sawBody = true
            bodyDepth = depth
        }
        guard bodyDepth != nil, skipDepth == nil, word else { return }
        // Deleted revisions, textboxes and embedded objects are not main-body text.
        if ["del", "moveFrom", "txbxContent", "object", "drawing", "pict"].contains(elementName) {
            skipDepth = depth
            return
        }
        if elementName == "t" { textDepth = depth }
        else if elementName == "tab" { append("\t", parser: parser) }
        else if elementName == "br" || elementName == "cr" { append("\n", parser: parser) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if textDepth != nil && skipDepth == nil { append(string, parser: parser) }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard textDepth != nil && skipDepth == nil else { return }
        guard let value = String(data: CDATABlock, encoding: .utf8) else {
            stop(parser, .unreadableDOCX)
            return
        }
        append(value, parser: parser)
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?
    ) {
        if textDepth == depth { textDepth = nil }
        if skipDepth == depth { skipDepth = nil }
        else if bodyDepth != nil && skipDepth == nil && namespaces.contains(namespaceURI ?? "") {
            if elementName == "p" { append("\n", parser: parser) }
        }
        if bodyDepth == depth { bodyDepth = nil }
        depth -= 1
    }

    func parser(
        _ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?
    ) -> Data? {
        stop(parser, .unsafeDOCX)
        return nil
    }
}
