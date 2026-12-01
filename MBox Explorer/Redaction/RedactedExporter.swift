//
//  RedactedExporter.swift
//  MBox Explorer
//
//  Redacted export to PDF or EML with an audit trail. Each email is reduced to its readable text (attachments are
//  dropped: binary content cannot be redacted, and the audit says how many were removed), PII is redacted with the
//  app's PIIRedactor, and the export folder gets `redaction-audit.json`: what was exported, which rules ran, and
//  per-email counts by PII type. The audit never contains a redacted value; emails are identified by a SHA-256 of
//  their message key. The same summary is recorded in the library database.
//
//  Author: Jordan Koch
//

import Foundation
import AppKit
import CoreText
import CryptoKit

enum RedactedExportFormat: String, CaseIterable, Identifiable, Codable {
    case pdf = "PDF"
    case eml = "EML"
    var id: String { rawValue }
}

struct RedactionAuditEntry: Codable, Equatable {
    let index: Int
    let exportedAs: String
    /// SHA-256 of the message key (Message-ID or content hash): lets an auditor match emails without exposing them.
    let messageKeySHA256: String
    /// Redactions per PII type (type name → count).
    let redactions: [String: Int]
    let attachmentsRemoved: Int
}

struct RedactionAudit: Codable, Equatable {
    let app: String
    let appVersion: String
    let createdAt: Date
    let format: RedactedExportFormat
    let mode: String
    let piiTypes: [String]
    let emailCount: Int
    let redactionCount: Int
    let attachmentsRemoved: Int
    let entries: [RedactionAuditEntry]
}

enum RedactedExporter {
    static let auditFilename = "redaction-audit.json"

    /// The readable text of a message: the text/plain parts of a MIME body (decoded), else the body itself.
    /// Also returns how many attachments the message carried.
    static func readableText(of email: Email) -> (text: String, attachments: Int) {
        let attachments = max(MIMEDecoder.attachments(inBody: email.body).count, email.attachmentCount)
        guard let boundary = MIMEDecoder.detectBoundary(in: email.body) else { return (email.body, attachments) }
        let texts = textParts(email.body, boundary: boundary, depth: 0)
        return (texts.isEmpty ? "" : texts.joined(separator: "\n\n"), attachments)
    }

