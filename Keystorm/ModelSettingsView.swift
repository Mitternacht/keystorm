import SwiftUI

/// The models Keystorm uses, in plain words, with Install and Remove. Evaluation candidates from the
/// catalog are not listed: they cannot be installed. An older installable model stays listed while it is
/// on disk, so it can be removed.
struct ModelSettingsView: View {
    @Bindable var model: WorkspaceModel
    let preferences: DictationPreferences?
    @State private var pendingRemoval: ModelDescriptor?

    private var otherInstalled: [ModelDescriptor] {
        ModelCatalog.models.filter {
            $0.installable && $0.id != ModelCatalog.primarySpeech.id && $0.id != ModelCatalog.primaryText.id &&
                model.installedModelIDs.contains($0.id)
        }
    }

    private var canChange: Bool {
        !model.isBusy && !model.isRecording && !model.isCaptureTransitioning
    }

    var body: some View {
        Form {
            Section {
                ModelSettingsRow(descriptor: ModelCatalog.primarySpeech, title: "Speech model",
                    detail: "Turns your voice into text. Dictation needs it. Recognizes 25 European languages.",
                    state: state(for: ModelCatalog.primarySpeech), canChange: canChange,
                    install: { install(ModelCatalog.primarySpeech) },
                    remove: { pendingRemoval = ModelCatalog.primarySpeech })
                ModelSettingsRow(descriptor: ModelCatalog.primaryText, title: "Writing model (optional)",
                    detail: "Rewrites text for the Clean and Email styles, Translate and summaries. Verbatim dictation doesn’t need it.",
                    state: state(for: ModelCatalog.primaryText), canChange: canChange,
                    install: { install(ModelCatalog.primaryText) },
                    remove: { pendingRemoval = ModelCatalog.primaryText })
            } header: { Text("Models") } footer: {
                Text("Models download from Hugging Face and are checked before use. Everything runs on this Mac.")
            }
            if !otherInstalled.isEmpty {
                Section {
                    ForEach(otherInstalled) { descriptor in
                        ModelSettingsRow(descriptor: descriptor, title: "\(descriptor.displayName)",
                            detail: "An earlier model that Keystorm no longer uses. You can remove it to free space.",
                            state: state(for: descriptor), canChange: canChange,
                            install: { install(descriptor) },
                            remove: { pendingRemoval = descriptor })
                    }
                } header: { Text("No longer used") }
            }
            if let preferences {
                ModelMemorySection(preferences: preferences)
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("modelSettings")
        .confirmationDialog(Text("Remove \(pendingRemoval?.displayName ?? "")?"), isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        ), titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let descriptor = pendingRemoval { Task { await model.removeModel(descriptor) } }
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: {
            if let descriptor = pendingRemoval { Text(removalMessage(descriptor)) }
        }
    }

    private func state(for descriptor: ModelDescriptor) -> ModelInstallState {
        if model.dataDirectory == nil { return .checking }
        if model.installedModelIDs.contains(descriptor.id) { return .installed }
        if let progress = model.installProgress[descriptor.id] { return .installing(progress) }
        return .notInstalled
    }

    private func install(_ descriptor: ModelDescriptor) {
        Task { await model.installModel(descriptor) }
    }

    private func removalMessage(_ descriptor: ModelDescriptor) -> LocalizedStringResource {
        let size = descriptor.downloadBytes.formatted(.byteCount(style: .file))
        switch descriptor.id {
        case ModelCatalog.primarySpeech.id:
            return "Dictation won’t work until you install it again (a \(size) download). Your dictations are kept."
        case ModelCatalog.primaryText.id:
            return "Clean, Email, Translate and summaries won’t work until you install it again (a \(size) download). Verbatim dictation keeps working."
        default:
            return "This frees \(size). Your dictations are kept."
        }
    }
}

private struct ModelSettingsRow: View {
    let descriptor: ModelDescriptor
    let title: LocalizedStringResource
    let detail: LocalizedStringResource
    let state: ModelInstallState
    let canChange: Bool
    let install: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                if state == .installed {
                    Label("Installed", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.callout)
                    Button("Remove…", role: .destructive, action: remove)
                        .disabled(!canChange)
                        .accessibilityLabel(Text("Remove \(descriptor.displayName)"))
                } else {
                    ModelInstallControl(displayName: descriptor.displayName, downloadBytes: descriptor.downloadBytes,
                        state: state, canInstall: canChange, install: install)
                }
            }
            Text(detail).settingsNote()
            HStack(spacing: 12) {
                Text("\(descriptor.displayName) · \(descriptor.downloadBytes.formatted(.byteCount(style: .file)))")
                Link("Model card", destination: descriptor.modelCardURL)
                Link("License", destination: descriptor.licenseURL)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("model.\(descriptor.id)")
    }
}

private struct ModelMemorySection: View {
    @Bindable var preferences: DictationPreferences

    var body: some View {
        Section {
            Picker("Keep models ready", selection: $preferences.keepModelLoaded) {
                ForEach(ModelResidencyPolicy.allCases) { policy in
                    Text(policy.title).tag(policy)
                }
            }
            .accessibilityIdentifier("dictation.keepModelLoaded")
        } header: { Text("Memory") } footer: {
            Text(preferences.keepModelLoaded.detail)
        }
    }
}

/// The models screen as a sheet, for the developer brief workspace.
struct ModelSettingsSheet: View {
    @Bindable var model: WorkspaceModel

    var body: some View {
        SettingsSheet(title: "Models") {
            ModelSettingsView(model: model, preferences: nil)
        }
        .frame(minWidth: 620, minHeight: 480)
    }
}
