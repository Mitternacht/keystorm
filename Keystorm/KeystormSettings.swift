import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// The Settings tabs. The selection is stored, so another window can open Settings on a given tab.
enum SettingsTab: String, CaseIterable, Identifiable {
    case general, dictation, shortcuts, models, privacy, advanced

    var id: String { rawValue }
    static let storageKey = "settings.selectedTab.v1"

    /// Makes this tab the one Settings shows next. Pair it with `openSettings`.
    func select(in defaults: UserDefaults = .standard) { defaults.set(rawValue, forKey: Self.storageKey) }
}

struct KeystormSettings: View {
    @Bindable var model: WorkspaceModel
    @Bindable var interactions: AppInteractionController
    @Bindable var presentation: AppPresentation
    @AppStorage(SettingsTab.storageKey) private var selection: SettingsTab = .general

    var body: some View {
        TabView(selection: $selection) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general) {
                GeneralSettingsView(presentation: presentation, coordinator: interactions.dictation)
            }
            Tab("Dictation", systemImage: "mic", value: SettingsTab.dictation) {
                if let preferences = interactions.dictation?.preferences {
                    DictationDeliverySettingsView(preferences: preferences)
                } else {
                    SettingsStartingView()
                }
            }
            Tab("Shortcuts", systemImage: "command", value: SettingsTab.shortcuts) {
                ShortcutSettingsView(manager: interactions.shortcuts)
            }
            Tab("Models", systemImage: "cpu", value: SettingsTab.models) {
                ModelSettingsView(model: model, preferences: interactions.dictation?.preferences)
            }
            Tab("Privacy & Storage", systemImage: "lock.shield", value: SettingsTab.privacy) {
                PrivacyStorageSettingsView(model: model, coordinator: interactions.dictation)
            }
            Tab("Advanced", systemImage: "slider.horizontal.3", value: SettingsTab.advanced) {
                AdvancedSettingsView(model: model, interactions: interactions)
            }
        }
        .frame(minWidth: 680, idealWidth: 720, minHeight: 560, idealHeight: 640)
    }
}

private struct SettingsStartingView: View {
    var body: some View {
        ContentUnavailableView("Keystorm is starting", systemImage: "mic",
            description: Text("These settings appear once dictation is ready."))
    }
}

extension View {
    /// Footnote-sized secondary text for the explanation under a setting. It wraps instead of truncating and,
    /// inside a grouped Form, sits close to the control above it. Text styles only, so Dynamic Type works.
    func settingsNote() -> some View {
        font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .listRowSeparator(.hidden, edges: .top)
    }
}

// MARK: General

struct GeneralSettingsView: View {
    @Bindable var presentation: AppPresentation
    let coordinator: DictationCoordinator?
    @Environment(\.openWindow) private var openWindow
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var accessibility = AXIsProcessTrusted()

