import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct TranscriptView: View {
    @Bindable var model: WorkspaceModel
    @State private var editing: TranscriptRevision?
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("The original stays available").font(.headline)
                Spacer()
                Button("Transcribe saved audio") { Task { await model.transcribePending() } }.disabled(model.isBusy)
            }.padding(.horizontal).padding(.bottom)
            if let session = model.selectedSession, !session.currentTranscripts.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(session.currentTranscripts) { revision in
                            TranscriptCard(revision: revision, suggestions: Terminology.suggestions(in: revision.text, entries: model.dictionary, projectPath: session.projectPath),
                                edit: { editing = revision },
                                useAsRequirement: { Task { await model.addFact(transcriptID: revision.id, text: revision.text, kind: .requirement, status: .confirmed) } },
                                play: {
                                    if let segment = session.availableSegments.first(where: { revision.segmentIDs.contains($0.id) }) {
                                        Task { await model.playback(segment: segment) }
                                    }
                                }, apply: { suggestion in
                                    Task {
                                        do { await model.correctTranscript(id: revision.id, text: try Terminology.applying(suggestion, to: revision.text)) }
                                        catch { model.error = error.localizedDescription }
                                    }
                                })
                        }
                    }.padding()
                }
            } else {
                ContentUnavailableView("Your words will appear here", systemImage: "waveform",
                    description: Text("Recording works before models are installed. Add local models for progressive transcription, or import text to try review and export."))
            }
            HStack {
                Text("Corrections create new revisions.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Undo last correction") { Task { await model.undoLastCorrection() } }
                    .disabled(model.selectedSession?.corrections.isEmpty ?? true)
            }.padding()
        }
        .sheet(item: $editing) { revision in
            TranscriptEditor(revision: revision) { text in await model.correctTranscript(id: revision.id, text: text) }
        }
    }
}

struct TranscriptCard: View {
    let revision: TranscriptRevision
    let suggestions: [DictionarySuggestion]
    let edit: () -> Void
    let useAsRequirement: () -> Void
    let play: () -> Void
    let apply: (DictionarySuggestion) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(revision.origin == .imported ? "Imported text" : "Transcribed audio", systemImage: revision.origin == .imported ? "doc.text" : "waveform")
                    .font(.caption).foregroundStyle(.secondary)
                if revision.origin == .transcription {
                    Text(Duration.seconds(revision.startTime), format: .time(pattern: .minuteSecond)).font(.caption.monospacedDigit())
                }
                Spacer()
                if !revision.isComplete {
                    Label { Text("Needs review") } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }.font(.caption)
                }
                if !revision.segmentIDs.isEmpty {
                    Button(action: play) { Image(systemName: "play.fill") }.help("Play supporting audio")
                        .accessibilityLabel("Play supporting audio")
                }
                Button("Edit", action: edit).buttonStyle(.borderless)
            }
            Text(revision.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if revision.rawText != revision.text {
                DisclosureGroup("Original transcription") { Text(revision.rawText).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            ForEach(suggestions) { suggestion in
                HStack {
                    Text("\(suggestion.original) → \(suggestion.replacement)").font(.callout)
                    Spacer()
                    Button("Accept correction") { apply(suggestion) }
                }.padding(8).background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            Button("Use as requirement", action: useAsRequirement).font(.caption)
                .help("Deliberately add this exact text to the source-linked fact ledger")
        }
        .padding(16).background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator.opacity(0.6)))
    }
}

