//
//  ArchiveLibraryTests.swift
//  MBox ExplorerTests
//
//  Archive library + incremental re-import. Every test uses its own temporary folder and an invented mailbox.
//

import XCTest
@testable import MBox_Explorer

enum MailFixtures {
    static func message(_ n: Int, messageId: Bool = true, from: String = "sender@example.com",
                        to: String = "team@example.com", date: String = "Mon, 2 Nov 2026 09:00:00 -0800") -> String {
        var s = "From \(from) Mon Nov  2 09:00:00 2026\n"
        s += "From: \(from)\nTo: \(to)\nSubject: Message \(n)\nDate: \(date)\n"
        if messageId { s += "Message-ID: <msg\(n)@example.com>\n" }
        s += "\nBody of message \(n).\n\n"
        return s
    }

    static func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mbox-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func write(_ text: String, to url: URL, modified: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
    }
}

final class ArchiveLibraryTests: XCTestCase {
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

    private func mailRoot() -> URL { dir.appendingPathComponent("mail", isDirectory: true) }

    func testDatabaseIsOwnerOnly() throws {
        let perms = try FileManager.default.attributesOfItem(atPath: library.databasePath)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
    }

    func testFirstImportStoresEveryMessage() async throws {
        let root = mailRoot()
        try MailFixtures.write((1...3).map { MailFixtures.message($0) }.joined(), to: root.appendingPathComponent("inbox.mbox"))
        let archive = try library.createArchive(name: "Work", root: root)
        let report = try await library.importNew(into: archive.id)
        XCTAssertEqual(report.filesFound, 1)
        XCTAssertEqual(report.filesParsed, 1)
        XCTAssertEqual(report.newMessages, 3)
        XCTAssertEqual(library.archive(id: archive.id)?.messageCount, 3)
        XCTAssertNotNil(library.archive(id: archive.id)?.lastImportAt)
        XCTAssertEqual(library.emails(in: archive.id).map(\.subject).sorted(), ["Message 1", "Message 2", "Message 3"])
    }

    func testReimportSkipsUnchangedFilesWithoutParsing() async throws {
        let root = mailRoot()
        try MailFixtures.write(MailFixtures.message(1), to: root.appendingPathComponent("a.mbox"))
        let archive = try library.createArchive(name: "A", root: root)
        _ = try await library.importNew(into: archive.id)
        var parsed: [URL] = []
        let report = try await library.importNew(into: archive.id, parse: { url in parsed.append(url); return [] })
        XCTAssertTrue(parsed.isEmpty, "an unchanged file is not read again")
        XCTAssertEqual(report.filesUnchanged, 1)
        XCTAssertEqual(report.newMessages, 0)
    }

    func testAppendedMessagesAreTheOnlyOnesAdded() async throws {
        let root = mailRoot()
        let mbox = root.appendingPathComponent("inbox.mbox")
        try MailFixtures.write(MailFixtures.message(1) + MailFixtures.message(2), to: mbox, modified: Date(timeIntervalSince1970: 1_700_000_000))
        let archive = try library.createArchive(name: "Inbox", root: root)
        _ = try await library.importNew(into: archive.id)
        let firstIDs = Set(library.emails(in: archive.id).map(\.id))

        try MailFixtures.write(MailFixtures.message(1) + MailFixtures.message(2) + MailFixtures.message(3), to: mbox,
                               modified: Date(timeIntervalSince1970: 1_700_000_500))
        try MailFixtures.write(MailFixtures.message(4).components(separatedBy: "\n").dropFirst().joined(separator: "\n"),
                               to: root.appendingPathComponent("loose/one.eml"))
        let report = try await library.importNew(into: archive.id)
        XCTAssertEqual(report.newMessages, 2)
        XCTAssertEqual(report.alreadyKnown, 2)
        let emails = library.emails(in: archive.id)
        XCTAssertEqual(emails.count, 4)
        XCTAssertTrue(firstIDs.isSubset(of: Set(emails.map(\.id))), "stored messages keep their IDs across imports")
    }

    func testSameMessageInTwoFilesIsStoredOnce() async throws {
        let root = mailRoot()
        try MailFixtures.write(MailFixtures.message(1), to: root.appendingPathComponent("a.mbox"))
        try MailFixtures.write(MailFixtures.message(1) + MailFixtures.message(2), to: root.appendingPathComponent("b.mbox"))
        let archive = try library.createArchive(name: "Dupes", root: root)
        let report = try await library.importNew(into: archive.id)
        XCTAssertEqual(report.messagesSeen, 3)
        XCTAssertEqual(report.newMessages, 2)
    }

