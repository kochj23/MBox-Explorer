//
//  PeopleIndexTests.swift
//  MBox ExplorerTests
//
//  People view: address parsing, per-contact counts, first/last contact, monthly timeline, who-emails-whom.
//

import XCTest
import SwiftUI
@testable import MBox_Explorer

final class PeopleIndexTests: XCTestCase {
    private func date(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        return f.date(from: s + "T12:00:00Z")!
    }

    private func mail(_ from: String, _ to: String, _ day: String, _ subject: String = "Hi") -> Email {
        Email(from: from, to: to, subject: subject, date: day, dateObject: date(day), body: "b")
    }

    func testParsesNamesQuotedCommasAndBareAddresses() {
        let list = PeopleIndex.addresses(in: #""Doe, Alex" <Alex@Example.com>, sam@example.com (Sam Q), Pat <pat@example.org>; nobody"#)
        XCTAssertEqual(list.map(\.address), ["alex@example.com", "sam@example.com", "pat@example.org"])
        XCTAssertEqual(list.map(\.name), ["Doe, Alex", "Sam Q", "Pat"])
        XCTAssertTrue(PeopleIndex.addresses(in: nil).isEmpty)
        XCTAssertTrue(PeopleIndex.addresses(in: "undisclosed-recipients:;").isEmpty)
    }

    func testCountsFirstLastAndCorrespondents() {
        let emails = [
            mail("Alex <alex@example.com>", "sam@example.com, pat@example.com", "2026-01-15"),
            mail("sam@example.com", "Alex <alex@example.com>", "2026-03-02"),
            mail("alex@example.com", "sam@example.com", "2026-03-20"),
        ]
        let people = PeopleIndex.build(from: emails)
        let alex = people.first { $0.address == "alex@example.com" }!
        XCTAssertEqual(people.first?.address, "alex@example.com", "most active first")
        XCTAssertEqual(alex.displayName, "Alex")
        XCTAssertEqual(alex.sent, 2)
        XCTAssertEqual(alex.received, 1)
        XCTAssertEqual(alex.firstContact, date("2026-01-15"))
        XCTAssertEqual(alex.lastContact, date("2026-03-20"))
        XCTAssertEqual(alex.emailedTo, ["sam@example.com": 2, "pat@example.com": 1])
        XCTAssertEqual(alex.emailedBy, ["sam@example.com": 1])
        XCTAssertEqual(alex.monthly, ["2026-01": 1, "2026-03": 2])
    }

    func testTimelineFillsGapMonthsAcrossYears() {
        var p = PersonSummary(address: "a@example.com", displayName: "A")
        p.monthly = ["2025-11": 2, "2026-02": 1]
        let t = PeopleIndex.timeline(p)
        XCTAssertEqual(t.map(\.month), ["2025-11", "2025-12", "2026-01", "2026-02"])
        XCTAssertEqual(t.map(\.count), [2, 0, 0, 1])
        XCTAssertTrue(PeopleIndex.timeline(PersonSummary(address: "x@example.com", displayName: "x")).isEmpty)
    }

    func testEdgesAreDirectedAndSorted() {
        let emails = [
            mail("a@example.com", "b@example.com", "2026-01-01"),
            mail("a@example.com", "b@example.com", "2026-01-02"),
            mail("b@example.com", "a@example.com", "2026-01-03"),
            mail("a@example.com", "a@example.com", "2026-01-04"),
        ]
        let edges = PeopleIndex.edges(from: emails)
        XCTAssertEqual(edges, [CorrespondenceEdge(from: "a@example.com", to: "b@example.com", count: 2),
                               CorrespondenceEdge(from: "b@example.com", to: "a@example.com", count: 1)])
    }

    func testEmailsInvolvingUsesExactAddresses() {
        let emails = [
            mail("bob@example.com", "x@example.com", "2026-01-01", "Bob's"),
            mail("jimbob@example.com", "x@example.com", "2026-02-01", "Jimbob's"),
            mail("x@example.com", "Bob <bob@example.com>", "2026-03-01", "Reply"),
        ]
        XCTAssertEqual(PeopleIndex.emails(involving: "BOB@example.com", in: emails).map(\.subject), ["Reply", "Bob's"])
    }

    func testBuildIsFastForLargeArchives() {
        let emails = (0..<20_000).map { i in
            mail("user\(i % 300)@example.com", "user\((i * 7) % 300)@example.com, team@example.com", "2026-0\(1 + i % 9)-10")
        }
        measure { _ = PeopleIndex.build(from: emails) }
    }

    @MainActor
    func testPeopleViewRendersInAFrame() {
        let vm = MboxViewModel()
        vm.emails = [mail("a@example.com", "b@example.com", "2026-01-01")]
        let host = NSHostingView(rootView: PeopleView(viewModel: vm))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
    }
}
