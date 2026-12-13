import Foundation
import Observation

/// Only modes suitable for direct dictation may be selected before recording. Translation
/// is deliberately absent: it requires an explicit post-recording transform and Apply.
enum DictationQuickMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case verbatim
    case clean
    case email

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .verbatim: "Verbatim"
        case .clean: "Clean"
        case .email: "Email"
        }
    }

    var detail: LocalizedStringResource {
        switch self {
        // Verbatim delivers the speech model's text unchanged; that model can write spoken numbers as
        // digits (observed 2026-10-20: spoken "fünf" came out as "5"), and nothing in Keystorm undoes it.
        case .verbatim: "Keep the original transcript. The speech model can write spoken numbers as digits. For example, “fünf” becomes “5”."
        case .clean: "Keystorm fixes punctuation and removes filler words when you finish. You can find the original in Versions."
        case .email: "Keystorm tidies the text and adds paragraph breaks without adding or translating words. The original stays in Versions."
        }
    }

    var outputMode: DictationOutputMode {
        switch self {
        case .verbatim: .verbatim
        case .clean: .clean
        case .email: .email
        }
    }

    /// Clean and Email run one validated local transform on Finish, after the raw transcript
    /// is durable and before any delivery. Verbatim never invokes a text model.
    var transformsOnFinish: Bool {
        switch self {
        case .verbatim: false
        case .clean, .email: true
        }
    }
}

/// A recording snapshots this preference at Start. Tests can omit a defaults store.
@MainActor @Observable
final class DictationPreferences {
    private static let bubbleCenterKey = "dictation.bubbleCenter.v1"

    /// Only a user-moved bubble has a saved location, in global screen coordinates.
    @ObservationIgnored var bubbleCenter: CGPoint? {
        didSet {
            defaults?.set(bubbleCenter.map { [Double($0.x), Double($0.y)] }, forKey: Self.bubbleCenterKey)
        }
    }

    static let modeKey = "dictation.quickMode.v1"
    static let contextModeKey = "dictation.contextMode.v1"
    static let contextProfileKey = "dictation.contextProfile.v1"

    var contextMode: DictationContextMode {
        didSet { defaults?.set(contextMode.rawValue, forKey: Self.contextModeKey) }
    }
    var contextProfile: DictationContextProfileSelection {
        didSet { defaults?.set(contextProfile.rawValue, forKey: Self.contextProfileKey) }
    }
    var contextSettings: DictationContextSettings {
        DictationContextSettings(mode: contextMode, profile: contextProfile)
    }

    static let pasteIntoOtherAppsKey = "dictation.pasteIntoOtherApps.v1"
    /// Validated paste fallback outside qualified adapters. Snapshotted at Start; on when never set.
    var pasteIntoOtherApps: Bool {
        didSet { defaults?.set(pasteIntoOtherApps, forKey: Self.pasteIntoOtherAppsKey) }
    }

    static let copyWhenNotInsertedKey = "dictation.copyWhenNotInserted.v1"
    /// Puts a finished result on the clipboard when Finish neither inserted nor pasted it. Read at Finish; on when never set.
    var copyWhenNotInserted: Bool {
        didSet { defaults?.set(copyWhenNotInserted, forKey: Self.copyWhenNotInsertedKey) }
    }

    static let spokenFormattingCommandsKey = "dictation.spokenFormattingCommands.v1"
    /// Turns spoken punctuation and line-break commands ("comma", "new line", "Komma", "Absatz") into symbols with
    /// `DictationSpokenFormatting`, instantly and without a text model, in every mode. On when never set.
    var spokenFormattingCommands: Bool {
        didSet { defaults?.set(spokenFormattingCommands, forKey: Self.spokenFormattingCommandsKey) }
    }

    /// How long the inference worker keeps its models loaded after the last job. The worker reads
    /// this key itself (`ModelResidencyPolicy.storageKey`), so a change applies without a restart.
    /// 15 minutes when never set.
    var keepModelLoaded: ModelResidencyPolicy {
        didSet { keepModelLoaded.store(in: defaults) }
    }

