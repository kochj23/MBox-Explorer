//
//  AttachmentSearcher.swift
//  MBox Explorer
//
//  Search inside attachments. Attachments are decoded from each message's MIME body, their text is extracted
//  (PDFKit, Vision OCR, Office/RTF via the system) and stored in a SQLite FTS5 index (attachments.db, owner-only,
//  next to the vector store). The indexed text also feeds the main email search and Ask's index.
//
//  Author: Jordan Koch
//  Date: 2026-01-30
//  Updated: 2026-12-01 - Real extraction: the old version indexed empty data, so it never found anything
//

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A hit inside an attachment.
struct AttachmentSearchResult: Identifiable, Hashable {
    let emailId: UUID
    let filename: String
    let contentType: String
    let emailSubject: String
    let emailFrom: String
    let emailDate: String
    let snippet: String
    let score: Double
    var id: String { emailId.uuidString + "/" + filename }
}

/// SQLite store of extracted attachment text.
final class AttachmentIndex: @unchecked Sendable {
    static let shared = AttachmentIndex()

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.mboxexplorer.attachments")
    let databasePath: String

    init(directory: URL? = nil) {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MBoxExplorer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FilePermissions.restrictDirectory(dir.path)
        databasePath = dir.appendingPathComponent("attachments.db").path
        if sqlite3_open(databasePath, &db) == SQLITE_OK { FilePermissions.restrictFile(databasePath) }
        queue.sync {
            _ = sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS attachment_text (
                email_id TEXT NOT NULL, filename TEXT NOT NULL, content_type TEXT NOT NULL,
                text TEXT NOT NULL, indexed_at REAL NOT NULL, PRIMARY KEY (email_id, filename)
            );
            CREATE TABLE IF NOT EXISTS attachment_seen (email_id TEXT PRIMARY KEY, indexed_at REAL NOT NULL);
            CREATE VIRTUAL TABLE IF NOT EXISTS attachment_fts USING fts5(
                filename, text, content=attachment_text, content_rowid=rowid
            );
            CREATE TRIGGER IF NOT EXISTS attachment_text_ai AFTER INSERT ON attachment_text BEGIN
                INSERT INTO attachment_fts(rowid, filename, text) VALUES (NEW.rowid, NEW.filename, NEW.text);
            END;
            CREATE TRIGGER IF NOT EXISTS attachment_text_ad AFTER DELETE ON attachment_text BEGIN
                INSERT INTO attachment_fts(attachment_fts, rowid, filename, text) VALUES ('delete', OLD.rowid, OLD.filename, OLD.text);
            END;
            """, nil, nil, nil)
        }
    }

    deinit { sqlite3_close(db) }

    /// Emails whose attachments have already been processed (whether or not any text was found).
    func processedEmailIDs() -> Set<UUID> {
        Set(rows("SELECT email_id FROM attachment_seen", []) { UUID(uuidString: Self.col($0, 0)) }.compactMap { $0 })
    }

    func store(emailID: UUID, items: [(filename: String, contentType: String, text: String)]) {
        queue.sync {
            sqlite3_exec(db, "BEGIN", nil, nil, nil)
            exec("DELETE FROM attachment_text WHERE email_id = ?", [emailID.uuidString])
            for item in items {
                exec("INSERT OR REPLACE INTO attachment_text (email_id, filename, content_type, text, indexed_at) VALUES (?, ?, ?, ?, ?)",
                     [emailID.uuidString, item.filename, item.contentType, item.text], real: Date().timeIntervalSince1970)
            }
            exec("INSERT OR REPLACE INTO attachment_seen (email_id, indexed_at) VALUES (?, ?)", [emailID.uuidString], real: Date().timeIntervalSince1970)
            sqlite3_exec(db, "COMMIT", nil, nil, nil)
        }
    }

    /// Indexed attachment text per email (for the main search and Ask's index).
    func texts(for ids: Set<UUID>? = nil) -> [UUID: String] {
        var out: [UUID: String] = [:]
        for (id, text) in rows("SELECT email_id, text FROM attachment_text", [], { (Self.col($0, 0), Self.col($0, 1)) }) {
            guard let uuid = UUID(uuidString: id), ids?.contains(uuid) ?? true else { continue }
            out[uuid, default: ""] += (out[uuid] == nil ? "" : "\n") + text
        }
        return out
    }

    /// Full-text search (FTS5, BM25 ranked). Returns (email id, filename, content type, snippet, rank).
    func search(_ query: String, limit: Int = 200) -> [(UUID, String, String, String, Double)] {
        let terms = query.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count > 1 }
        guard !terms.isEmpty else { return [] }
        // Each term as a quoted prefix query: user input never reaches FTS5 syntax.
        let match = terms.map { "\"\($0)\"*" }.joined(separator: " ")
        return rows("""
            SELECT t.email_id, t.filename, t.content_type, snippet(attachment_fts, 1, '«', '»', '…', 16), bm25(attachment_fts)
            FROM attachment_fts JOIN attachment_text t ON t.rowid = attachment_fts.rowid
            WHERE attachment_fts MATCH ? ORDER BY bm25(attachment_fts) LIMIT \(max(1, limit))
            """, [match]) { st in
            guard let id = UUID(uuidString: Self.col(st, 0)) else { return nil }
            return (id, Self.col(st, 1), Self.col(st, 2), Self.col(st, 3), -sqlite3_column_double(st, 4))
        }.compactMap { $0 }
    }

    func clear() {
        queue.sync { _ = sqlite3_exec(db, "DELETE FROM attachment_text; DELETE FROM attachment_seen;", nil, nil, nil) }
    }

    // MARK: SQLite helpers

    /// Runs on the caller's queue context (callers hold `queue`).
    private func exec(_ sql: String, _ texts: [String], real: Double? = nil) {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        for (i, t) in texts.enumerated() { sqlite3_bind_text(st, Int32(i + 1), t, -1, SQLITE_TRANSIENT) }
        if let real { sqlite3_bind_double(st, Int32(texts.count + 1), real) }
        sqlite3_step(st)
    }

    private func rows<T>(_ sql: String, _ texts: [String], _ map: (OpaquePointer?) -> T) -> [T] {
        queue.sync {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(st) }
            for (i, t) in texts.enumerated() { sqlite3_bind_text(st, Int32(i + 1), t, -1, SQLITE_TRANSIENT) }
            var out: [T] = []
            while sqlite3_step(st) == SQLITE_ROW { out.append(map(st)) }
            return out
        }
    }

    private static func col(_ st: OpaquePointer?, _ i: Int32) -> String {
        sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
    }
}

/// Indexes and searches attachment text for the loaded emails.
@MainActor
final class AttachmentSearcher: ObservableObject {
    static let shared = AttachmentSearcher()

    @Published var isIndexing = false
    @Published var indexProgress: Double = 0
    @Published var indexedAttachments = 0
    @Published var lastSummary = ""

    let index: AttachmentIndex
    private var cancelRequested = false

    init(index: AttachmentIndex = .shared) {
        self.index = index
    }

    func cancel() { cancelRequested = true }

    /// Extracts and stores attachment text for every email not processed before (resumable). Extraction runs off
    /// the main thread. Returns the number of attachments that yielded text.
    @discardableResult
    func indexAttachments(from emails: [Email]) async -> Int {
        let done = index.processedEmailIDs()
        let pending = emails.filter { $0.hasAttachments && !done.contains($0.id) }
        isIndexing = true
        cancelRequested = false
        indexProgress = 0
        var withText = 0
        var processed = 0
        let index = self.index
        for email in pending {
            if cancelRequested { break }
            let body = email.body
            let id = email.id
            let found = await Task.detached(priority: .utility) { () -> Int in
                let items = MIMEDecoder.attachments(inBody: body).compactMap { a -> (filename: String, contentType: String, text: String)? in
                    AttachmentTextExtractor.text(from: a).map { (a.filename, a.contentType, $0) }
                }
                index.store(emailID: id, items: items)
                return items.count
            }.value
            withText += found
            processed += 1
            indexProgress = Double(processed) / Double(max(1, pending.count))
            indexedAttachments += found
        }
        isIndexing = false
        lastSummary = cancelRequested
            ? "Stopped after \(processed) of \(pending.count) emails; run again to continue."
            : "Indexed text from \(withText) attachment\(withText == 1 ? "" : "s") in \(processed) email\(processed == 1 ? "" : "s")."
        return withText
    }

    /// Attachment hits for `query`, limited to the loaded emails.
    func search(query: String, in emails: [Email]) -> [AttachmentSearchResult] {
        let byID = Dictionary(emails.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return index.search(query).compactMap { hit in
            guard let email = byID[hit.0] else { return nil }
            return AttachmentSearchResult(emailId: email.id, filename: hit.1, contentType: hit.2, emailSubject: email.subject,
                                          emailFrom: email.from, emailDate: email.displayDate, snippet: hit.3, score: hit.4)
        }
    }
}
