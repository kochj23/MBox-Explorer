//
//  AttachmentSearchTests.swift
//  MBox ExplorerTests
//
//  Attachment search: MIME decoding, text extraction (PDFKit, Vision OCR, Office Open XML) and the FTS index.
//  Every fixture is generated here from invented text.
//

import XCTest
import AppKit
import CoreText
@testable import MBox_Explorer

enum AttachmentFixtures {
    static func pdf(text: String) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 18)]))
        ctx.textPosition = CGPoint(x: 72, y: 700)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    static func png(text: String) -> Data {
        let size = NSSize(width: 900, height: 200)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        (text as NSString).draw(at: NSPoint(x: 40, y: 70), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 56), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    static func docx(text: String) throws -> Data {
        let s = NSAttributedString(string: text)
        return try s.data(from: NSRange(location: 0, length: s.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
    }

    static func xlsx(cells: [String]) throws -> Data {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xlsx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let xl = dir.appendingPathComponent("book/xl")
        try FileManager.default.createDirectory(at: xl, withIntermediateDirectories: true)
        let sst = "<?xml version=\"1.0\"?><sst>" + cells.map { "<si><t>\($0)</t></si>" }.joined() + "</sst>"
        try sst.write(to: xl.appendingPathComponent("sharedStrings.xml"), atomically: true, encoding: .utf8)
        let zip = dir.appendingPathComponent("book.xlsx")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", dir.appendingPathComponent("book").path, zip.path]
        try p.run(); p.waitUntilExit()
        return try Data(contentsOf: zip)
    }

    /// A multipart/mixed body (what the parser keeps after the headers) with a nested alternative part.
    static func mimeBody(_ parts: [(filename: String, type: String, data: Data)], qpText: String? = nil) -> String {
        var body = "This is a multi-part message in MIME format.\n\n--OUTER\nContent-Type: multipart/alternative; boundary=\"INNER\"\n\n"
        body += "--INNER\nContent-Type: text/plain; charset=utf-8\n\nHello, see attached.\n--INNER--\n"
        for part in parts {
            let b64 = part.data.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
            body += "--OUTER\nContent-Type: \(part.type); name=\"\(part.filename)\"\nContent-Disposition: attachment;\n filename=\"\(part.filename)\"\nContent-Transfer-Encoding: base64\n\n\(b64)\n"
        }
        if let qpText {
            body += "--OUTER\nContent-Type: text/plain; charset=utf-8\nContent-Disposition: attachment; filename*=utf-8''notes%20q.txt\nContent-Transfer-Encoding: quoted-printable\n\n\(qpText)\n"
        }
        return body + "--OUTER--\n"
    }

    static func email(_ body: String, subject: String = "Docs") -> Email {
        Email(from: "sender@example.com", to: "team@example.com", subject: subject, date: "Mon, 2 Nov 2026 09:00:00 -0800",
              body: body, messageId: "<\(UUID().uuidString)@example.com>",
              attachments: [AttachmentInfo(filename: "x", contentType: "application/pdf", size: 1)])
    }
}

final class MIMEDecoderTests: XCTestCase {
    func testDecodesBase64PartsThroughNestedMultipart() {
        let pdf = AttachmentFixtures.pdf(text: "Quarterly forecast")
        let body = AttachmentFixtures.mimeBody([("report.pdf", "application/pdf", pdf), ("a.txt", "text/plain", Data("plain words".utf8))])
        let found = MIMEDecoder.attachments(inBody: body)
        XCTAssertEqual(found.map(\.filename), ["report.pdf", "a.txt"])
        XCTAssertEqual(found.first?.data, pdf)
        XCTAssertEqual(found.first?.contentType, "application/pdf")
    }

    func testQuotedPrintableAndRFC2231Filename() {
        let body = AttachmentFixtures.mimeBody([], qpText: "Caf=C3=A9 menu=\nsoft break")
        let found = MIMEDecoder.attachments(inBody: body)
        XCTAssertEqual(found.first?.filename, "notes q.txt")
        XCTAssertEqual(String(data: found.first!.data, encoding: .utf8), "Café menusoft break")
    }

    func testEncodedWordFilename() {
        XCTAssertEqual(MIMEDecoder.parameter("filename", in: #"attachment; filename="=?utf-8?B?UmVwb3J0LnBkZg==?=""#), "Report.pdf")
    }

    func testPlainMessageHasNoAttachments() {
        XCTAssertTrue(MIMEDecoder.attachments(inBody: "Just text.\n-- \nSignature").isEmpty)
    }

    func testSafeFilenameBlocksTraversal() {
        XCTAssertEqual(MIMEDecoder.safeFilename("../../etc/passwd"), "passwd")
        XCTAssertEqual(MIMEDecoder.safeFilename("..\\..\\evil.bat"), "evil.bat")
        XCTAssertEqual(MIMEDecoder.safeFilename(".hidden"), "hidden")
        XCTAssertEqual(MIMEDecoder.safeFilename("/"), "attachment")
        XCTAssertEqual(MIMEDecoder.safeFilename("a:b\u{0}.txt"), "ab.txt")
    }

    func testOversizedPartIsSkipped() {
        let big = Data(count: MIMEDecoder.maxAttachmentBytes + 1)
        XCTAssertTrue(MIMEDecoder.attachments(inBody: AttachmentFixtures.mimeBody([("big.bin", "application/octet-stream", big)])).isEmpty)
    }
}

final class AttachmentTextExtractorTests: XCTestCase {
    func testPDFText() {
        let text = AttachmentTextExtractor.text(from: DecodedAttachment(filename: "f.pdf", contentType: "application/pdf",
                                                                        data: AttachmentFixtures.pdf(text: "Quarterly forecast for Example Corp")))
        XCTAssertTrue(text?.contains("Quarterly forecast") == true, text ?? "nil")
    }

    func testImageOCR() {
        let text = AttachmentTextExtractor.text(from: DecodedAttachment(filename: "scan.png", contentType: "image/png",
                                                                        data: AttachmentFixtures.png(text: "INVOICE 4821")))
        XCTAssertTrue(text?.uppercased().contains("INVOICE") == true, text ?? "nil")
    }

    func testWordDocument() throws {
        let text = AttachmentTextExtractor.text(from: DecodedAttachment(filename: "memo.docx", contentType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                                                                        data: try AttachmentFixtures.docx(text: "Offsite agenda draft")))
        XCTAssertTrue(text?.contains("Offsite agenda draft") == true, text ?? "nil")
    }

    func testSpreadsheetSharedStrings() throws {
        let text = AttachmentTextExtractor.text(from: DecodedAttachment(filename: "budget.xlsx", contentType: "application/octet-stream",
                                                                        data: try AttachmentFixtures.xlsx(cells: ["Travel", "Catering &amp; venue"])))
        XCTAssertEqual(text, "Travel Catering & venue")
    }

    func testUnknownBinaryYieldsNothing() {
        XCTAssertNil(AttachmentTextExtractor.text(from: DecodedAttachment(filename: "x.bin", contentType: "application/octet-stream", data: Data([0, 1, 2]))))
    }

    func testHTMLIsStripped() {
        let html = "<html><style>p{}</style><body><p>Hello&nbsp;there</p><script>alert(1)</script></body></html>"
        XCTAssertEqual(AttachmentTextExtractor.text(from: DecodedAttachment(filename: "a.html", contentType: "text/html", data: Data(html.utf8))), "Hello there")
    }
}

@MainActor
final class AttachmentIndexTests: XCTestCase {
    private var dir: URL!
    private var index: AttachmentIndex!

    override func setUpWithError() throws {
        dir = try MailFixtures.temporaryDirectory()
        index = AttachmentIndex(directory: dir)
    }

    override func tearDownWithError() throws {
        index = nil
        try? FileManager.default.removeItem(at: dir)
    }

    func testStoreAndSearchWithPrefixes() {
        let id = UUID()
        index.store(emailID: id, items: [("contract.pdf", "application/pdf", "Master services agreement renewal terms")])
        let hits = index.search("renew agreement")
        XCTAssertEqual(hits.first?.0, id)
        XCTAssertEqual(hits.first?.1, "contract.pdf")
        XCTAssertTrue(hits.first?.3.contains("«") == true, "snippet marks the match")
        XCTAssertEqual(index.processedEmailIDs(), [id])
    }

    func testQuerySyntaxCannotBreakTheIndex() {
        index.store(emailID: UUID(), items: [("a.txt", "text/plain", "alpha beta")])
        XCTAssertTrue(index.search("\" OR * NEAR( ) -- ;").isEmpty)
        XCTAssertEqual(index.search("alpha\"*)").count, 1)
    }

    func testDatabaseIsOwnerOnly() throws {
        let perms = try FileManager.default.attributesOfItem(atPath: index.databasePath)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
    }

    func testSearcherIndexesOnceAndFindsPDFText() async {
        let pdf = AttachmentFixtures.pdf(text: "Warehouse lease schedule")
        let email = AttachmentFixtures.email(AttachmentFixtures.mimeBody([("lease.pdf", "application/pdf", pdf)]), subject: "Lease")
        let plain = Email(from: "x@example.com", subject: "No attachment", date: "d", body: "warehouse")
        let searcher = AttachmentSearcher(index: index)
        let count = await searcher.indexAttachments(from: [email, plain])
        XCTAssertEqual(count, 1)
        let hits = searcher.search(query: "lease schedule", in: [email, plain])
        XCTAssertEqual(hits.map(\.emailSubject), ["Lease"])
        XCTAssertEqual(hits.first?.filename, "lease.pdf")
        let again = await searcher.indexAttachments(from: [email])
        XCTAssertEqual(again, 0, "already processed emails are skipped (resumable)")
    }

    func testMainSearchFindsAttachmentText() async {
        let email = AttachmentFixtures.email(AttachmentFixtures.mimeBody([("memo.txt", "text/plain", Data("zebra crossing permit".utf8))]),
                                             subject: "Permit")
        _ = await AttachmentSearcher(index: index).indexAttachments(from: [email])
        let vm = MboxViewModel()
        vm.attachmentIndex = index
        vm.emails = [email, Email(from: "y@example.com", subject: "Other", date: "d", body: "nothing")]
        vm.refreshAttachmentSearchText()
        vm.searchText = "zebra crossing"
        vm.applyFilters()
        XCTAssertEqual(vm.filteredEmails.map(\.subject), ["Permit"])
    }

    func testExportWritesSanitizedFilesInsideTheFolder() throws {
        let body = AttachmentFixtures.mimeBody([("../../escape.txt", "text/plain", Data("one".utf8)), ("dup.txt", "text/plain", Data("two".utf8))])
        let email = Email(from: "a@example.com", subject: "S", date: "d", body: body,
                          attachments: [AttachmentInfo(filename: "../../escape.txt", contentType: "text/plain", size: 3),
                                        AttachmentInfo(filename: "dup.txt", contentType: "text/plain", size: 3)])
        let infos = AttachmentManager.extractAllAttachments(from: [email, email])
        let out = dir.appendingPathComponent("export", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let written = try AttachmentManager.exportFiles(infos, to: out)
        XCTAssertEqual(written, 4)
        let names = try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
        XCTAssertEqual(names, ["dup 2.txt", "dup.txt", "escape 2.txt", "escape.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.deletingLastPathComponent().appendingPathComponent("escape.txt").path))
    }
}