    var mode: DictationQuickMode {
        didSet { defaults?.set(mode.rawValue, forKey: Self.modeKey) }
    }

    // Exclusions and presets: JSON arrays under their own versioned keys. Missing keys mean none, so
    // preferences stored before these existed load unchanged.
    static let blockedApplicationsKey = "dictation.blockedApplications.v1"
    static let blockedWebsitesKey = "dictation.blockedWebsites.v1"
    static let appPresetsKey = "dictation.appPresets.v1"

    /// Apps where Quick dictation never starts, in addition to the built-in password managers.
    private(set) var blockedApplications: [DictationBlockedApplication] {
        didSet { store(blockedApplications, forKey: Self.blockedApplicationsKey) }
    }
    /// Normalized domains; each also covers its subdomains.
    private(set) var blockedWebsites: [String] {
        didSet { store(blockedWebsites, forKey: Self.blockedWebsitesKey) }
    }
    /// Per-app Quick modes, applied at Start for that app's bundle identifier.
    private(set) var appPresets: [DictationAppPreset] {
        didSet { store(appPresets, forKey: Self.appPresetsKey) }
    }
    /// True when stored exclusions or presets held entries this version cannot read. They are ignored, and
    /// they stay stored until the user next changes that list, which also ends the report for that list.
    var hasUnreadableExclusions: Bool { !unreadableListKeys.isEmpty }
    /// Storage keys of the lists that held unreadable entries when they were loaded.
    private var unreadableListKeys: Set<String> = []

