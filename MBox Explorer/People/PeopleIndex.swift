//
//  PeopleIndex.swift
//  MBox Explorer
//
//  Per-contact statistics computed from the loaded emails: how many messages each person sent and received,
//  first and last contact, a monthly timeline, and who emails whom. Pure and synchronous (no AI, no I/O).
//
//  Author: Jordan Koch
//

import Foundation

/// A parsed mailbox: "Alice Example <alice@example.com>" → name "Alice Example", address "alice@example.com".
struct MailAddress: Hashable {
    let name: String
    let address: String
}

/// One contact's numbers.
struct PersonSummary: Identifiable, Hashable {
    let address: String
    var displayName: String
    var sent = 0
    var received = 0
    var firstContact: Date?
    var lastContact: Date?
    /// Messages per month ("2026-11" → count), sent and received together.
    var monthly: [String: Int] = [:]
    /// Who this person emailed, and how often.
    var emailedTo: [String: Int] = [:]
    /// Who emailed this person, and how often.
    var emailedBy: [String: Int] = [:]

    var id: String { address }
    var total: Int { sent + received }
}

/// A directed who-emails-whom edge.
struct CorrespondenceEdge: Hashable {
    let from: String
    let to: String
    let count: Int
}

enum PeopleIndex {
    /// Every mailbox in an address header ("a@example.com, \"B, Example\" <b@example.com>"). Quoted commas are
    /// respected; groups and empty entries are skipped.
    static func addresses(in header: String?) -> [MailAddress] {
        guard let header, !header.isEmpty else { return [] }
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var angle = 0
        for ch in header {
            switch ch {
            case "\"": inQuotes.toggle(); current.append(ch)
            case "<": angle += 1; current.append(ch)
            case ">": angle = max(0, angle - 1); current.append(ch)
            case "," where !inQuotes && angle == 0, ";" where !inQuotes && angle == 0:
                parts.append(current); current = ""
            default: current.append(ch)
            }
        }
        parts.append(current)
        return parts.compactMap(parse)
    }

    static func parse(_ raw: String) -> MailAddress? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let open = s.lastIndex(of: "<"), let close = s.lastIndex(of: ">"), open < close {
            let addr = s[s.index(after: open)..<close].trimmingCharacters(in: .whitespaces).lowercased()
            guard addr.contains("@") else { return nil }
            var name = s[..<open].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 { name = String(name.dropFirst().dropLast()) }
            return MailAddress(name: name.isEmpty ? addr : name, address: addr)
        }
        // Bare address, maybe with a trailing "(Comment Name)".
        let token = s.split(separator: " ").first.map(String.init) ?? s
        guard token.contains("@") else { return nil }
        let addr = token.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'")).lowercased()
        var name = addr
        if let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")"), open < close {
            name = String(s[s.index(after: open)..<close])
        }
        return MailAddress(name: name, address: addr)
    }

    static func monthKey(_ date: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> String {
        let c = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
    }

    /// Everyone who appears in From or To, most active first.
    static func build(from emails: [Email]) -> [PersonSummary] {
        var people: [String: PersonSummary] = [:]

        func touch(_ who: MailAddress, date: Date?) {
            var p = people[who.address] ?? PersonSummary(address: who.address, displayName: who.name)
            if p.displayName == p.address, who.name != who.address { p.displayName = who.name }
            if let date {
                p.firstContact = min(p.firstContact ?? date, date)
                p.lastContact = max(p.lastContact ?? date, date)
                p.monthly[monthKey(date), default: 0] += 1
            }
            people[who.address] = p
        }

        for email in emails {
            let senders = addresses(in: email.from)
            let recipients = addresses(in: email.to)
            for s in senders {
                touch(s, date: email.dateObject)
                people[s.address]?.sent += 1
                for r in recipients where r.address != s.address {
                    people[s.address]?.emailedTo[r.address, default: 0] += 1
                }
            }
            for r in recipients {
                touch(r, date: email.dateObject)
                people[r.address]?.received += 1
                for s in senders where s.address != r.address {
                    people[r.address]?.emailedBy[s.address, default: 0] += 1
                }
            }
        }
        return people.values.sorted { $0.total == $1.total ? $0.address < $1.address : $0.total > $1.total }
    }

    /// Directed edges, heaviest first.
    static func edges(from emails: [Email], limit: Int = 200) -> [CorrespondenceEdge] {
        var counts: [String: Int] = [:]
        for email in emails {
            let senders = addresses(in: email.from)
            for s in senders {
                for r in addresses(in: email.to) where r.address != s.address {
                    counts[s.address + "\u{1F}" + r.address, default: 0] += 1
                }
            }
        }
        return counts.map { key, count in
            let parts = key.components(separatedBy: "\u{1F}")
            return CorrespondenceEdge(from: parts[0], to: parts[1], count: count)
        }
        .sorted { $0.count == $1.count ? ($0.from, $0.to) < ($1.from, $1.to) : $0.count > $1.count }
        .prefix(limit).map { $0 }
    }

    /// The emails that involve `address` (as sender or recipient), newest first.
    static func emails(involving address: String, in emails: [Email]) -> [Email] {
        let target = address.lowercased()
        return emails.filter { email in
            addresses(in: email.from).contains { $0.address == target } || addresses(in: email.to).contains { $0.address == target }
        }
        .sorted { ($0.dateObject ?? .distantPast) > ($1.dateObject ?? .distantPast) }
    }

    /// A continuous month-by-month series from the first to the last active month (gaps filled with 0).
    static func timeline(_ person: PersonSummary) -> [(month: String, count: Int)] {
        guard let first = person.monthly.keys.min(), let last = person.monthly.keys.max(),
              let fy = Int(first.prefix(4)), let fm = Int(first.suffix(2)),
              let ly = Int(last.prefix(4)), let lm = Int(last.suffix(2)) else { return [] }
        var out: [(String, Int)] = []
        var (y, m) = (fy, fm)
        while (y, m) <= (ly, lm), out.count < 600 {
            let key = String(format: "%04d-%02d", y, m)
            out.append((key, person.monthly[key] ?? 0))
            m += 1
            if m > 12 { m = 1; y += 1 }
        }
        return out
    }
}