    func testMessageKeyUsesMessageIDOrAContentHash() {
        let a = Email(from: "x@example.com", subject: "S", date: "d", body: "b", messageId: "<ABC@Example.com>")
        let b = Email(from: "y@example.com", subject: "T", date: "e", body: "c", messageId: "abc@example.com")
        XCTAssertEqual(ArchiveLibrary.messageKey(for: a), ArchiveLibrary.messageKey(for: b))
        let c = Email(from: "x@example.com", subject: "S", date: "d", body: "b")
        let d = Email(from: "x@example.com", subject: "S", date: "d", body: "b")
        let e = Email(from: "x@example.com", subject: "S", date: "d", body: "different")
        XCTAssertTrue(ArchiveLibrary.messageKey(for: c).hasPrefix("sha:"))
        XCTAssertEqual(ArchiveLibrary.messageKey(for: c), ArchiveLibrary.messageKey(for: d))
        XCTAssertNotEqual(ArchiveLibrary.messageKey(for: c), ArchiveLibrary.messageKey(for: e))
    }

    func testDiscoveryIgnoresSymlinksThatLeaveTheRoot() throws {
        let root = mailRoot()
        let outside = dir.appendingPathComponent("outside/secret.mbox")
        try MailFixtures.write(MailFixtures.message(9), to: outside)
        try MailFixtures.write(MailFixtures.message(1), to: root.appendingPathComponent("in.mbox"))
        try MailFixtures.write("not mail", to: root.appendingPathComponent("notes.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.mbox"), withDestinationURL: outside)
        let found = ArchiveLibrary.discoverFiles(under: root).map(\.lastPathComponent)
        XCTAssertEqual(found, ["in.mbox"])
    }

    func testCreateArchiveValidatesTheRoot() throws {
        XCTAssertThrowsError(try library.createArchive(name: "x", root: dir.appendingPathComponent("missing")))
        let txt = dir.appendingPathComponent("notes.txt")
        try MailFixtures.write("hello", to: txt)
        XCTAssertThrowsError(try library.createArchive(name: "x", root: txt))
        let named = try library.createArchive(name: "   ", root: dir)
        XCTAssertEqual(named.name, dir.lastPathComponent, "a blank name falls back to the folder name")
    }

    func testGmailTakeoutZipImportsAndIsSkippedWhenUnchanged() async throws {
        let takeout = dir.appendingPathComponent("export/Takeout/Mail", isDirectory: true)
        try MailFixtures.write(MailFixtures.message(1) + MailFixtures.message(2, messageId: false),
                               to: takeout.appendingPathComponent("All mail Including Spam and Trash.mbox"))
        let zip = dir.appendingPathComponent("takeout.zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", dir.appendingPathComponent("export").path, zip.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        let archive = try library.createArchive(name: "Gmail", root: zip)
        let first = try await library.importNew(into: archive.id)
        XCTAssertEqual(first.newMessages, 2)
        let second = try await library.importNew(into: archive.id)
        XCTAssertEqual(second.filesUnchanged, 1)
        XCTAssertEqual(second.newMessages, 0)
    }

    func testRemoveArchiveDeletesItsMessages() async throws {
        let root = mailRoot()
        try MailFixtures.write(MailFixtures.message(1), to: root.appendingPathComponent("a.mbox"))
        let archive = try library.createArchive(name: "Gone", root: root)
        _ = try await library.importNew(into: archive.id)
        try library.removeArchive(archive.id)
        XCTAssertNil(library.archive(id: archive.id))
        XCTAssertTrue(library.emails(in: archive.id).isEmpty)
    }

    func testReportSummaryWording() {
        var r = LibraryImportReport()
        r.filesParsed = 1; r.filesUnchanged = 2; r.messagesSeen = 5; r.newMessages = 1
        XCTAssertEqual(r.summary, "1 new message from 1 changed file; 2 unchanged files skipped, 4 already in the library.")
    }

    @MainActor
    func testOpeningAnArchiveLoadsItsEmails() async throws {
        let root = mailRoot()
        try MailFixtures.write(MailFixtures.message(1) + MailFixtures.message(2), to: root.appendingPathComponent("a.mbox"))
        let archive = try library.createArchive(name: "Open me", root: root)
        _ = try await library.importNew(into: archive.id)
        let vm = MboxViewModel()
        vm.loadArchive(library.archive(id: archive.id)!, emails: library.emails(in: archive.id))
        XCTAssertEqual(vm.emails.count, 2)
        XCTAssertEqual(vm.filteredEmails.count, 2)
        XCTAssertEqual(vm.currentArchive?.name, "Open me")
    }
}