    private static func textParts(_ body: String, boundary: String, depth: Int) -> [String] {
        guard depth <= MIMEDecoder.maxDepth else { return [] }
        var out: [String] = []
        for part in MIMEDecoder.split(body, boundary: boundary) {
            let (headers, content) = MIMEDecoder.parsePart(part)
            let type = (headers["content-type"] ?? "text/plain").lowercased()
            if type.hasPrefix("multipart/"), let inner = MIMEDecoder.parameter("boundary", in: headers["content-type"] ?? "") {
                let nested = textParts(content, boundary: inner, depth: depth + 1)
                // multipart/alternative: the first readable alternative is enough
                out += type.hasPrefix("multipart/alternative") ? Array(nested.prefix(1)) : nested
                continue
            }
            let disposition = (headers["content-disposition"] ?? "").lowercased()
            guard type.hasPrefix("text/plain") || type.hasPrefix("text/html"), !disposition.hasPrefix("attachment") else { continue }
            let encoding = (headers["content-transfer-encoding"] ?? "7bit").lowercased()
            guard let data = MIMEDecoder.decode(content, encoding: encoding),
                  var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { continue }
            if type.hasPrefix("text/html") { text = AttachmentTextExtractor.stripTags(text) }
            out.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return out
    }

    /// Redaction counts per type for the parts of an email that are exported.
    static func counts(in email: Email, text: String, options: PIIRedactor.RedactionOptions) -> [String: Int] {
        var counts: [String: Int] = [:]
        for field in [email.from, email.to ?? "", email.subject, text] {
            for hit in PIIRedactor.detectPII(in: field, types: options.enabledTypes) {
                counts[hit.type.rawValue, default: 0] += 1
            }
        }
        return counts
    }

    /// The email reduced to redacted readable text (no attachments, no raw MIME).
    static func redacted(_ email: Email, options: PIIRedactor.RedactionOptions) -> (email: Email, counts: [String: Int], attachmentsRemoved: Int) {
        let (text, attachments) = readableText(of: email)
        let plain = Email(id: email.id, from: email.from, to: email.to, subject: email.subject, date: email.date,
                          dateObject: email.dateObject, body: text, messageId: email.messageId)
        var result = PIIRedactor.redactEmail(plain, options: options)
        if attachments > 0 {
            result = Email(id: result.id, from: result.from, to: result.to, subject: result.subject, date: result.date,
                           dateObject: result.dateObject,
                           body: result.body + "\n\n[\(attachments) attachment\(attachments == 1 ? "" : "s") removed by redacted export]",
                           messageId: nil)
        }
        return (result, counts(in: email, text: text, options: options), attachments)
    }

    /// A header value with line breaks removed (no header injection from message content).
    static func headerValue(_ s: String) -> String {
        s.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// RFC 5322 message (UTF-8 text/plain) for a redacted email. The Message-ID is not carried over.
    static func emlData(for email: Email, redactionCount: Int) -> Data {
        var s = ""
        s += "From: \(headerValue(email.from))\r\n"
        if let to = email.to, !to.isEmpty { s += "To: \(headerValue(to))\r\n" }
        s += "Subject: \(headerValue(email.subject))\r\n"
        if !email.date.isEmpty { s += "Date: \(headerValue(email.date))\r\n" }
        s += "X-Redacted-By: MBox Explorer (\(redactionCount) item\(redactionCount == 1 ? "" : "s") redacted)\r\n"
        s += "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n"
        s += email.body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        s += "\r\n"
        return Data(s.utf8)
    }

    /// A paginated US-Letter PDF of the redacted emails (CoreText).
    static func pdfData(for emails: [Email]) -> Data {
        let doc = NSMutableAttributedString()
        let header: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 11)]
        let meta: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.darkGray]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10)]
        for (i, e) in emails.enumerated() {
            doc.append(NSAttributedString(string: (e.subject.isEmpty ? "(no subject)" : e.subject) + "\n", attributes: header))
            doc.append(NSAttributedString(string: "From: \(e.from)\nTo: \(e.to ?? "")\nDate: \(e.date)\n\n", attributes: meta))
            doc.append(NSAttributedString(string: e.body + "\n", attributes: body))
            if i < emails.count - 1 {
                doc.append(NSAttributedString(string: "\n" + String(repeating: "─", count: 40) + "\n\n", attributes: meta))
            }
        }
        let data = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &page, nil) else { return Data() }
        let framesetter = CTFramesetterCreateWithAttributedString(doc)
        var location = 0
        repeat {
            ctx.beginPDFPage(nil)
            let path = CGPath(rect: page.insetBy(dx: 54, dy: 54), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 0), path, nil)
            CTFrameDraw(frame, ctx)
            let visible = CTFrameGetVisibleStringRange(frame)
            ctx.endPDFPage()
            guard visible.length > 0 else { break }
            location += visible.length
        } while location < doc.length
        ctx.closePDF()
        return data as Data
    }

    /// Exports `emails` redacted to `directory` (created if needed) and writes the audit. Returns the audit.
    @discardableResult
    static func export(_ emails: [Email], options: PIIRedactor.RedactionOptions, format: RedactedExportFormat,
                       to directory: URL, library: ArchiveLibrary? = .shared, appVersion: String = AppVersion.short) throws -> RedactionAudit {
        let fm = FileManager.default
        let dir = directory.standardizedFileURL
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var entries: [RedactionAuditEntry] = []
        var redactedEmails: [Email] = []
        var used = Set<String>()
        for (i, email) in emails.enumerated() {
            let r = redacted(email, options: options)
            redactedEmails.append(r.email)
            let total = r.counts.values.reduce(0, +)
            var name = "redacted-emails.pdf"
            if format == .eml {
                let stem = MIMEDecoder.safeFilename(String(format: "%04d %@", i + 1, String(r.email.subject.prefix(60))))
                name = AttachmentManager.uniqueName(stem + ".eml", used: &used)
                let target = dir.appendingPathComponent(name)
                guard target.deletingLastPathComponent().standardizedFileURL.path == dir.path else { continue }
                try emlData(for: r.email, redactionCount: total).write(to: target, options: .atomic)
            }
            let key = ArchiveLibrary.messageKey(for: email)
            entries.append(RedactionAuditEntry(index: i + 1, exportedAs: name,
                                               messageKeySHA256: SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined(),
                                               redactions: r.counts, attachmentsRemoved: r.attachmentsRemoved))
        }
        if format == .pdf {
            try pdfData(for: redactedEmails).write(to: dir.appendingPathComponent("redacted-emails.pdf"), options: .atomic)
        }

        let audit = RedactionAudit(app: "MBox Explorer", appVersion: appVersion, createdAt: Date(), format: format,
                                   mode: options.partialRedaction ? "partial" : "full",
                                   piiTypes: options.enabledTypes.map(\.rawValue).sorted(),
                                   emailCount: entries.count,
                                   redactionCount: entries.reduce(0) { $0 + $1.redactions.values.reduce(0, +) },
                                   attachmentsRemoved: entries.reduce(0) { $0 + $1.attachmentsRemoved },
                                   entries: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let json = try encoder.encode(audit)
        try json.write(to: dir.appendingPathComponent(auditFilename), options: .atomic)
        try library?.recordExportAudit(format: format.rawValue, destination: dir.path, emailCount: audit.emailCount,
                                       redactionCount: audit.redactionCount, detailJSON: String(data: json, encoding: .utf8) ?? "{}")
        return audit
    }
}
