//
//  ArchiveLibrary.swift
//  MBox Explorer
//
//  The archive library: named archives that point at a file or folder (an .mbox, a folder of .mbox/.eml/.emlx
//  files, or a Gmail Takeout folder or .zip). Re-importing an archive skips files whose size and modification
//  date have not changed and adds only messages it has not stored before (by Message-ID, or a content hash when
//  a message has none). Stored in SQLite next to the vector store (owner-only, like the other email stores).
//
//  Author: Jordan Koch
//

import Foundation
import SQLite3
import CryptoKit

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One archive in the library.
struct LibraryArchive: Identifiable, Hashable {
    let id: String
    var name: String
    let rootPath: String
    let createdAt: Date
    var lastImportAt: Date?
    var messageCount: Int
    var sourceCount: Int
}

/// What an import did.
struct LibraryImportReport: Equatable {
    var filesFound = 0
    var filesUnchanged = 0
    var filesParsed = 0
    var filesFailed = 0
    var messagesSeen = 0
    var newMessages = 0
    var alreadyKnown: Int { messagesSeen - newMessages }

    var summary: String {
        "\(newMessages) new message\(newMessages == 1 ? "" : "s") from \(filesParsed) changed file\(filesParsed == 1 ? "" : "s"); "
            + "\(filesUnchanged) unchanged file\(filesUnchanged == 1 ? "" : "s") skipped, \(alreadyKnown) already in the library"
            + (filesFailed > 0 ? ", \(filesFailed) unreadable" : "") + "."
    }
}

/// A message that appears in more than one archive.
struct CrossArchiveDuplicate: Identifiable, Hashable {
    let messageKey: String
    let subject: String
    let from: String
    let archiveNames: [String]
    var id: String { messageKey }
}

enum LibraryError: LocalizedError, Equatable {
    case notFound(String)
    case invalidRoot(String)
    case database(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let what): return "Not found: \(what)"
        case .invalidRoot(let why): return "That location cannot be used as an archive: \(why)"
        case .database(let why): return "Library database error: \(why)"
        }
    }
}

final class ArchiveLibrary: @unchecked Sendable {
    static let shared = ArchiveLibrary()

    /// File types the library imports.
    static let mailExtensions: Set<String> = ["mbox", "mbx", "eml", "emlx"]

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.mboxexplorer.library")
    let databasePath: String

    /// `directory` defaults to ~/Library/Application Support/MBoxExplorer (tests pass a temporary folder).
    init(directory: URL? = nil) {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MBoxExplorer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FilePermissions.restrictDirectory(dir.path)
        databasePath = dir.appendingPathComponent("library.db").path
        if sqlite3_open(databasePath, &db) == SQLITE_OK {
            FilePermissions.restrictFile(databasePath)   // email bodies: owner-only
        }
        exec("""
        PRAGMA foreign_keys = ON;
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS archives (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, root_path TEXT NOT NULL,
            created_at REAL NOT NULL, last_import_at REAL
        );
        CREATE TABLE IF NOT EXISTS sources (
            archive_id TEXT NOT NULL REFERENCES archives(id) ON DELETE CASCADE,
            path TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL NOT NULL, message_count INTEGER NOT NULL,
            PRIMARY KEY (archive_id, path)
        );
        CREATE TABLE IF NOT EXISTS messages (
            archive_id TEXT NOT NULL REFERENCES archives(id) ON DELETE CASCADE,
            message_key TEXT NOT NULL, source_path TEXT NOT NULL, date_ts REAL,
            subject TEXT, from_address TEXT, email_json BLOB NOT NULL,
            PRIMARY KEY (archive_id, message_key)
        );
        CREATE INDEX IF NOT EXISTS idx_messages_key ON messages(message_key);
        CREATE TABLE IF NOT EXISTS export_audit (
            id INTEGER PRIMARY KEY AUTOINCREMENT, created_at REAL NOT NULL, format TEXT NOT NULL,
            destination TEXT NOT NULL, email_count INTEGER NOT NULL, redaction_count INTEGER NOT NULL,
            detail_json TEXT NOT NULL
        );
        """)
    }

    deinit { sqlite3_close(db) }

    // MARK: - Message identity

