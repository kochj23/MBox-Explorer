//
//  PeopleView.swift
//  MBox Explorer
//
//  People: every correspondent with sent/received counts, first and last contact, a monthly timeline, who they
//  email and who emails them, and their messages (click to open). An optional AI profile goes through AppAI and
//  falls back to a note when AI is off.
//
//  Author: Jordan Koch
//

import SwiftUI
import Charts

struct PeopleView: View {
    @ObservedObject var viewModel: MboxViewModel
    @State private var people: [PersonSummary] = []
    @State private var query = ""
    @State private var selection: String?
    @State private var aiProfile: [String: String] = [:]
    @State private var profileLoading = false

    private var filtered: [PersonSummary] {
        guard !query.isEmpty else { return people }
        return people.filter { $0.address.localizedCaseInsensitiveContains(query) || $0.displayName.localizedCaseInsensitiveContains(query) }
    }

    private var selected: PersonSummary? { people.first { $0.address == selection } }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                TextField("Filter people", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .padding(8)
                List(filtered, selection: $selection) { person in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person.displayName).lineLimit(1)
                        HStack(spacing: 6) {
                            Text(person.address).lineLimit(1)
                            Spacer()
                            Text("↑\(person.sent) ↓\(person.received)").monospacedDigit()
                        }
                        .font(.caption2).foregroundColor(.secondary)
                    }
                    .tag(person.address)
                }
                Text("\(people.count) people").font(.caption2).foregroundColor(.secondary).padding(6)
            }
            .frame(minWidth: 240, idealWidth: 300, maxWidth: 420)

            Group {
                if let person = selected {
                    detail(person)
                } else {
                    ContentUnavailableView("Select a Person", systemImage: "person.2",
                                           description: Text("See their timeline, who they email, and first and last contact."))
                }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear(perform: rebuild)
        .onChange(of: viewModel.emails.count) { _, _ in rebuild() }
    }

    private func rebuild() {
        people = PeopleIndex.build(from: viewModel.emails)
        if selection == nil { selection = people.first?.address }
    }

    private func detail(_ person: PersonSummary) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(person.displayName).font(.title2.weight(.semibold))
                    Text(person.address).font(.callout).foregroundColor(.secondary).textSelection(.enabled)
                }

                HStack(spacing: 24) {
                    stat("Sent", "\(person.sent)")
                    stat("Received", "\(person.received)")
                    stat("First contact", person.firstContact?.formatted(date: .abbreviated, time: .omitted) ?? "—")
                    stat("Last contact", person.lastContact?.formatted(date: .abbreviated, time: .omitted) ?? "—")
                }

                let series = PeopleIndex.timeline(person)
                if !series.isEmpty {
                    Text("Messages per month").font(.headline)
                    Chart(series, id: \.month) { point in
                        BarMark(x: .value("Month", point.month), y: .value("Messages", point.count))
                            .foregroundStyle(Color.accentColor)
                    }
                    .chartXAxis {
                        AxisMarks(values: series.count > 12 ? stride(from: 0, to: series.count, by: max(1, series.count / 8)).map { series[$0].month } : series.map(\.month)) { _ in
                            AxisValueLabel()
                        }
                    }
                    .frame(height: 160)
                }

                HStack(alignment: .top, spacing: 24) {
                    correspondents("They email", person.emailedTo)
                    correspondents("Emails them", person.emailedBy)
                }

                profileSection(person)

                Text("Messages").font(.headline)
                ForEach(PeopleIndex.emails(involving: person.address, in: viewModel.emails).prefix(100)) { email in
                    Button {
                        viewModel.reveal(email)
                    } label: {
                        HStack {
                            Image(systemName: PeopleIndex.addresses(in: email.from).contains { $0.address == person.address }
                                  ? "arrow.up.right" : "arrow.down.left")
                                .foregroundColor(.secondary)
                            Text(email.subject.isEmpty ? "(no subject)" : email.subject).lineLimit(1)
                            Spacer()
                            Text(email.displayDate).font(.caption).foregroundColor(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundColor(.secondary)
            Text(value).font(.title3.weight(.medium)).monospacedDigit()
        }
    }

    private func correspondents(_ title: String, _ counts: [String: Int]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            if counts.isEmpty {
                Text("Nobody").font(.caption).foregroundColor(.secondary)
            }
            ForEach(counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(8), id: \.key) { address, count in
                Button {
                    selection = address
                } label: {
                    HStack {
                        Text(address).lineLimit(1)
                        Spacer()
                        Text("\(count)").monospacedDigit().foregroundColor(.secondary)
                    }
                    .font(.caption)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func profileSection(_ person: PersonSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Profile").font(.headline)
                Spacer()
                Button(profileLoading ? "Writing…" : "Write AI Profile") {
                    profileLoading = true
                    Task {
                        let profile = try? await PersonProfileGenerator.shared.generateProfile(for: person.address, from: viewModel.emails)
                        aiProfile[person.address] = profile?.aiSummary ?? "No messages found for this address."
                        profileLoading = false
                    }
                }
                .disabled(profileLoading)
                .controlSize(.small)
                .help("Uses the AI backend from Settings › AI; with AI off it says so instead.")
            }
            if let text = aiProfile[person.address] {
                Text(text).font(.callout).textSelection(.enabled)
            }
        }
    }
}
