import AppKit
import SwiftUI

/// How much space Keystorm's data takes on this Mac, measured off the main thread.
struct StorageUsage: Equatable, Sendable {
    var dictations: Int64 = 0
    var models: Int64 = 0
    var learning: Int64 = 0

    static func measure(root: URL) async -> StorageUsage {
        await Task.detached(priority: .utility) {
            let manager = FileManager.default
            func size(_ url: URL) -> Int64 {
                guard let enumerator = manager.enumerator(at: url,
                    includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
                var total: Int64 = 0
                for case let file as URL in enumerator {
                    let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
                    if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
                }
                return total
            }
            func fileSize(_ url: URL) -> Int64 {
                Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
            }
            var usage = StorageUsage()
            usage.dictations = size(root.appendingPathComponent("Sessions", isDirectory: true))
                + size(root.appendingPathComponent(".pending-deletion", isDirectory: true))
                + ["catalog.sqlite", "catalog.sqlite-wal", "catalog.sqlite-shm"]
                    .reduce(0) { $0 + fileSize(root.appendingPathComponent($1)) }
            usage.models = size(root.appendingPathComponent("Models", isDirectory: true))
            usage.learning = size(root.appendingPathComponent("Learning", isDirectory: true))
            return usage
        }.value
    }
}

/// One place for everything Keystorm keeps and deletes: automatic deletion, space used, and delete-now actions.
struct PrivacyStorageSettingsView: View {
    @Bindable var model: WorkspaceModel
    let coordinator: DictationCoordinator?
    @AppStorage(DictationRetention.storageKey) private var history: DictationRetention = .forever
    @AppStorage(AudioRetention.storageKey) private var audio: AudioRetention = .keep
    @State private var pendingHistory: DictationRetention?
    @State private var pendingAudio: AudioRetention?
    @State private var confirmDeleteAll = false
    @State private var confirmForgetLearning = false
    @State private var usage: StorageUsage?
    @State private var working = false
    @State private var resultMessage: String?

    private var isLocked: Bool {
        working || model.isDeletingDictationHistory || coordinator?.hasActiveRecording == true ||
            coordinator?.isTransitioning == true || model.isRecording || model.isCaptureTransitioning
    }

    private var historyBinding: Binding<DictationRetention> {
        Binding(get: { history }, set: { choice in
            guard choice != history else { return }
            // A choice that deletes data on its own waits for a confirmation.
            if choice.removesData { pendingHistory = choice } else { history = choice }
        })
    }

    private var audioBinding: Binding<AudioRetention> {
        Binding(get: { audio }, set: { choice in
            guard choice != audio else { return }
            if choice.removesData { pendingAudio = choice } else { audio = choice }
        })
    }

    private var learnedCount: Int { model.learningDictionary?.entries.count ?? 0 }
    private var wordCount: Int { model.learningDictionary?.vocabulary.count ?? 0 }

