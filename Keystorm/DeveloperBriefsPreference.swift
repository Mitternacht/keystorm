import Foundation

/// The earlier document workflow ("Developer briefs"). Off by default: while off, its window, shortcuts,
/// read-back and settings stay out of sight and its global shortcuts are not registered. Nothing is deleted.
enum DeveloperBriefsPreference {
    static let storageKey = "app.developerBriefs.v1"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: storageKey)
    }
}

extension ShortcutAction {
    /// Shortcuts that only act on developer briefs. Hidden and unregistered while briefs are off.
    var isDeveloperBrief: Bool {
        switch self {
        case .toggleRecording, .recordEdit, .readSection, .pauseResumeReadback, .undoBriefEdit, .insertClipboard: true
        case .showWorkspace, .toggleDictation, .pauseResumeDictation: false
        }
    }

    /// Dictation first, in the order a person reaches for them; brief shortcuts after.
    static let dictationActions: [ShortcutAction] = [.toggleDictation, .pauseResumeDictation, .showWorkspace]
    static let developerBriefActions: [ShortcutAction] = allCases.filter(\.isDeveloperBrief)
}
