//
//  CitedAnswer.swift
//  MBox Explorer
//
//  Cited answers for Ask: the retrieved emails are numbered [1]…[n] in the prompt, the model is told to cite
//  them, and the reply is parsed back into citations that link to the exact emails. Citation numbers the model
//  invents (outside 1…n) are rejected by the validator, so a link always points at an email that was sent.
//
//  Author: Jordan Koch
//

import Foundation

/// One source the answer cites: its [number] in the prompt and the retrieved email.
struct AnswerCitation: Identifiable, Hashable {
    let number: Int
    let source: SearchResult

    var id: Int { number }

    static func == (lhs: AnswerCitation, rhs: AnswerCitation) -> Bool { lhs.number == rhs.number && lhs.source.id == rhs.source.id }
    func hash(into hasher: inout Hasher) { hasher.combine(number); hasher.combine(source.id) }
}

/// A piece of an answer: plain text, or a citation marker that links to source `number`.
enum AnswerSegment: Equatable {
    case text(String)
    case citation(Int)
}

enum CitationEngine {
    /// URL scheme for in-app citation links (`mboxcite://3`). Handled by Ask; never leaves the app.
    static let linkScheme = "mboxcite"

    /// Citation markers: [3], [1, 2], [1-3].
    private static let markerPattern = #"\[(\d{1,3}(?:\s*[,–-]\s*\d{1,3})*)\]"#

    /// The instruction appended to every Ask prompt that has sources.
    static let instruction = """
    CITATIONS: The emails above are numbered [1], [2], … After every statement that uses an email, cite it with \
    its number in square brackets, for example [2] or [1][3]. Only cite numbers that appear above. \
    Do not invent citations.
    """

    /// Numbered context block: "[n] From/Subject/Date/Content" for each source, in order.
    static func numberedContext(_ sources: [SearchResult], contentLimit: Int? = nil, includeContent: Bool = true) -> String {
        sources.enumerated().map { index, s in
            var block = "[\(index + 1)] From: \(s.from)\nSubject: \(s.subject)\nDate: \(s.date)"
            if includeContent {
                let content = contentLimit.map { String(s.snippet.prefix($0)) } ?? s.snippet
                block += "\nContent: \(content)"
            }
            return block + "\n---"
        }.joined(separator: "\n")
    }