    var body: some View {
        Form {
            Section {
                Picker("Delete dictations", selection: historyBinding) {
                    ForEach(DictationRetention.allCases) { option in Text(option.title).tag(option) }
                }
                .accessibilityIdentifier("privacy.historyRetention")
                Picker("Audio recordings", selection: audioBinding) {
                    ForEach(AudioRetention.allCases) { option in Text(option.title).tag(option) }
                }
                .accessibilityIdentifier("privacy.audioRetention")
            } header: { Text("Automatic deletion") } footer: {
                Text("Keystorm applies these when it opens and a couple of minutes after each dictation. A dictation that is still recording is never deleted.")
            }

            Section {
                LabeledContent("Dictations and audio") { sizeText(usage?.dictations) }
                LabeledContent("Models") { sizeText(usage?.models) }
                LabeledContent("Dictionary and learned corrections") { sizeText(usage?.learning) }
                Button("Show in Finder") {
                    if let folder = model.dataDirectory { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                }
                .disabled(model.dataDirectory == nil)
            } header: { Text("On this Mac") } footer: {
                Text("Nothing leaves your Mac. Models are removed in the Models tab.")
            }

            Section {
                Button("Delete All Dictations…", role: .destructive) { confirmDeleteAll = true }
                    .disabled(isLocked || model.dataDirectory == nil)
                    .accessibilityIdentifier("privacy.deleteAll")
                Button("Forget Learned Corrections…", role: .destructive) { confirmForgetLearning = true }
                    .disabled(working || model.learningDictionary == nil || learnedCount == 0)
                    .accessibilityIdentifier("privacy.forgetLearning")
                Text(learningSummary).settingsNote()
                if let resultMessage {
                    Text(resultMessage).settingsNote()
                        .accessibilityIdentifier("privacy.result")
                }
            } header: { Text("Delete now") } footer: {
                Text("Deleted dictations and corrections can’t be recovered. Words you added yourself stay in Dictionary.")
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("privacySettings")
        .task(id: model.dataDirectory) { await refreshUsage() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshUsage() }
        }
        .confirmationDialog(Text("Delete dictations \(pendingHistory.map { String(localized: $0.title).lowercased() } ?? "")?"),
            isPresented: Binding(get: { pendingHistory != nil }, set: { if !$0 { pendingHistory = nil } }),
            titleVisibility: .visible) {
            Button("Delete Old Dictations", role: .destructive) {
                if let choice = pendingHistory { history = choice; applyPolicy() }
                pendingHistory = nil
            }
            Button("Cancel", role: .cancel) { pendingHistory = nil }
        } message: {
            if let choice = pendingHistory { Text(choice.confirmationMessage) }
        }
        .confirmationDialog("Delete audio after transcription?",
            isPresented: Binding(get: { pendingAudio != nil }, set: { if !$0 { pendingAudio = nil } }),
            titleVisibility: .visible) {
            Button("Delete Audio", role: .destructive) {
                if let choice = pendingAudio { audio = choice; applyPolicy() }
                pendingAudio = nil
            }
            Button("Cancel", role: .cancel) { pendingAudio = nil }
        } message: {
            if let choice = pendingAudio { Text(choice.confirmationMessage) }
        }
        .confirmationDialog("Delete all dictations?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) { deleteAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every saved dictation, with its audio and text, is permanently removed from this Mac. This can’t be undone.")
        }
        .confirmationDialog("Forget all learned corrections?", isPresented: $confirmForgetLearning, titleVisibility: .visible) {
            Button("Forget All", role: .destructive) { forgetLearning() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keystorm forgets the \(learnedCount) corrections it learned and the text around them. Words you added yourself are kept.")
        }
    }

    private var learningSummary: LocalizedStringResource {
        "Dictionary: ^[\(wordCount) word](inflect: true) you added, ^[\(learnedCount) learned correction](inflect: true)."
    }

    @ViewBuilder private func sizeText(_ bytes: Int64?) -> some View {
        if let bytes {
            Text(bytes.formatted(.byteCount(style: .file))).monospacedDigit().foregroundStyle(.secondary)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func refreshUsage() async {
        guard let root = model.dataDirectory else { return }
        usage = await StorageUsage.measure(root: root)
    }

    private func applyPolicy() {
        working = true
        Task {
            let result = await model.applyStoragePolicy()
            working = false
            report(result, verb: audio.removesData && !history.removesData ? "audio" : "dictations")
            await refreshUsage()
        }
    }

    private func deleteAll() {
        working = true
        Task {
            let result = await model.deleteAllDictationHistory()
            working = false
            // The open recording was deleted: leave the editor on a blank draft instead of a ghost.
            if let coordinator, coordinator.handle != nil, !coordinator.hasActiveRecording, !coordinator.isTransitioning {
                coordinator.newDraft()
            }
            report(result, verb: "dictations")
            await refreshUsage()
        }
    }

    private func forgetLearning() {
        guard let controller = model.learningDictionary else { return }
        working = true
        Task {
            await controller.forgetAll()
            working = false
            resultMessage = controller.errorMessage ?? String(localized: "Learned corrections forgotten.")
            await refreshUsage()
        }
    }

    private func report(_ result: DictationDeletionResult, verb: String) {
        if result.failed > 0 {
            resultMessage = result.firstError ?? String(localized: "Some dictations could not be deleted.")
        } else if result.skippedInUse > 0 {
            resultMessage = String(localized: "Some dictations are still in use and were kept. Try again after they finish.")
        } else if result.deleted > 0 {
            resultMessage = verb == "audio"
                ? String(localized: "Deleted the audio of ^[\(result.deleted) dictation](inflect: true).")
                : String(localized: "Deleted ^[\(result.deleted) dictation](inflect: true).")
        } else {
            resultMessage = String(localized: "Nothing needed deleting.")
        }
    }
}
