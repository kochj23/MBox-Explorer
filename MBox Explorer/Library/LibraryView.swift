//
//  LibraryView.swift
//  MBox Explorer
//
//  The archive library sheet: add a folder, mail file or Gmail Takeout as an archive, import only what is new,
//  open an archive in the main window, rename or remove it.
//
//  Author: Jordan Koch
//

import SwiftUI
import AppKit

@MainActor
final class LibraryModel: ObservableObject {
    @Published var archives: [LibraryArchive] = []
    @Published var busyArchiveID: String?
    @Published var progress: Double = 0
    @Published var progressLabel = ""
    @Published var lastReport: [String: LibraryImportReport] = [:]
    @Published var errorMessage: String?

    let library: ArchiveLibrary

    init(library: ArchiveLibrary = .shared) {
        self.library = library
        reload()
    }

    func reload() { archives = library.archives() }

    func add(root: URL, name: String? = nil) async {
        do {
            let archive = try library.createArchive(name: name ?? root.deletingPathExtension().lastPathComponent, root: root)
            reload()
            await importNew(archive.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func importNew(_ id: String) async {
        busyArchiveID = id
        progress = 0
        defer { busyArchiveID = nil; reload() }
        do {
            let report = try await library.importNew(into: id, progress: { [weak self] fraction, label in
                Task { @MainActor in
                    self?.progress = fraction
                    self?.progressLabel = label
                }
            })
            lastReport[id] = report
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func remove(_ id: String) {
        do { try library.removeArchive(id) } catch { errorMessage = error.localizedDescription }
        reload()
    }

    func rename(_ id: String, to name: String) {
        try? library.rename(id, to: name)
        reload()
    }
}

struct LibraryView: View {
    @ObservedObject var viewModel: MboxViewModel
    @Binding var isPresented: Bool
    @StateObject private var model = LibraryModel()
    @State private var renaming: LibraryArchive?
    @State private var newName = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Archive Library").font(.headline)
                    Text("Re-importing reads only changed files and adds only messages it has not seen.")
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    pickRoot()
                } label: {
                    Label("Add Archive…", systemImage: "plus")
                }
                .disabled(model.busyArchiveID != nil)
                Button("Done") { isPresented = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()

            Divider()

            if model.archives.isEmpty {
                ContentUnavailableView("No Archives Yet", systemImage: "books.vertical",
                                       description: Text("Add a folder of .mbox/.eml/.emlx files, a single mail file, or a Gmail Takeout folder or .zip."))
                    .frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(model.archives) { archive in
                        row(archive)
                    }
                }
            }

            if let error = model.errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    Text(error).font(.caption)
                    Spacer()
                    Button("Dismiss") { model.errorMessage = nil }.buttonStyle(.borderless)
                }
                .padding(8)
            }
        }
        .frame(width: 720, height: 480)
        .sheet(item: $renaming) { archive in
            VStack(spacing: 12) {
                Text("Rename Archive").font(.headline)
                TextField("Name", text: $newName).frame(width: 280)
                HStack {
                    Button("Cancel") { renaming = nil }
                    Button("Rename") {
                        model.rename(archive.id, to: newName)
                        renaming = nil
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
        }
    }

    private func row(_ archive: LibraryArchive) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "archivebox.fill").font(.title2).foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(archive.name).font(.body.weight(.semibold))
                Text(archive.rootPath).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 8) {
                    Text("\(archive.messageCount) messages · \(archive.sourceCount) files")
                    if let last = archive.lastImportAt {
                        Text("· last import \(last.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
                .font(.caption2).foregroundColor(.secondary)
                if model.busyArchiveID == archive.id {
                    ProgressView(value: model.progress) { Text(model.progressLabel).font(.caption2) }
                } else if let report = model.lastReport[archive.id] {
                    Text(report.summary).font(.caption2).foregroundColor(.green)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                Button("Open") {
                    viewModel.loadArchive(archive, emails: model.library.emails(in: archive.id))
                    isPresented = false
                }
                .disabled(archive.messageCount == 0 || model.busyArchiveID != nil)
                Button("Import New") { Task { await model.importNew(archive.id) } }
                    .disabled(model.busyArchiveID != nil)
                Menu("More") {
                    Button("Rename…") { newName = archive.name; renaming = archive }
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: archive.rootPath)])
                    }
                    Divider()
                    Button("Remove from Library", role: .destructive) { model.remove(archive.id) }
                }
                .fixedSize()
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private func pickRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder of mail files, an .mbox/.eml/.emlx file, or a Gmail Takeout folder or .zip"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await model.add(root: url) }
        }
    }
}