struct ContextView: View {
    @Bindable var model: WorkspaceModel
    @State private var title = ""
    @State private var taskText = ""
    @State private var contextText = ""
    var body: some View {
        Form {
            Section("Session") {
                TextField("Title", text: $title)
                TextField("Task description", text: $taskText, axis: .vertical).lineLimit(3...8)
                HStack {
                    Text(model.selectedSession?.projectPath ?? "No project selected").foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                    Button("Choose repository…") { chooseRepository(model: model) }
                }
                Button("Save session details") { Task { await model.updateSession(title: title, task: taskText, project: model.selectedSession?.projectPath) } }
            }
            Section("Selected context") {
                TextEditor(text: $contextText).frame(minHeight: 100).font(.body.monospaced())
                HStack {
                    Button("Add note snapshot") {
                        let value = contextText
                        Task { await model.addContext(title: "Selected note", content: value, filePath: nil); contextText = "" }
                    }.disabled(contextText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Add selected file…") { chooseContextFile(model: model) }
                }
                ForEach(model.selectedSession?.contexts ?? []) { context in
                    DisclosureGroup(context.title) {
                        Text(context.content).font(.callout).textSelection(.enabled)
                        Text("Snapshot \(context.createdAt.formatted())").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Interruptions & processing") {
                ForEach(model.selectedSession?.gaps ?? []) { gap in
                    Label { Text(gap.reason) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Text(gap.startedAt, format: .dateTime).font(.caption)
                }
                ForEach(model.selectedSession?.jobs ?? []) { job in
                    HStack {
                        Text(job.stage.rawValue)
                        Spacer()
                        if job.status == .failed || job.status == .incomplete {
                            Label { Text(job.status.rawValue) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                        } else {
                            Text(job.status.rawValue).foregroundStyle(.secondary)
                        }
                    }
                    if let error = job.error { Text(error).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Section("Portable sessions") {
                Button("Export session archive, including audio…") { exportArchive(model: model) }
                Button("Import session archive…") { importArchive(model: model) }
            }
        }.formStyle(.grouped)
        .onAppear { refresh() }
        .onChange(of: model.selectedSessionID) { refresh() }
    }
    private func refresh() { title = model.selectedSession?.title ?? ""; taskText = model.selectedSession?.taskDescription ?? "" }
}

/// What a local model install control shows. Local Models and first-run setup share it.
enum ModelInstallState: Equatable {
    /// Installed models are still being read at startup.
    case checking
    case notInstalled
    /// A nil fraction means the download started but has not reported progress yet.
    case installing(Double?)
    case installed
    /// The last install attempt ended without an installed model; the message explains why.
    case failed(String)
}

/// The trailing install control for one local model. Installing reuses `WorkspaceModel.installModel`.
struct ModelInstallControl: View {
    let displayName: String
    let downloadBytes: Int64
    let state: ModelInstallState
    let canInstall: Bool
    let install: () -> Void

    var body: some View {
        switch state {
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking…").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("Checking whether \(displayName) is installed"))
        case .installed:
            Label { Text("Installed") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
        case .installing(let progress):
            ProgressView(value: progress).frame(width: 120)
                .accessibilityLabel(Text("Downloading \(displayName)"))
        case .notInstalled:
            Button("Install \(downloadBytes.formatted(.byteCount(style: .file)))", action: install)
                .disabled(!canInstall)
                .accessibilityLabel(Text("Install \(displayName), \(downloadBytes.formatted(.byteCount(style: .file)))"))
        case .failed:
            Button("Retry", action: install)
                .disabled(!canInstall)
                .accessibilityLabel(Text("Retry installing \(displayName)"))
        }
    }
}

struct DictionaryView: View {
    @Bindable var model: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var canonical = ""
    @State private var aliases = ""
    @State private var explanation = ""
    @State private var projectOnly = true
    @State private var automatic = false
    var body: some View {
        VStack(alignment: .leading) {
            HStack { Text("Terminology dictionary").font(.title2.bold()); Spacer(); Button("Done") { dismiss() } }.padding()
            Form {
                TextField("Correct spelling", text: $canonical)
                TextField("Misheard aliases, separated by commas", text: $aliases)
                TextField("Meaning or context", text: $explanation)
                Toggle("Only for this project", isOn: $projectOnly).disabled(model.selectedSession?.projectPath == nil)
                Toggle("Apply these exact aliases automatically to new transcripts", isOn: $automatic)
                Button("Add dictionary entry") {
                    let entry = DictionaryEntry(canonical: canonical.trimmingCharacters(in: .whitespacesAndNewlines),
                        aliases: aliases.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
                        explanation: explanation, projectPath: projectOnly ? model.selectedSession?.projectPath : nil, automatic: automatic)
                    Task { await model.addDictionaryEntry(entry); canonical = ""; aliases = ""; explanation = ""; automatic = false }
                }.disabled(canonical.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || aliases.isEmpty)
            }.padding(.horizontal)
            Text("Entries suggest corrections unless you explicitly approve automatic aliases. Every accepted or automatic edit creates an undoable revision.")
                .font(.caption).foregroundStyle(.secondary).padding()
            List(model.dictionary) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.canonical).font(.headline)
                    Text(entry.aliases.joined(separator: ", ")).foregroundStyle(.secondary)
                    Text(entry.projectPath == nil ? "Global" : "Project").font(.caption)
                    Toggle("Approved automatic aliases", isOn: Binding(
                        get: { entry.automatic },
                        set: { enabled in Task { await model.setDictionaryAutomatic(id: entry.id, enabled: enabled) } }
                    )).toggleStyle(.checkbox).font(.caption)
                }
            }
        }
    }
}

struct ActivityFooter: View {
    @Bindable var model: WorkspaceModel
    var body: some View {
        HStack(spacing: 8) {
            if model.isBusy { ProgressView().controlSize(.small) }
            Text(model.activity).lineLimit(2)
            Spacer()
            Label("On this Mac", systemImage: "lock.shield")
                .help("Recordings, transcripts, and briefs are processed locally.")
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 16).padding(.vertical, 6)
    }
}

struct TranscriptEditor: View {
    let revision: TranscriptRevision
    let save: (String) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Correct transcript").font(.title2.bold())
            Text("The original and all earlier revisions remain available.").foregroundStyle(.secondary)
            TextEditor(text: $text).font(.body.monospaced()).frame(minHeight: 240)
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Save correction") { let value = text; Task { await save(value); dismiss() } }.buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: 620).onAppear { text = revision.text }
    }
}

@MainActor private func chooseRepository(model: WorkspaceModel) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
    panel.message = "Choose the repository whose context you want to use."
    if panel.runModal() == .OK, let url = panel.url {
        Task { await model.updateSession(title: nil, task: nil, project: url.path) }
    }
}

@MainActor private func chooseContextFile(model: WorkspaceModel) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
    if panel.runModal() == .OK, let url = panel.url {
        Task {
            do {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 256 * 1024 else { throw KeystormError.message("Select a text file smaller than 256 KB.") }
                let value = try String(contentsOf: url, encoding: .utf8)
                await model.addContext(title: url.lastPathComponent, content: value, filePath: url.path)
            } catch { model.error = error.localizedDescription }
        }
    }
}

@MainActor private func exportArchive(model: WorkspaceModel) {
    guard let session = model.selectedSession, let store = model.store else { return }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "Session-\(session.id.uuidString.prefix(8)).keystorm"
    if panel.runModal() == .OK, let url = panel.url {
        Task {
            do {
                let audio = try await store.audioDirectory(session.id)
                try await Task.detached(priority: .userInitiated) { try SessionTransfer.exportArchive(session: session, audioDirectory: audio, to: url) }.value
            } catch { model.error = error.localizedDescription }
        }
    }
}

@MainActor private func importArchive(model: WorkspaceModel) {
    guard let store = model.store else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true; panel.canChooseFiles = false
    if panel.runModal() == .OK, let url = panel.url {
        Task {
            do {
                let session = try await Task.detached(priority: .userInitiated) { try await SessionTransfer.importArchive(from: url, store: store) }.value
                try await model.registerImportedSession(session)
            } catch { model.error = error.localizedDescription }
        }
    }
}
