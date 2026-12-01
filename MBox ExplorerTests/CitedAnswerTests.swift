//
//  CitedAnswerTests.swift
//  MBox ExplorerTests
//
//  Cited answers in Ask: numbering, parsing, validation (no invented citations), link rendering, the built-in
//  answer's citations and resolving a citation back to the exact loaded email. All data is invented.
//

import XCTest
import NovaAIKit
@testable import MBox_Explorer

private func source(_ n: Int, uuid: UUID = UUID(), messageId: String? = nil) -> SearchResult {
    SearchResult(emailId: messageId ?? "<m\(n)@example.com>", content: "Body \(n)", from: "user\(n)@example.com",
                 subject: "Subject \(n)", date: "2026-10-0\(n)", snippet: "Snippet \(n)", score: 1, emailUUID: uuid.uuidString)
}

final class CitationEngineTests: XCTestCase {
    func testParsesSingleListAndRangeCitations() {
        XCTAssertEqual(CitationEngine.citedNumbers(in: "Alice agreed [2]. Bob objected [1, 3]. Then [4-5]."), [2, 1, 3, 4, 5])
        XCTAssertEqual(CitationEngine.citedNumbers(in: "Repeated [1][1] and [1]"), [1])
        XCTAssertEqual(CitationEngine.citedNumbers(in: "No citations here."), [])
    }

    func testInvalidCitationsAreDetectedButYearsAreNot() {
        XCTAssertEqual(CitationEngine.invalidNumbers(in: "See [2] and [7].", sourceCount: 3), [7])
        XCTAssertEqual(CitationEngine.invalidNumbers(in: "In [2024] the plan [1] changed.", sourceCount: 3), [])
        XCTAssertEqual(CitationEngine.invalidNumbers(in: "Zero [0].", sourceCount: 3), [0])
    }

    func testValidatorRejectsInventedCitations() {
        let validate = CitationEngine.validator(sourceCount: 2, base: AppAI.validText)
        XCTAssertEqual(try validate("Budget moved to Friday [2]."), "Budget moved to Friday [2].")
        XCTAssertThrowsError(try validate("Budget moved [9].")) { error in
            XCTAssertEqual(error as? CitationError, .inventedCitations([9]))
        }
        XCTAssertThrowsError(try validate("   "))   // base validator still applies
    }

    func testCitationsMapToSourcesInCitationOrder() {
        let sources = [source(1), source(2), source(3)]
        let cites = CitationEngine.citations(in: "First [3], then [1]; bogus [8].", sources: sources)
        XCTAssertEqual(cites.map(\.number), [3, 1])
        XCTAssertEqual(cites.first?.source.subject, "Subject 3")
    }

    func testSegmentsKeepNonCitationBracketsAsText() {
        let segs = CitationEngine.segments("Plan [1] in [2024] ok [1, 2]", sourceCount: 2)
        XCTAssertEqual(segs, [.text("Plan "), .citation(1), .text(" in [2024] ok "), .citation(1), .citation(2)])
    }

    func testLinkedMarkdownOnlyLinksCitations() {
        let md = CitationEngine.linkedMarkdown("See [1] and [evil](https://example.com/x)", sourceCount: 1)
        XCTAssertTrue(md.contains("[[1]](mboxcite://1)"))
        let attributed = CitationEngine.attributedAnswer("See [1] and [evil](https://example.com/x) or www.example.com", sourceCount: 1)
        let links = attributed.runs.compactMap(\.link)
        XCTAssertEqual(links, [URL(string: "mboxcite://1")!], "only the citation is a link; the reply's own link is escaped")
    }

    func testCitationURLParsing() {
        XCTAssertEqual(CitationEngine.number(from: URL(string: "mboxcite://4")!), 4)
        XCTAssertNil(CitationEngine.number(from: URL(string: "https://example.com/4")!))
        XCTAssertNil(CitationEngine.number(from: URL(string: "mboxcite://0")!))
    }

    func testNumberedContextNumbersEverySource() {
        let ctx = CitationEngine.numberedContext([source(1), source(2)])
        XCTAssertTrue(ctx.contains("[1] From: user1@example.com"))
        XCTAssertTrue(ctx.contains("[2] From: user2@example.com"))
        XCTAssertTrue(ctx.contains("Content: Snippet 2"))
        XCTAssertFalse(CitationEngine.numberedContext([source(1)], includeContent: false).contains("Content:"))
    }