    /// Every citation number in `text`, in order of first appearance. Accepts [3], [1, 2], [1][2] and [1-3].
    static func citedNumbers(in text: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: markerPattern) else { return [] }
        let ns = text as NSString
        var seen = Set<Int>(), ordered: [Int] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            for n in expand(ns.substring(with: match.range(at: 1))) where seen.insert(n).inserted {
                ordered.append(n)
            }
        }
        return ordered
    }

    /// "1, 2" → [1, 2]; "1-3" → [1, 2, 3] (ranges are capped at 20 numbers).
    private static func expand(_ list: String) -> [Int] {
        list.split(separator: ",").flatMap { part -> [Int] in
            let bounds = part.split(whereSeparator: { $0 == "-" || $0 == "–" })
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if bounds.count == 2, bounds[0] <= bounds[1], bounds[1] - bounds[0] < 20 { return Array(bounds[0]...bounds[1]) }
            return bounds.count == 1 ? bounds : []
        }
    }

    /// A bracketed number that is plainly not a citation ("[2024]") — years and other large values.
    private static func looksLikeCitation(_ n: Int) -> Bool { n >= 0 && n < 1000 && !(1900...2100).contains(n) }

    /// Citation numbers in `text` that do not match a source (hallucinated). Empty = every citation is real.
    static func invalidNumbers(in text: String, sourceCount: Int) -> [Int] {
        citedNumbers(in: text).filter { looksLikeCitation($0) && ($0 < 1 || $0 > sourceCount) }
    }

    /// The citations an answer actually makes, mapped to their sources (invalid numbers dropped), in citation order.
    static func citations(in answer: String, sources: [SearchResult]) -> [AnswerCitation] {
        citedNumbers(in: answer).compactMap { n in
            n >= 1 && n <= sources.count ? AnswerCitation(number: n, source: sources[n - 1]) : nil
        }
    }

    /// Validator for cited answers: the base checks pass and no citation points at a source that was not sent.
    static func validator(sourceCount: Int,
                          base: @escaping @Sendable (String) throws -> String) -> @Sendable (String) throws -> String {
        { raw in
            let text = try base(raw)
            let invalid = invalidNumbers(in: text, sourceCount: sourceCount)
            if !invalid.isEmpty { throw CitationError.inventedCitations(invalid) }
            return text
        }
    }

    /// Splits an answer into text and citation segments, for rendering clickable [n] markers. Bracketed numbers
    /// that are not a valid source number (e.g. "[2024]") stay text.
    static func segments(_ text: String, sourceCount: Int) -> [AnswerSegment] {
        guard sourceCount > 0, let regex = try? NSRegularExpression(pattern: markerPattern) else { return [.text(text)] }
        let ns = text as NSString
        var out: [AnswerSegment] = []
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let all = expand(ns.substring(with: match.range(at: 1)))
            guard !all.isEmpty, all.allSatisfy({ $0 >= 1 && $0 <= sourceCount }) else { continue }
            if match.range.location > cursor {
                out.append(.text(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))))
            }
            out.append(contentsOf: all.map { .citation($0) })
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length { out.append(.text(ns.substring(from: cursor))) }
        return out
    }

    /// Markdown for display: each [n] becomes a link `[[n]](mboxcite://n)` that Ask resolves to the email. Any
    /// other Markdown link syntax in the reply is escaped, so the only links are citation links.
    static func linkedMarkdown(_ text: String, sourceCount: Int) -> String {
        segments(text, sourceCount: sourceCount).map { segment in
            switch segment {
            case .text(let t): return t.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            case .citation(let n): return "[[\(n)]](\(linkScheme)://\(n))"
            }
        }.joined()
    }

    /// The answer for display: Markdown with each valid [n] as an in-app link. Any other link (including bare URLs
    /// the Markdown parser auto-links) is removed, so text from the model can never open a web page or file.
    static func attributedAnswer(_ text: String, sourceCount: Int) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var attributed = try? AttributedString(markdown: linkedMarkdown(text, sourceCount: sourceCount), options: options) else {
            return AttributedString(text)
        }
        for run in attributed.runs {
            if let link = run.link, link.scheme != linkScheme { attributed[run.range].link = nil }
        }
        return attributed
    }

    /// The source number a citation link points at, or nil if the URL is not a citation link.
    static func number(from url: URL) -> Int? {
        guard url.scheme == linkScheme, let host = url.host, let n = Int(host), n >= 1 else { return nil }
        return n
    }

    /// The built-in (no AI) answer: the top matches, each cited so they are clickable too.
    static func builtInAnswer(_ sources: [SearchResult]) -> String {
        guard !sources.isEmpty else { return "No emails matched this question." }
        var answer = "Found \(sources.count) relevant emails:\n\n"
        for (index, s) in sources.prefix(5).enumerated() {
            answer += "• \(s.subject.isEmpty ? "(no subject)" : s.subject), from \(s.from), \(s.date) [\(index + 1)]\n"
        }
        if sources.count > 5 { answer += "\n…and \(sources.count - 5) more in the sources below." }
        return answer
    }
}

enum CitationError: LocalizedError, Equatable {
    case inventedCitations([Int])

    var errorDescription: String? {
        switch self {
        case .inventedCitations(let numbers):
            return "the reply cites sources that were not provided: \(numbers.prefix(5).map { "[\($0)]" }.joined(separator: ", "))"
        }
    }
}

/// Finds the loaded email a search result came from. The vector store keeps the email's UUID; the direct search
/// and older rows carry the Message-ID, so both are tried, then sender + subject + date.
enum EmailLocator {
    static func email(for source: SearchResult, in emails: [Email]) -> Email? {
        if let uuid = UUID(uuidString: source.emailUUID), let hit = emails.first(where: { $0.id == uuid }) { return hit }
        if let uuid = UUID(uuidString: source.emailId), let hit = emails.first(where: { $0.id == uuid }) { return hit }
        if !source.emailId.isEmpty, let hit = emails.first(where: { $0.messageId == source.emailId }) { return hit }
        return emails.first { $0.from == source.from && $0.subject == source.subject && $0.date == source.date }
    }
}
