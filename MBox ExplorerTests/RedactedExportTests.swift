//
//  RedactedExportTests.swift
//  MBox ExplorerTests
//
//  Duplicates across library archives, and redacted export to PDF / EML with an audit trail. Invented data only.
//

import XCTest
import PDFKit
@testable import MBox_Explorer

final class CrossArchiveDuplicateTests: XCTestCase {
    func testMessagesInTwoArchivesAreReported() async throws {
        let dir = try MailFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = ArchiveLibrary(directory: dir.appendingPathComponent("store"))
        try MailFixtures.write(MailFixtures.message(1) + MailFixtures.message(2), to: dir.appendingPathComponent("a/inbox.mbox"))
        try MailFixtures.write(MailFixtures.message(2) + MailFixtures.message(3), to: dir.appendingPathComponent("b/old.mbox"))
        let a = try library.createArchive(name: "Laptop", root: dir.appendingPathComponent("a"))
        let b = try library.createArchive(name: "Backup", root: dir.appendingPathComponent("b"))
        _ = try await library.importNew(into: a.id)
        _ = try await library.importNew(into: b.id)
        let dups = library.crossArchiveDuplicates()
        XCTAssertEqual(dups.count, 1)
        XCTAssertEqual(dups.first?.subject, "Message 2")
        XCTAssertEqual(dups.first?.archiveNames, ["Backup", "Laptop"])
    }
}

final class RedactedExportTests: XCTestCase {
    private var dir: URL!
    private var library: ArchiveLibrary!

    override func setUpWithError() throws {
        dir = try MailFixtures.temporaryDirectory()
        library = ArchiveLibrary(directory: dir.appendingPathComponent("store"))
    }

    override func tearDownWithError() throws {
        library = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private let secretPhone = "555-867-5309"
    private let secretCard = "4111 1111 1111 1111"

    private func emails() -> [Email] {
        let body = AttachmentFixtures.mimeBody([("statement.pdf", "application/pdf", AttachmentFixtures.pdf(text: "Card \(secretCard)"))])
            .replacingOccurrences(of: "Hello, see attached.", with: "Call me at \(secretPhone) about card \(secretCard).")
        return [
            Email(from: "Pat <pat@example.com>", to: "lee@example.com", subject: "Billing\nBcc: injected@example.com",
                  date: "Mon, 2 Nov 2026 09:00:00 -0800", body: body, messageId: "<bill-1@example.com>",
                  attachments: [AttachmentInfo(filename: "statement.pdf", contentType: "application/pdf", size: 10)]),
            Email(from: "lee@example.com", to: "pat@example.com", subject: "Re: Billing", date: "Tue, 3 Nov 2026 10:00:00 -0800",
                  body: "Thanks, got it.", messageId: "<bill-2@example.com>"),
        ]
    }

    private var options: PIIRedactor.RedactionOptions {
        var o = PIIRedactor.RedactionOptions()
        o.enabledTypes = [.phone, .creditCard, .email]
        return o
    }

    func testReadableTextDropsRawMIMEAndCountsAttachments() {
        let (text, attachments) = RedactedExporter.readableText(of: emails()[0])
        XCTAssertTrue(text.hasPrefix("Call me at"))
        XCTAssertFalse(text.contains("base64"))
        XCTAssertEqual(attachments, 1)
    }

    func testEMLExportIsRedactedAndHasNoInjectedHeaders() throws {
        let out = dir.appendingPathComponent("eml")
        let audit = try RedactedExporter.export(emails(), options: options, format: .eml, to: out, library: library, appVersion: "test")
        let files = try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
        XCTAssertEqual(files.filter { $0.hasSuffix(".eml") }.count, 2)
        XCTAssertTrue(files.contains(RedactedExporter.auditFilename))
        let first = try String(contentsOf: out.appendingPathComponent(files.first { $0.hasPrefix("0001") }!), encoding: .utf8)
        XCTAssertFalse(first.contains(secretPhone))
        XCTAssertFalse(first.contains("4111"))
        XCTAssertTrue(first.contains("[PHONE-REDACTED]"))
        XCTAssertTrue(first.contains("attachment removed"))
        XCTAssertFalse(first.contains("\r\nBcc:"), "a newline in a header value must not create a header")
        XCTAssertFalse(first.contains("bill-1@example.com"), "the Message-ID is not carried over")
        XCTAssertEqual(audit.emailCount, 2)
        XCTAssertEqual(audit.attachmentsRemoved, 1)
    }

    func testPDFExportContainsRedactedTextOnly() throws {
        let out = dir.appendingPathComponent("pdf")
        try RedactedExporter.export(emails(), options: options, format: .pdf, to: out, library: library, appVersion: "test")
        let pdf = try XCTUnwrap(PDFDocument(url: out.appendingPathComponent("redacted-emails.pdf")))
        let text = pdf.string ?? ""
        XCTAssertTrue(text.contains("Re: Billing"))
        XCTAssertTrue(text.contains("PHONE-REDACTED"))
        XCTAssertFalse(text.contains("867-5309"))
    }

    func testPDFPaginatesLongExports() {
        let long = (1...40).map { i in Email(from: "a@example.com", subject: "S\(i)", date: "d", body: String(repeating: "Line of text. ", count: 200)) }
        let data = RedactedExporter.pdfData(for: long)
        XCTAssertGreaterThan(PDFDocument(data: data)?.pageCount ?? 0, 10)
    }

    func testAuditHasCountsButNeverValuesAndIsRecordedInTheLibrary() throws {
        let out = dir.appendingPathComponent("audit")
        let audit = try RedactedExporter.export(emails(), options: options, format: .pdf, to: out, library: library, appVersion: "test")
        let json = try String(contentsOf: out.appendingPathComponent(RedactedExporter.auditFilename), encoding: .utf8)
        XCTAssertFalse(json.contains(secretPhone))
        XCTAssertFalse(json.contains("4111"))
        XCTAssertFalse(json.contains("pat@example.com"))
        XCTAssertFalse(json.contains("bill-1"), "emails are identified by a hash only")
        XCTAssertEqual(audit.entries[0].redactions[PIIRedactor.PIIType.phone.rawValue], 1)
        XCTAssertEqual(audit.entries[0].messageKeySHA256.count, 64)
        XCTAssertEqual(audit.mode, "full")
        XCTAssertEqual(audit.piiTypes.count, 3)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(RedactionAudit.self, from: Data(json.utf8)).entries, audit.entries)

        let rows = library.exportAudits()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.format, "PDF")
        XCTAssertEqual(rows.first?.redactionCount, audit.redactionCount)
    }

    func testHeaderValueStripsLineBreaks() {
        XCTAssertEqual(RedactedExporter.headerValue("A\r\nBcc: x@example.com"), "A Bcc: x@example.com")
    }
}