    func testBuiltInAnswerCitesItsSources() {
        let sources = (1...7).map { source($0) }
        let answer = CitationEngine.builtInAnswer(sources)
        XCTAssertEqual(CitationEngine.citedNumbers(in: answer), [1, 2, 3, 4, 5])
        XCTAssertTrue(answer.contains("2 more"))
        XCTAssertEqual(CitationEngine.builtInAnswer([]), "No emails matched this question.")
    }

    func testSourcesPerQuestionType() {
        let many = (1...20).map { source($0 % 9 + 1) }
        XCTAssertEqual(LocalLLM.sources(for: .statistics, from: many).count, 5)
        XCTAssertEqual(LocalLLM.sources(for: .summary, from: many).count, 15)
        XCTAssertEqual(LocalLLM.sources(for: .contentSearch, from: many).count, 10)
    }
}

final class EmailLocatorTests: XCTestCase {
    private let emails = [
        Email(from: "a@example.com", subject: "One", date: "d1", body: "x", messageId: "<one@example.com>"),
        Email(from: "b@example.com", subject: "Two", date: "d2", body: "y", messageId: "<two@example.com>"),
    ]

    func testResolvesByUUIDThenMessageIDThenHeaders() {
        let byUUID = SearchResult(emailId: "<other@example.com>", content: "", from: "", subject: "", date: "", snippet: "", score: 0,
                                  emailUUID: emails[1].id.uuidString)
        XCTAssertEqual(EmailLocator.email(for: byUUID, in: emails)?.id, emails[1].id)

        let byMessageID = SearchResult(emailId: "<one@example.com>", content: "", from: "", subject: "", date: "", snippet: "", score: 0)
        XCTAssertEqual(EmailLocator.email(for: byMessageID, in: emails)?.id, emails[0].id)

        let byHeaders = SearchResult(emailId: "", content: "", from: "b@example.com", subject: "Two", date: "d2", snippet: "", score: 0)
        XCTAssertEqual(EmailLocator.email(for: byHeaders, in: emails)?.id, emails[1].id)

        let missing = SearchResult(emailId: "", content: "", from: "z@example.com", subject: "?", date: "", snippet: "", score: 0)
        XCTAssertNil(EmailLocator.email(for: missing, in: emails))
    }

    func testDirectSearchCarriesTheEmailUUID() {
        let results = VectorDatabase.directSearchResults(query: "two", emails: emails)
        XCTAssertEqual(results.first?.emailUUID, emails[1].id.uuidString)
    }
}

@MainActor
final class CitedAskIntegrationTests: XCTestCase {
    private let sources = [source(1), source(2), source(3)]

    func testAIAnswerCarriesItsCitations() async {
        OllamaStubProtocol.script([.text("The budget moved to Friday [2], as Alice confirmed [3].")])
        let result = await LocalLLM().askQuestionRAG("What happened to the budget?", context: sources, ai: AITestKit.ollamaAI())
        XCTAssertTrue(result.usedAI)
        XCTAssertEqual(result.citations.map(\.number), [2, 3])
        XCTAssertTrue(result.promptSent.contains("[1] From: user1@example.com"))
        XCTAssertTrue(result.promptSent.contains("CITATIONS:"))
    }

    func testInventedCitationIsReAskedThenAccepted() async {
        OllamaStubProtocol.script([.text("It moved [9]."), .text("It moved to Friday [1].")])
        let result = await LocalLLM().askQuestionRAG("What moved?", context: sources, ai: AITestKit.ollamaAI())
        XCTAssertTrue(result.usedAI)
        XCTAssertEqual(result.citations.map(\.number), [1])
        XCTAssertEqual(OllamaStubProtocol.chatCalls, 2)
    }

    func testAIOffGivesBuiltInAnswerWithClickableCitations() async {
        let ai = AITestKit.makeAI(NovaAISettings(enabled: false, backend: .ollama), proto: OllamaStubProtocol.self)
        let result = await LocalLLM().askQuestionRAG("Find the plan", context: sources, ai: ai)
        XCTAssertFalse(result.usedAI)
        XCTAssertTrue(result.answer.contains("AI is turned off"))
        XCTAssertEqual(result.citations.map(\.number), [1, 2, 3])
    }

    func testRevealSelectsEmailAndRequestsListView() {
        let vm = MboxViewModel()
        let email = Email(from: "a@example.com", subject: "One", date: "d1", body: "x")
        vm.emails = [email]
        vm.filteredEmails = []
        vm.reveal(email)
        XCTAssertEqual(vm.selectedEmail?.id, email.id)
        XCTAssertEqual(vm.sidebarRequest, .allEmails)
    }
}
