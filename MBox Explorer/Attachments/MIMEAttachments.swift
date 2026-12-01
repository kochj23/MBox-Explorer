//
//  MIMEAttachments.swift
//  MBox Explorer
//
//  Decodes attachments from a message's raw MIME body (the parser keeps every line after the headers, so the
//  base64/quoted-printable parts are there) and extracts searchable text from them with the system frameworks:
//  PDFKit for PDFs, Vision OCR for images, NSAttributedString for Word/RTF, and the Office Open XML parts for
//  .docx/.xlsx/.pptx. No third-party code.
//
//  Author: Jordan Koch
//

import Foundation
import PDFKit
import Vision
import AppKit
import ImageIO

/// One attachment decoded from a message.
struct DecodedAttachment: Equatable {
    let filename: String
    let contentType: String
    let data: Data

    /// A filename that is safe to create inside a folder: no path components, no leading dots, no control
    /// characters, never empty. Prevents path traversal when exporting ("../../x" → "x").
    var safeFilename: String { MIMEDecoder.safeFilename(filename) }
}

enum MIMEDecoder {
    /// Largest attachment decoded (bytes, after decoding). Bigger parts are skipped.
    static let maxAttachmentBytes = 25 * 1024 * 1024
    /// Deepest multipart nesting followed.
    static let maxDepth = 6

    /// Attachments in a raw MIME body. Finds the boundary from the body itself (the parser does not keep the
    /// top-level Content-Type header), follows nested multiparts, and decodes base64 / quoted-printable parts that
    /// carry a filename.
    static func attachments(inBody body: String) -> [DecodedAttachment] {
        guard let boundary = detectBoundary(in: body) else { return [] }
        return attachments(in: body, boundary: boundary, depth: 0)
    }