    @ObservationIgnored private let defaults: UserDefaults?

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        if let point = defaults?.array(forKey: Self.bubbleCenterKey) as? [Double],
           point.count == 2, point.allSatisfy(\.isFinite) {
            bubbleCenter = CGPoint(x: point[0], y: point[1])
        }
        let storedMode = defaults?.string(forKey: Self.modeKey)
        self.mode = storedMode.flatMap(DictationQuickMode.init(rawValue:)) ?? .verbatim
        self.keepModelLoaded = ModelResidencyPolicy.stored(in: defaults)
        self.contextMode = defaults?.string(forKey: Self.contextModeKey)
            .flatMap(DictationContextMode.init(rawValue:)) ?? .off
        self.contextProfile = defaults?.string(forKey: Self.contextProfileKey)
            .flatMap(DictationContextProfileSelection.init(rawValue:)) ?? .automatic
        if let defaults, defaults.object(forKey: Self.pasteIntoOtherAppsKey) != nil {
            self.pasteIntoOtherApps = defaults.bool(forKey: Self.pasteIntoOtherAppsKey)
        } else {
            self.pasteIntoOtherApps = true
        }
        if let defaults, defaults.object(forKey: Self.copyWhenNotInsertedKey) != nil {
            self.copyWhenNotInserted = defaults.bool(forKey: Self.copyWhenNotInsertedKey)
        } else {
            self.copyWhenNotInserted = true
        }
        if let defaults, defaults.object(forKey: Self.spokenFormattingCommandsKey) != nil {
            self.spokenFormattingCommands = defaults.bool(forKey: Self.spokenFormattingCommandsKey)
        } else {
            self.spokenFormattingCommands = true
        }
        let applications = DictationExclusionStorage.decode(DictationBlockedApplication.self,
            from: defaults?.data(forKey: Self.blockedApplicationsKey))
        let websites = DictationExclusionStorage.decode(String.self,
            from: defaults?.data(forKey: Self.blockedWebsitesKey))
        let presets = DictationExclusionStorage.decode(DictationAppPreset.self,
            from: defaults?.data(forKey: Self.appPresetsKey))
        var seenApplications = Set<String>()
        self.blockedApplications = applications.entries.filter {
            !$0.bundleIdentifier.isEmpty && seenApplications.insert($0.bundleIdentifier).inserted
        }
        var seenWebsites = Set<String>()
        let normalizedWebsites = websites.entries.compactMap(DictationWebsiteExclusion.normalizedDomain)
        self.blockedWebsites = normalizedWebsites.filter { seenWebsites.insert($0).inserted }
        var seenPresets = Set<String>()
        self.appPresets = presets.entries.filter {
            !$0.bundleIdentifier.isEmpty && seenPresets.insert($0.bundleIdentifier).inserted
        }
        var unreadable = Set<String>()
        if !applications.isComplete { unreadable.insert(Self.blockedApplicationsKey) }
        if !websites.isComplete || normalizedWebsites.count != websites.entries.count {
            unreadable.insert(Self.blockedWebsitesKey)
        }
        if !presets.isComplete { unreadable.insert(Self.appPresetsKey) }
        unreadableListKeys = unreadable
    }

    /// What Start and Finish check, besides the built-in password managers.
    var userExclusions: DictationUserExclusions {
        DictationUserExclusions(applications: Set(blockedApplications.map(\.bundleIdentifier)), websites: blockedWebsites)
    }

    static func isBuiltInExclusion(_ bundleIdentifier: String) -> Bool {
        DictationDeliveryService.passwordManagerBundleIdentifiers.contains(bundleIdentifier)
    }

    /// Built-in password managers are already blocked and are never added; duplicates are ignored.
    func blockApplication(bundleIdentifier: String, name: String) {
        let identifier = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty, !Self.isBuiltInExclusion(identifier),
              !blockedApplications.contains(where: { $0.bundleIdentifier == identifier }) else { return }
        let entry = DictationBlockedApplication(bundleIdentifier: identifier, name: Self.displayName(name, identifier))
        let index = blockedApplications.firstIndex {
            $0.name.localizedStandardCompare(entry.name) == .orderedDescending
        } ?? blockedApplications.endIndex
        blockedApplications.insert(entry, at: index)
    }

    func unblockApplication(_ bundleIdentifier: String) {
        blockedApplications.removeAll { $0.bundleIdentifier == bundleIdentifier }
    }

    /// Returns false, and stores nothing, when the input is not a plain domain name.
    @discardableResult
    func blockWebsite(_ input: String) -> Bool {
        guard let domain = DictationWebsiteExclusion.normalizedDomain(input) else { return false }
        guard !blockedWebsites.contains(domain) else { return true }
        let index = blockedWebsites.firstIndex { $0 > domain } ?? blockedWebsites.endIndex
        blockedWebsites.insert(domain, at: index)
        return true
    }

    func unblockWebsite(_ domain: String) {
        blockedWebsites.removeAll { $0 == domain }
    }

    func appPreset(for bundleIdentifier: String?) -> DictationAppPreset? {
        guard let bundleIdentifier else { return nil }
        return appPresets.first { $0.bundleIdentifier == bundleIdentifier }
    }

    /// Adds, changes or (with nil) removes one app's preset. The mode type admits Quick modes only.
    func setPreset(_ mode: DictationQuickMode?, bundleIdentifier: String, name: String) {
        let identifier = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else { return }
        guard let mode else {
            appPresets.removeAll { $0.bundleIdentifier == identifier }
            return
        }
        if let existing = appPresets.firstIndex(where: { $0.bundleIdentifier == identifier }) {
            appPresets[existing].mode = mode
            return
        }
        let entry = DictationAppPreset(bundleIdentifier: identifier, name: Self.displayName(name, identifier), mode: mode)
        let index = appPresets.firstIndex {
            $0.name.localizedStandardCompare(entry.name) == .orderedDescending
        } ?? appPresets.endIndex
        appPresets.insert(entry, at: index)
    }

    /// The mode a recording that starts in this app uses: its preset, otherwise the Next recording choice.
    func quickMode(for bundleIdentifier: String?) -> DictationQuickMode {
        appPreset(for: bundleIdentifier)?.mode ?? mode
    }

    private static func displayName(_ name: String, _ identifier: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? identifier : trimmed
    }

    private func store<Entry: Encodable>(_ entries: [Entry], forKey key: String) {
        guard let defaults, let data = DictationExclusionStorage.encode(entries) else { return }
        defaults.set(data, forKey: key)
        // The unreadable entries of this list were just replaced, so they are no longer stored.
        if unreadableListKeys.contains(key) { unreadableListKeys.remove(key) }
    }
}