    /// The identity used to recognise a message across imports and archives: the Message-ID (case-folded, without
    /// angle brackets) or, when a message has none, a SHA-256 of sender, date, subject and body.
    static func messageKey(for email: Email) -> String {
        if let raw = email.messageId?.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")), !raw.isEmpty {
            return "mid:" + raw.lowercased()
        }
        let material = [email.from, email.date, email.subject, email.body].joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(material.utf8))
        return "sha:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Archives

    @discardableResult
    func createArchive(name: String, root: URL) throws -> LibraryArchive {
        let rootURL = root.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir) else {
            throw LibraryError.invalidRoot("it does not exist")
        }
        if !isDir.boolValue {
            let ext = rootURL.pathExtension.lowercased()
            guard Self.mailExtensions.contains(ext) || ext == "zip" else {
                throw LibraryError.invalidRoot("pick a folder, an .mbox/.eml/.emlx file, or a Takeout .zip")
            }
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let archive = LibraryArchive(id: UUID().uuidString, name: trimmed.isEmpty ? rootURL.lastPathComponent : trimmed,
                                     rootPath: rootURL.path, createdAt: Date(), lastImportAt: nil, messageCount: 0, sourceCount: 0)
        try run("INSERT INTO archives (id, name, root_path, created_at) VALUES (?, ?, ?, ?)",
                [.text(archive.id), .text(archive.name), .text(archive.rootPath), .real(archive.createdAt.timeIntervalSince1970)])
        return archive
    }

    func archives() -> [LibraryArchive] {
        query("""
        SELECT a.id, a.name, a.root_path, a.created_at, a.last_import_at,
               (SELECT COUNT(*) FROM messages m WHERE m.archive_id = a.id),
               (SELECT COUNT(*) FROM sources s WHERE s.archive_id = a.id)
        FROM archives a ORDER BY a.name COLLATE NOCASE
        """, []) { st in
            LibraryArchive(id: Self.text(st, 0), name: Self.text(st, 1), rootPath: Self.text(st, 2),
                           createdAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 3)),
                           lastImportAt: sqlite3_column_type(st, 4) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(st, 4)),
                           messageCount: Int(sqlite3_column_int64(st, 5)), sourceCount: Int(sqlite3_column_int64(st, 6)))
        }
    }

    func archive(id: String) -> LibraryArchive? { archives().first { $0.id == id } }

    func rename(_ id: String, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try run("UPDATE archives SET name = ? WHERE id = ?", [.text(trimmed), .text(id)])
    }

    func removeArchive(_ id: String) throws {
        try run("DELETE FROM archives WHERE id = ?", [.text(id)])
    }

    /// The archive's stored messages, oldest first. IDs are stable across launches (stored with the message).
    func emails(in archiveID: String) -> [Email] {
        let decoder = JSONDecoder()
        return query("SELECT email_json FROM messages WHERE archive_id = ? ORDER BY date_ts", [.text(archiveID)]) { st in
            guard let blob = sqlite3_column_blob(st, 0) else { return nil }
            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(st, 0)))
            return try? decoder.decode(Email.self, from: data)
        }.compactMap { $0 }
    }

    // MARK: - Discovery

    /// Mail files under `root` (or `root` itself), sorted. Symlinks that lead outside the root are ignored, so an
    /// archive can never read files it was not pointed at.
    static func discoverFiles(under root: URL) -> [URL] {
        let rootURL = root.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir) else { return [] }
        if !isDir.boolValue { return [rootURL] }
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        var files: [URL] = []
        let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let url = enumerator?.nextObject() as? URL {
            let resolved = url.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(rootPrefix),
                  (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  mailExtensions.contains(resolved.pathExtension.lowercased()) else { continue }
            files.append(resolved)
        }
        return files.sorted { $0.path < $1.path }
    }

    // MARK: - Incremental import

    /// Imports what is new under the archive's root. Unchanged files (same size and modification date as last
    /// time) are not read; changed and new files are parsed and only unseen messages are stored.
    func importNew(into archiveID: String,
                   parse: (URL) async throws -> [Email] = ArchiveLibrary.parseMailFile,
                   progress: (@Sendable (Double, String) -> Void)? = nil) async throws -> LibraryImportReport {
        guard let archive = archive(id: archiveID) else { throw LibraryError.notFound("archive") }
        var report = LibraryImportReport()
        var files = Self.discoverFiles(under: URL(fileURLWithPath: archive.rootPath))
        var extracted: URL?
        defer { if let extracted { try? FileManager.default.removeItem(at: extracted) } }

        // A Takeout .zip: unchanged → nothing to do; changed → extract once and import the mail files inside.
        if files.count == 1, files[0].pathExtension.lowercased() == "zip" {
            let zip = files[0]
            report.filesFound = 1
            if try isUnchanged(zip, archiveID: archiveID) {
                report.filesUnchanged = 1
                try touch(archiveID)
                return report
            }
            let dir = try Self.extractZip(zip)
            extracted = dir
            files = Self.discoverFiles(under: dir)
            try recordSource(zip, archiveID: archiveID, messageCount: 0)
        } else {
            report.filesFound = files.count
        }

        let known = Set(query("SELECT message_key FROM messages WHERE archive_id = ?", [.text(archiveID)]) { Self.text($0, 0) })
        var seenThisRun = known
        let encoder = JSONEncoder()

        for (index, file) in files.enumerated() {
            progress?(Double(index) / Double(max(1, files.count)), file.lastPathComponent)
            if extracted == nil, try isUnchanged(file, archiveID: archiveID) {
                report.filesUnchanged += 1
                continue
            }
            let emails: [Email]
            do {
                emails = try await parse(file)
            } catch {
                report.filesFailed += 1
                continue
            }
            report.filesParsed += 1
            report.messagesSeen += emails.count
            try transaction {
                for email in emails {
                    let key = Self.messageKey(for: email)
                    guard seenThisRun.insert(key).inserted else { continue }
                    let json = try encoder.encode(email)
                    try run("""
                        INSERT OR IGNORE INTO messages (archive_id, message_key, source_path, date_ts, subject, from_address, email_json)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """, [.text(archiveID), .text(key), .text(file.path),
                              email.dateObject.map { .real($0.timeIntervalSince1970) } ?? .null,
                              .text(email.subject), .text(email.from), .blob(json)])
                    report.newMessages += 1
                }
                if extracted == nil { try recordSource(file, archiveID: archiveID, messageCount: emails.count) }
            }
        }
        try touch(archiveID)
        progress?(1, "Done")
        return report
    }

    /// Parses one mail file with the app's parsers.
    static func parseMailFile(_ url: URL) async throws -> [Email] {
        switch url.pathExtension.lowercased() {
        case "eml": return try await MultiFormatImporter.shared.importEML(at: url)
        case "emlx": return try await MultiFormatImporter.shared.importEMLX(at: url)
        default: return try await MboxParser().parse(fileURL: url)
        }
    }

    /// Extracts a zip into a new private temporary folder with the system `ditto` (which refuses entries that
    /// escape the destination).
    static func extractZip(_ zip: URL) throws -> URL {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("mbox-takeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        FilePermissions.restrictDirectory(dest.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zip.path, dest.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: dest)
            throw LibraryError.invalidRoot("the zip could not be extracted")
        }
        return dest
    }

    private func fileIdentity(_ url: URL) -> (size: Int64, mtime: Double)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else { return nil }
        return (size, mtime)
    }

    private func isUnchanged(_ url: URL, archiveID: String) throws -> Bool {
        guard let identity = fileIdentity(url) else { return false }
        let rows = query("SELECT size, mtime FROM sources WHERE archive_id = ? AND path = ?", [.text(archiveID), .text(url.path)]) { st in
            (sqlite3_column_int64(st, 0), sqlite3_column_double(st, 1))
        }
        guard let row = rows.first else { return false }
        return row.0 == identity.size && abs(row.1 - identity.mtime) < 0.001
    }

    private func recordSource(_ url: URL, archiveID: String, messageCount: Int) throws {
        guard let identity = fileIdentity(url) else { return }
        try run("INSERT OR REPLACE INTO sources (archive_id, path, size, mtime, message_count) VALUES (?, ?, ?, ?, ?)",
                [.text(archiveID), .text(url.path), .int(identity.size), .real(identity.mtime), .int(Int64(messageCount))])
    }

    private func touch(_ archiveID: String) throws {
        try run("UPDATE archives SET last_import_at = ? WHERE id = ?", [.real(Date().timeIntervalSince1970), .text(archiveID)])
    }

    // MARK: - Duplicates across archives

    /// Messages stored in more than one archive (same Message-ID or content hash), most widespread first.
    func crossArchiveDuplicates(limit: Int = 500) -> [CrossArchiveDuplicate] {
        query("""
        SELECT m.message_key, MAX(m.subject), MAX(m.from_address), GROUP_CONCAT(a.name, '\u{1F}')
        FROM messages m JOIN archives a ON a.id = m.archive_id
        GROUP BY m.message_key HAVING COUNT(DISTINCT m.archive_id) > 1
        ORDER BY COUNT(DISTINCT m.archive_id) DESC, MAX(m.date_ts) DESC LIMIT ?
        """, [.int(Int64(limit))]) { st in
            CrossArchiveDuplicate(messageKey: Self.text(st, 0), subject: Self.text(st, 1), from: Self.text(st, 2),
                                  archiveNames: Array(Set(Self.text(st, 3).components(separatedBy: "\u{1F}"))).sorted())
        }
    }

    // MARK: - Export audit trail

    /// Records a redacted export. `detailJSON` holds per-email redaction counts and hashes, never the redacted values.
    func recordExportAudit(format: String, destination: String, emailCount: Int, redactionCount: Int, detailJSON: String) throws {
        try run("""
            INSERT INTO export_audit (created_at, format, destination, email_count, redaction_count, detail_json)
            VALUES (?, ?, ?, ?, ?, ?)
            """, [.real(Date().timeIntervalSince1970), .text(format), .text(destination),
                  .int(Int64(emailCount)), .int(Int64(redactionCount)), .text(detailJSON)])
    }

    struct AuditRow: Identifiable, Hashable {
        let id: Int64
        let createdAt: Date
        let format: String
        let destination: String
        let emailCount: Int
        let redactionCount: Int
    }

    func exportAudits(limit: Int = 100) -> [AuditRow] {
        query("SELECT id, created_at, format, destination, email_count, redaction_count FROM export_audit ORDER BY id DESC LIMIT ?",
              [.int(Int64(limit))]) { st in
            AuditRow(id: sqlite3_column_int64(st, 0), createdAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)),
                     format: Self.text(st, 2), destination: Self.text(st, 3),
                     emailCount: Int(sqlite3_column_int64(st, 4)), redactionCount: Int(sqlite3_column_int64(st, 5)))
        }
    }

    // MARK: - SQLite helpers (all on the serial queue)

    private enum Value { case text(String), int(Int64), real(Double), blob(Data), null }

    private func exec(_ sql: String) {
        queue.sync { _ = sqlite3_exec(db, sql, nil, nil, nil) }
    }

    private func transaction(_ body: () throws -> Void) throws {
        exec("BEGIN")
        do { try body(); exec("COMMIT") } catch { exec("ROLLBACK"); throw error }
    }

    private func bind(_ st: OpaquePointer?, _ values: [Value]) {
        for (i, v) in values.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case .text(let s): sqlite3_bind_text(st, idx, s, -1, SQLITE_TRANSIENT)
            case .int(let n): sqlite3_bind_int64(st, idx, n)
            case .real(let d): sqlite3_bind_double(st, idx, d)
            case .blob(let data): _ = data.withUnsafeBytes { sqlite3_bind_blob(st, idx, $0.baseAddress, Int32(data.count), SQLITE_TRANSIENT) }
            case .null: sqlite3_bind_null(st, idx)
            }
        }
    }

    private func run(_ sql: String, _ values: [Value]) throws {
        try queue.sync {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
                throw LibraryError.database(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(st) }
            bind(st, values)
            guard sqlite3_step(st) == SQLITE_DONE else { throw LibraryError.database(String(cString: sqlite3_errmsg(db))) }
        }
    }

    private func query<T>(_ sql: String, _ values: [Value], _ row: (OpaquePointer?) -> T) -> [T] {
        queue.sync {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(st) }
            bind(st, values)
            var out: [T] = []
            while sqlite3_step(st) == SQLITE_ROW { out.append(row(st)) }
            return out
        }
    }

    private static func text(_ st: OpaquePointer?, _ col: Int32) -> String {
        sqlite3_column_text(st, col).map { String(cString: $0) } ?? ""
    }
}