    /// The most frequent "--token" delimiter line that is followed by part headers.
    static func detectBoundary(in body: String) -> String? {
        var counts: [String: Int] = [:]
        let lines = body.components(separatedBy: "\n")
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard line.hasPrefix("--"), line.count > 2, line.count <= 200, !line.contains(" ") else { continue }
            var token = String(line.dropFirst(2))
            if token.hasSuffix("--") { token = String(token.dropLast(2)) }
            guard !token.isEmpty else { continue }
            // A real delimiter is followed by a header line (or closes the multipart).
            let next = i + 1 < lines.count ? lines[i + 1].lowercased() : ""
            if line.hasSuffix("--") || next.hasPrefix("content-") || next.hasPrefix("mime-") {
                counts[token, default: 0] += 1
            }
        }
        return counts.filter { $0.value >= 1 }.max { a, b in a.value == b.value ? a.key.count > b.key.count : a.value < b.value }?.key
    }

    private static func attachments(in body: String, boundary: String, depth: Int) -> [DecodedAttachment] {
        guard depth <= maxDepth else { return [] }
        var results: [DecodedAttachment] = []
        for part in split(body, boundary: boundary) {
            let (headers, content) = parsePart(part)
            let contentType = headers["content-type"] ?? "text/plain"
            let lowerType = contentType.lowercased()
            if lowerType.hasPrefix("multipart/"), let inner = parameter("boundary", in: contentType) {
                results += attachments(in: content, boundary: inner, depth: depth + 1)
                continue
            }
            let disposition = headers["content-disposition"] ?? ""
            guard let filename = parameter("filename", in: disposition) ?? parameter("name", in: contentType),
                  !filename.isEmpty else { continue }
            let encoding = (headers["content-transfer-encoding"] ?? "7bit").lowercased()
            guard let data = decode(content, encoding: encoding), !data.isEmpty, data.count <= maxAttachmentBytes else { continue }
            let mime = contentType.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "application/octet-stream"
            results.append(DecodedAttachment(filename: filename, contentType: mime, data: data))
        }
        return results
    }

    /// The parts between "--boundary" delimiter lines (the preamble and epilogue are dropped).
    static func split(_ body: String, boundary: String) -> [String] {
        let delimiter = "--" + boundary
        var parts: [String] = []
        var current: [Substring] = []
        var inPart = false
        for raw in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.hasSuffix("\r") ? raw.dropLast() : raw
            if line == delimiter + "--" {
                if inPart { parts.append(current.joined(separator: "\n")) }
                inPart = false
                current = []
            } else if line == delimiter {
                if inPart { parts.append(current.joined(separator: "\n")) }
                inPart = true
                current = []
            } else if inPart {
                current.append(line)
            }
        }
        if inPart, !current.isEmpty { parts.append(current.joined(separator: "\n")) }
        return parts
    }

    /// Part headers (lower-cased names, folded lines joined) and the content after the blank line.
    static func parsePart(_ part: String) -> (headers: [String: String], content: String) {
        var headers: [String: String] = [:]
        var lastKey: String?
        let lines = part.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            index += 1
            if line.isEmpty { break }
            if let first = line.first, first == " " || first == "\t", let key = lastKey {
                headers[key, default: ""] += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].lowercased()
                headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                lastKey = key
            }
        }
        return (headers, lines[min(index, lines.count)...].joined(separator: "\n"))
    }

    /// A header parameter (`name="x"`, `filename=x`, or RFC 2231 `filename*=utf-8''x%20y`).
    static func parameter(_ name: String, in header: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let patterns = [
            #"(?i)\b"# + escaped + #"\*=(?:[\w-]*'[\w-]*')?([^;\s]+)"#,
            #"(?i)\b"# + escaped + #"\s*=\s*"([^"]*)""#,
            #"(?i)\b"# + escaped + #"\s*=\s*([^;\s]+)"#,
        ]
        for (i, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)),
                  let range = Range(match.range(at: 1), in: header) else { continue }
            let value = String(header[range])
            return i == 0 ? (value.removingPercentEncoding ?? value) : decodeEncodedWord(value)
        }
        return nil
    }

    /// Decodes an RFC 2047 encoded word (=?utf-8?B?…?= or =?utf-8?Q?…?=); other text is returned as is.
    static func decodeEncodedWord(_ value: String) -> String {
        guard value.hasPrefix("=?"), value.hasSuffix("?="), case let pieces = value.dropFirst(2).dropLast(2).split(separator: "?", maxSplits: 2),
              pieces.count == 3 else { return value }
        let text = String(pieces[2])
        switch pieces[1].uppercased() {
        case "B": return Data(base64Encoded: text, options: .ignoreUnknownCharacters).flatMap { String(data: $0, encoding: .utf8) } ?? value
        case "Q": return quotedPrintable(text.replacingOccurrences(of: "_", with: " ")).flatMap { String(data: $0, encoding: .utf8) } ?? value
        default: return value
        }
    }

    static func decode(_ content: String, encoding: String) -> Data? {
        switch encoding {
        case "base64": return Data(base64Encoded: content, options: .ignoreUnknownCharacters)
        case "quoted-printable": return quotedPrintable(content)
        default: return Data(content.utf8)
        }
    }

    static func quotedPrintable(_ text: String) -> Data? {
        var out = Data()
        let bytes = Array(text.replacingOccurrences(of: "\r\n", with: "\n").utf8)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == UInt8(ascii: "=") {
                if i + 1 < bytes.count, bytes[i + 1] == UInt8(ascii: "\n") { i += 2; continue }   // soft line break
                if i + 2 < bytes.count, let v = UInt8(String(bytes: bytes[(i + 1)...(i + 2)], encoding: .ascii) ?? "", radix: 16) {
                    out.append(v); i += 3; continue
                }
            }
            out.append(b); i += 1
        }
        return out
    }

    /// See `DecodedAttachment.safeFilename`.
    static func safeFilename(_ name: String) -> String {
        let last = name.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        var cleaned = String(last.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != ":" })
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty { cleaned = "attachment" }
        return String(cleaned.prefix(200))
    }
}

/// Text extraction for indexing. Returns nil for types it cannot read.
enum AttachmentTextExtractor {
    /// Longest text kept per attachment.
    static let maxCharacters = 200_000

