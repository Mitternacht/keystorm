import Foundation

/// How long saved dictations (audio and text) stay on this Mac. The default keeps everything, as before.
enum DictationRetention: String, CaseIterable, Identifiable, Sendable {
    case forever, days90, days30, days7

    var id: String { rawValue }

    static let storageKey = "dictation.historyRetention.v1"
    /// This key once also offered "Don’t keep audio". That choice now lives in `AudioRetention`.
    static let legacyNoAudioRawValue = "noAudio"
    /// Recent audio stays for this long so a just-finished dictation can still be retried or played back.
    static let audioGraceSeconds: TimeInterval = 120

    var title: LocalizedStringResource {
        switch self {
        case .forever: "Never"
        case .days90: "After 90 days"
        case .days30: "After 30 days"
        case .days7: "After 7 days"
        }
    }

    /// Whole dictations (audio and text) go away after this many days.
    var days: Int? {
        switch self {
        case .days90: 90
        case .days30: 30
        case .days7: 7
        case .forever: nil
        }
    }

    /// Shown before a choice that deletes data on its own.
    var confirmationMessage: LocalizedStringResource {
        switch self {
        case .forever:
            "Recordings and transcripts stay on this Mac until you delete them."
        case .days90, .days30, .days7:
            "Dictations older than \(days ?? 0) days, with their audio and text, are permanently deleted now and automatically from now on."
        }
    }

    /// Anything other than Never removes data on its own, so choosing it needs a confirmation.
    var removesData: Bool { self != .forever }

    /// Dictations created before this date are deleted. Nil when retention never deletes whole dictations.
    func deletionCutoff(now: Date) -> Date? {
        days.map { now.addingTimeInterval(-Double($0) * 86_400) }
    }

    static func load(from defaults: UserDefaults = .standard) -> DictationRetention {
        defaults.string(forKey: storageKey).flatMap(DictationRetention.init(rawValue:)) ?? .forever
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }
}

/// Whether the audio of a finished dictation stays once it has been transcribed. Independent of how long
/// the dictation itself is kept, so "keep text for 90 days, never keep audio" is one combination.
enum AudioRetention: String, CaseIterable, Identifiable, Sendable {
    case keep, deleteAfterTranscription

    var id: String { rawValue }

    static let storageKey = "dictation.audioRetention.v1"

    var title: LocalizedStringResource {
        switch self {
        case .keep: "Keep with the dictation"
        case .deleteAfterTranscription: "Delete after transcription"
        }
    }

    var confirmationMessage: LocalizedStringResource {
        switch self {
        case .keep:
            "New recordings keep their audio. Audio that was already deleted can’t be brought back."
        case .deleteAfterTranscription:
            "The audio of finished dictations, including audio already saved, is deleted about two minutes after each dictation. Transcripts stay. Deleted audio can’t be recovered."
        }
    }

    var removesData: Bool { self == .deleteAfterTranscription }

    /// Audio recorded before this date is discarded. Nil when audio is kept.
    func audioCutoff(now: Date) -> Date? {
        removesData ? now.addingTimeInterval(-DictationRetention.audioGraceSeconds) : nil
    }

    static func load(from defaults: UserDefaults = .standard) -> AudioRetention {
        defaults.string(forKey: storageKey).flatMap(AudioRetention.init(rawValue:)) ?? .keep
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }
}

/// Both storage settings together, as the retention pass applies them.
struct DictationStoragePolicy: Equatable, Sendable {
    var history: DictationRetention
    var audio: AudioRetention

    static let keepEverything = DictationStoragePolicy(history: .forever, audio: .keep)

    var removesData: Bool { history.removesData || audio.removesData }

    static func load(from defaults: UserDefaults = .standard) -> DictationStoragePolicy {
        migrateLegacySetting(in: defaults)
        return DictationStoragePolicy(history: .load(from: defaults), audio: .load(from: defaults))
    }

    /// The single earlier setting stored "noAudio" under the history key. It meant: keep every dictation,
    /// drop its audio. Both keys are rewritten once, so later changes to either setting stay independent.
    static func migrateLegacySetting(in defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: DictationRetention.storageKey) == DictationRetention.legacyNoAudioRawValue else { return }
        if defaults.object(forKey: AudioRetention.storageKey) == nil {
            AudioRetention.deleteAfterTranscription.save(to: defaults)
        }
        DictationRetention.forever.save(to: defaults)
    }
}

/// What a deletion or retention pass did. Sessions in use are skipped, never forced.
struct DictationDeletionResult: Equatable, Sendable {
    var deleted = 0
    var skippedInUse = 0
    var failed = 0
    var firstError: String?

    var isEmpty: Bool { deleted == 0 && skippedInUse == 0 && failed == 0 }

    mutating func absorb(_ other: DictationDeletionResult) {
        deleted += other.deleted
        skippedInUse += other.skippedInUse
        failed += other.failed
        firstError = firstError ?? other.firstError
    }
}