    var body: some View {
        Form {
            Section {
                LaunchAtLoginControl()
                Toggle("Show Keystorm in the Dock", isOn: $presentation.showInDock)
                    .accessibilityIdentifier("settings.showInDock")
            } header: { Text("Startup") } footer: {
                Text("Keystorm always stays in the menu bar. Your shortcuts work as soon as you sign in.")
            }
            Section {
                PermissionRow(title: "Microphone", granted: microphone == .authorized,
                    detail: "Needed to record. Keystorm uses it only while you dictate.") {
                    Button("Open Microphone Settings…") {
                        Self.openPrivacyPane("Privacy_Microphone")
                    }
                }
                PermissionRow(title: "Accessibility", granted: accessibility,
                    detail: "Lets Keystorm put your words into other apps. Without it, finished dictations go to the clipboard.") {
                    if let coordinator {
                        Button("Allow…") { coordinator.requestAccessibilityPermission() }
                    }
                    Button("Open Accessibility Settings…") { Self.openPrivacyPane("Privacy_Accessibility") }
                }
            } header: { Text("Permissions") } footer: {
                Text("macOS asks you for each permission. You can change your answer in System Settings at any time.")
            }
            Section {
                Button("Open Setup Assistant…") {
                    openWindow(id: OnboardingWindow.id)
                    NSApp.activate()
                }
            } header: { Text("Setup") } footer: {
                Text("Walks you through models, permissions and shortcuts again.")
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onAppear { refresh() }
        .accessibilityIdentifier("generalSettings")
    }

    private func refresh() {
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        accessibility = AXIsProcessTrusted()
    }

    /// Opens the pane only; the grant itself is always the person's to give.
    private static func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct PermissionRow<Actions: View>: View {
    let title: LocalizedStringResource
    let granted: Bool
    let detail: LocalizedStringResource
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                if granted {
                    Label("Allowed", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("Not allowed", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                }
            } label: {
                Text(title)
            }
            Text(detail).settingsNote()
            if !granted {
                HStack { actions }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: Dictation

/// Delivery preferences are snapshotted when a recording starts. Blocked apps and websites are read again at
/// Finish, so blocking one during a recording still prevents writing to it.
struct DictationDeliverySettingsView: View {
    @Bindable var preferences: DictationPreferences

    var body: some View {
        Form {
            Section {
                Picker("Style for new dictations", selection: $preferences.mode) {
                    ForEach(DictationQuickMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                .accessibilityIdentifier("dictation.settings.mode")
                Text(preferences.mode.detail).settingsNote()
                Picker("Use context", selection: $preferences.contextMode) {
                    ForEach(DictationContextMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                .accessibilityIdentifier("dictation.context.mode")
                if preferences.contextMode != .off {
                    Picker("Formatting", selection: $preferences.contextProfile) {
                        ForEach(DictationContextProfileSelection.allCases) { profile in Text(profile.title).tag(profile) }
                    }
                    .accessibilityIdentifier("dictation.context.profile")
                }
                Text(contextNote).settingsNote()
            } header: { Text("Style") } footer: {
                Text("You can also switch style in the Keystorm window’s toolbar. App presets below choose a style for specific apps.")
            }
            Section {
                Toggle("Paste into other apps", isOn: $preferences.pasteIntoOtherApps)
                    .accessibilityHint("Pastes finished dictation into the text field where you started recording.")
                    .accessibilityIdentifier("dictation.pasteIntoOtherApps")
                Text("Keystorm pastes into the field where you started and puts your clipboard back afterwards. It never pastes into password fields or terminals.")
                    .settingsNote()
                Toggle("Copy when not inserted", isOn: $preferences.copyWhenNotInserted)
                    .accessibilityHint("Copies finished dictation to the clipboard when it wasn't inserted or pasted.")
                    .accessibilityIdentifier("dictation.copyWhenNotInserted")
                Text("If your words couldn’t be inserted, they go to the clipboard so you can paste them with ⌘V.")
                    .settingsNote()
                Toggle("Spoken punctuation", isOn: $preferences.spokenFormattingCommands)
                    .accessibilityHint("Turns spoken words like comma, new line and Absatz into punctuation and line breaks.")
                    .accessibilityIdentifier("dictation.spokenFormattingCommands")
                Text("Say “comma” for a comma or “new line” for a line break. “Absatz” starts a paragraph.")
                    .settingsNote()
            } header: { Text("Inserting text") } footer: {
                Text("Changes apply to your next dictation.")
            }
            DictationAppPresetsSection(preferences: preferences)
            DictationBlockedAppsSection(preferences: preferences)
            DictationBlockedWebsitesSection(preferences: preferences)
            if preferences.hasUnreadableExclusions {
                Section {
                    Label {
                        Text("Some saved blocked apps, websites or presets couldn't be read and are ignored. They stay saved until you change that list.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        // Orange symbol; the sentence stays at label color for contrast.
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .font(.callout)
                }
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("dictationSettings")
    }

    private var contextNote: LocalizedStringResource {
        switch preferences.contextMode {
        case .off: "Keystorm formats your words the same way in every app."
        case .application: "Keystorm adapts punctuation to the app you dictate into, without reading its text."
        case .nearbyText: "Keystorm briefly reads the text around the cursor to choose punctuation. It is never saved."
        }
    }
}

// MARK: Advanced

struct AdvancedSettingsView: View {
    @Bindable var model: WorkspaceModel
    @Bindable var interactions: AppInteractionController
    @AppStorage(DeveloperBriefsPreference.storageKey) private var developerBriefs = false
    @State private var showPerformance = false
    @State private var exportError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Developer briefs", isOn: $developerBriefs)
                    .disabled(model.isRecording || model.isCaptureTransitioning)
                    .accessibilityIdentifier("settings.developerBriefs")
            } footer: {
                Text("An older workflow that turns recordings into structured documents. When it’s off, its window, shortcuts and read-back are hidden. Nothing is deleted.")
            }
            if developerBriefs {
                ReadbackSettingsSections(readback: interactions.readback)
            }
            Section {
                Button("Show Performance Details…") { showPerformance = true }
                Button("Save Performance Report…") {
                    savePerformanceReport(model: model) { exportError = $0 }
                }
            } header: { Text("Diagnostics") } footer: {
                Text("Timings and memory use measured on this Mac. Reports never include recordings or text.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: developerBriefs) { interactions.shortcuts.retryRegistration() }
        .sheet(isPresented: $showPerformance) {
            SettingsSheet(title: "Performance") {
                PerformanceDetailsView(model: model, shortcuts: interactions.shortcuts)
            }
            .frame(minWidth: 720, minHeight: 560)
        }
        .alert("Could not save performance report",
               isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: { Text(exportError ?? "") }
    }
}

/// A sheet with a title and a Done button above its content.
struct SettingsSheet<Content: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        content
            .safeAreaBar(edge: .top, spacing: 0) {
                HStack {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
    }
}

/// Developer diagnostics: local timings and memory. Opened from Settings › Advanced.
struct PerformanceDetailsView: View {
    @Bindable var model: WorkspaceModel
    @Bindable var shortcuts: ShortcutManager
    @State private var showRecentMeasurements = false
    @State private var exportError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PerformanceSettingsHeader {
                    savePerformanceReport(model: model) { exportError = $0 }
                }
                RuntimeSummaryTable(summaries: model.performanceSummaries)
                    .frame(height: 210)
                GroupBox("Memory & responsiveness") {
                    RuntimeMemoryMeasurements(measurements: model.memoryMeasurements,
                        dispatchCount: shortcuts.dispatchCount,
                        dispatchNanoseconds: shortcuts.lastDispatchNanoseconds)
                        .padding(8)
                }
                RecentRuntimeMeasurements(
                    measurements: model.performanceMeasurements,
                    isExpanded: $showRecentMeasurements
                )
                Text("Up to 128 samples per stage. Reports include hardware, models, timings and memory. They never include recordings or text.")
                    .settingsNote()
            }
            .padding(24)
        }
        .alert("Could not save performance report",
               isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: { Text(exportError ?? "") }
    }
}

private struct PerformanceSettingsHeader: View {
    let onSaveReport: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Performance on this Mac")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Local processing times and memory use.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Save report…", systemImage: "square.and.arrow.down", action: onSaveReport)
                .accessibilityIdentifier("savePerformanceReport")
        }
    }
}

private struct RecentRuntimeMeasurements: View {
    let measurements: [RuntimeMeasurement]
    @Binding var isExpanded: Bool

    var body: some View {
        DisclosureGroup("Recent timings", isExpanded: $isExpanded) {
            List(measurements.reversed()) { measurement in
                HStack {
                    Text(RuntimeMetricSummary(kind: measurement.kind, count: 1,
                        p50Milliseconds: 0, p95Milliseconds: 0, p99Milliseconds: 0,
                        maximumMilliseconds: 0).title)
                    Spacer()
                    Text("\(measurement.milliseconds, format: .number.precision(.fractionLength(2))) ms")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            }
            .frame(height: 150)
            .padding(.top, 8)
        }
    }
}

private struct RuntimeSummaryTable: View {
    let summaries: [RuntimeMetricSummary]
    var body: some View {
        Table(summaries) {
            TableColumn("Stage") { Text($0.title) }.width(min: 200, ideal: 260)
            TableColumn("Samples") { Text($0.count, format: .number).monospacedDigit() }.width(62)
            TableColumn("p50 (ms)") { Text($0.p50Milliseconds, format: .number.precision(.fractionLength(1))).monospacedDigit() }.width(70)
            TableColumn("p95 (ms)") { Text($0.p95Milliseconds, format: .number.precision(.fractionLength(1))).monospacedDigit() }.width(70)
            TableColumn("p99 (ms)") { Text($0.p99Milliseconds, format: .number.precision(.fractionLength(1))).monospacedDigit() }.width(70)
            TableColumn("Max (ms)") { Text($0.maximumMilliseconds, format: .number.precision(.fractionLength(1))).monospacedDigit() }.width(70)
        }.overlay {
            if summaries.isEmpty {
                ContentUnavailableView("No timings yet", systemImage: "gauge.with.dots.needle.50percent",
                    description: Text("Use Keystorm to collect local measurements."))
            }
        }
        .accessibilityLabel("Recent stage latency in milliseconds")
        .accessibilityIdentifier("performanceSummaries")
    }
}

private struct RuntimeMemoryMeasurements: View {
    let measurements: [String: UInt64]
    let dispatchCount: UInt64
    let dispatchNanoseconds: UInt64
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Last shortcut response") {
                if dispatchCount > 0 {
                    Text("\(Double(dispatchNanoseconds) / 1_000_000, format: .number.precision(.fractionLength(2))) ms")
                        .monospacedDigit()
                } else {
                    Text("Not measured")
                }
            }
            ForEach(["processFootprint", "parentFootprint", "workerFootprint", "mlxActive", "mlxCache", "mlxPeak"], id: \.self) { key in
                HStack {
                    if let bytes = measurements[key] {
                        LabeledContent {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory))
                                .monospacedDigit()
                        } label: {
                            Text(memoryLabel(key))
                        }
                    }
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            }
            if measurements["workerMemoryIsCached"] == 1 {
                Text("Memory shows the latest snapshot while processing.")
                    .settingsNote()
            }
        }
    }

    private func memoryLabel(_ key: String) -> String {
        switch key {
        case "processFootprint": "Combined app and worker footprint"
        case "parentFootprint": "App footprint"
        case "workerFootprint": "Inference worker footprint"
        case "mlxActive": "MLX active allocations"
        case "mlxCache": "MLX allocator cache"
        case "mlxPeak": "MLX allocator peak"
        default: key
        }
    }
}

@MainActor
func savePerformanceReport(model: WorkspaceModel, onError: @escaping @MainActor (String) -> Void) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Keystorm-performance.json"
    panel.title = String(localized: "Save local performance report")
    panel.message = String(localized: "Includes hardware, models, timings and memory. Never includes recordings or text.")
    panel.begin { response in
        guard response == .OK, let url = panel.url else { return }
        Task {
            do {
                let data = try model.performanceReportData()
                try await Task.detached(priority: .utility) { try data.write(to: url, options: .atomic) }.value
            } catch { onError(error.localizedDescription) }
        }
    }
}