    static func text(from attachment: DecodedAttachment) -> String? {
        let ext = (attachment.filename as NSString).pathExtension.lowercased()
        let type = attachment.contentType
        let raw: String?
        if type.contains("pdf") || ext == "pdf" {
            raw = PDFDocument(data: attachment.data)?.string
        } else if type.hasPrefix("image/") || ["png", "jpg", "jpeg", "heic", "tif", "tiff", "gif", "bmp"].contains(ext) {
            raw = ocr(attachment.data)
        } else if ext == "docx" || type.contains("wordprocessingml") {
            raw = attributedText(attachment.data, type: .officeOpenXML) ?? officeXMLText(attachment.data, entries: ["word/document.xml"], tag: "w:t")
        } else if ext == "xlsx" || type.contains("spreadsheetml") {
            raw = officeXMLText(attachment.data, entries: ["xl/sharedStrings.xml"], tag: "t")
        } else if ext == "pptx" || type.contains("presentationml") {
            raw = officeXMLText(attachment.data, entries: nil, tag: "a:t", folder: "ppt/slides")
        } else if ext == "doc" || type == "application/msword" {
            raw = attributedText(attachment.data, type: .docFormat)
        } else if ext == "rtf" || type.contains("rtf") {
            raw = attributedText(attachment.data, type: .rtf)
        } else if ext == "html" || ext == "htm" || type == "text/html" {
            raw = String(data: attachment.data, encoding: .utf8).map(stripTags)
        } else if type.hasPrefix("text/") || ["txt", "csv", "md", "json", "xml", "ics", "vcf", "log"].contains(ext) {
            raw = String(data: attachment.data, encoding: .utf8) ?? String(data: attachment.data, encoding: .isoLatin1)
        } else {
            raw = nil
        }
        guard let text = raw?.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(maxCharacters))
    }

    /// On-device OCR (Vision, accurate). Runs synchronously; call off the main thread.
    static func ocr(_ data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func attributedText(_ data: Data, type: NSAttributedString.DocumentType) -> String? {
        (try? NSAttributedString(data: data, options: [.documentType: type], documentAttributes: nil))?.string
    }

    /// Text runs (`<tag>…</tag>`) from XML entries inside an Office Open XML zip. The zip is extracted with
    /// `ditto` into a private temporary folder that is removed afterwards; only the named entries are read.
    static func officeXMLText(_ data: Data, entries: [String]?, tag: String, folder: String? = nil) -> String? {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("mbox-office-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            FilePermissions.restrictDirectory(work.path)
            let zip = work.appendingPathComponent("doc.zip")
            try data.write(to: zip)
            let out = work.appendingPathComponent("x", isDirectory: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", zip.path, out.path]
            p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            var files = (entries ?? []).map { out.appendingPathComponent($0) }
            if let folder {
                let dir = out.appendingPathComponent(folder)
                files += ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.pathExtension == "xml" }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            }
            let outPrefix = out.resolvingSymlinksInPath().path + "/"
            let texts = files.compactMap { url -> String? in
                guard url.resolvingSymlinksInPath().path.hasPrefix(outPrefix),
                      let xml = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                return xmlRuns(xml, tag: tag).joined(separator: " ")
            }
            let joined = texts.joined(separator: "\n")
            return joined.isEmpty ? nil : joined
        } catch {
            return nil
        }
    }

    static func xmlRuns(_ xml: String, tag: String) -> [String] {
        let pattern = "<" + NSRegularExpression.escapedPattern(for: tag) + #"(?:\s[^>]*)?>([^<]*)</"# + NSRegularExpression.escapedPattern(for: tag) + ">"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)).compactMap {
            Range($0.range(at: 1), in: xml).map { unescapeXML(String(xml[$0])) }
        }
    }

    private static func unescapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    static func stripTags(_ html: String) -> String {
        html.replacingOccurrences(of: #"(?is)<(script|style)[^>]*>.*?</\1>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
    }
}
