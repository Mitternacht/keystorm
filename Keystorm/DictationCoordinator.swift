import AppKit
import Foundation
import Observation

struct DictationRecordingHandle: Equatable, Sendable {
    var sessionID: UUID
    var takeID: UUID
}

enum DictationFlowState: String, Sendable {
    case idle, starting, recording, paused, processing, ready, failed
}

/// What a processing Finish is doing, for the HUD title. Speech-model loading happens inside the backend's
/// completion and is not reported to the coordinator, so it shows as transcribing.
enum DictationProcessingPhase: Sendable {
    case transcribing, cleaning, inserting
}

enum DictationCaptureStatus: Equatable, Sendable {
    case recording, paused
    /// Audio may be missing, so automatic insertion is off.
    case interrupted(String)
    /// The microphone stopped without losing audio (route change, sleep, stall). The saved audio is intact and the
    /// destination is still held, so Resume re-opens the input and Finish inserts what was captured.
    case suspended(String)
}

/// Capture has stopped, even if its cancelled status could not be written to History.
struct DictationCancellationSaveFailure: LocalizedError {
    let underlying: Error
    var errorDescription: String? { underlying.localizedDescription }
}

@MainActor
protocol DictationRecordingBackend: AnyObject {
    /// Turns the microphone on at the shortcut press, holding its audio in memory until `dictationBegin` claims it,
    /// so the first words are not lost to the destination check and setup. Never prompts for access.
    func dictationArmMicrophone()
    /// Drops an armed microphone that no take claimed, with its audio. Safe to call at any time.
    func dictationDisarmMicrophone()
    /// Deletes a cancelled take's whole dictation, audio included, when the press that started it was an accident.
    /// Returns whether it is gone.
    func dictationDiscard(sessionID: UUID) async -> Bool
    func dictationBegin() async throws -> DictationRecordingHandle
    func dictationBegin(mode: DictationQuickMode) async throws -> DictationRecordingHandle
    func dictationTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                            mode: DictationOutputMode, context: DictationContextSnapshot?) async throws -> DictationTransformResult
    func dictationApplyTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                                 result: DictationTransformResult, context: DictationContextSnapshot?) async throws -> DictationRecordingMetadata
    func dictationLongTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
        mode: DictationOutputMode) async throws -> LongDictationTransformResult
    func dictationApplyLongTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
        result: LongDictationTransformResult) async throws -> DictationRecordingMetadata
    func dictationPause(_ handle: DictationRecordingHandle) async throws
    func dictationResume(_ handle: DictationRecordingHandle) async throws
    func dictationComplete(_ handle: DictationRecordingHandle) async throws -> DictationTextRevision
    func dictationMetadata(_ handle: DictationRecordingHandle) -> DictationRecordingMetadata?
    /// A caution for the result of the last Finish (a passage that may be missing words), or nil.
    func dictationCompletionNotice(_ handle: DictationRecordingHandle) -> String?
    /// Transcribes an audio or video file into a saved Long-recording dictation and returns its handle.
    func dictationTranscribeFile(_ url: URL) async throws -> DictationRecordingHandle
    func dictationCaptureStatus(_ handle: DictationRecordingHandle) -> DictationCaptureStatus?
    func dictationCancel(_ handle: DictationRecordingHandle) async throws
    func dictationTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                            mode: DictationOutputMode) async throws -> DictationTransformResult
    func dictationApplyTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                                 result: DictationTransformResult) async throws -> DictationRecordingMetadata
    func dictationSelectOutput(_ handle: DictationRecordingHandle, id: UUID) async throws -> DictationRecordingMetadata
    func dictationSetLearningScope(_ handle: DictationRecordingHandle, appBundleID: String?) async throws
    func dictationSetPurpose(_ handle: DictationRecordingHandle, purpose: DictationRecordingPurpose) async throws
    func dictationSetForegroundProcessing(_ handle: DictationRecordingHandle, active: Bool)
    var dictationExternalCorrectionConsentID: UUID? { get }
    func dictationObserveExternalCorrectionConsentChanges(_ onChange: @escaping @MainActor () -> Void) -> (any ExternalCorrectionCancellation)?
    func dictationObservedExternalCorrection(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                                             observation: ExternalCorrectionObservation) async
    func dictationUserEdited(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                             edited: DictationTextRevision) async
    func dictationSave(_ handle: DictationRecordingHandle, state: DictationRecordingState,
                       revision: DictationTextRevision?, delivery: DictationDelivery?, failure: String?) async throws
}

extension DictationRecordingBackend {
    func dictationArmMicrophone() {}
    func dictationDisarmMicrophone() {}
    func dictationDiscard(sessionID: UUID) async -> Bool { false }
    func dictationCompletionNotice(_ handle: DictationRecordingHandle) -> String? { nil }
    func dictationTranscribeFile(_ url: URL) async throws -> DictationRecordingHandle {
        throw KeystormError.message("This build cannot transcribe files.")
    }
    var dictationExternalCorrectionConsentID: UUID? { nil }
    func dictationObserveExternalCorrectionConsentChanges(_ onChange: @escaping @MainActor () -> Void) -> (any ExternalCorrectionCancellation)? { nil }
    func dictationObservedExternalCorrection(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                                             observation: ExternalCorrectionObservation) async { }
    func dictationLongTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
        mode: DictationOutputMode) async throws -> LongDictationTransformResult {
        throw KeystormError.message("Long local previews are unavailable for this recording.")
    }
    func dictationApplyLongTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
        result: LongDictationTransformResult) async throws -> DictationRecordingMetadata {
        throw KeystormError.message("Long output versions are unavailable for this recording.")
    }
    func dictationSetLearningScope(_ handle: DictationRecordingHandle, appBundleID: String?) async throws { }
    func dictationSetPurpose(_ handle: DictationRecordingHandle, purpose: DictationRecordingPurpose) async throws { }
    func dictationSetForegroundProcessing(_ handle: DictationRecordingHandle, active: Bool) { }
    func dictationUserEdited(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                             edited: DictationTextRevision) async { }
    func dictationTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                            mode: DictationOutputMode, context: DictationContextSnapshot?) async throws -> DictationTransformResult {
        try await dictationTransform(handle, source: source, mode: mode)
    }
    func dictationApplyTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                                 result: DictationTransformResult, context: DictationContextSnapshot?) async throws -> DictationRecordingMetadata {
        try await dictationApplyTransform(handle, source: source, result: result)
    }
    func dictationBegin(mode: DictationQuickMode) async throws -> DictationRecordingHandle {
        try await dictationBegin()
    }
    func dictationTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                            mode: DictationOutputMode) async throws -> DictationTransformResult {
        throw KeystormError.message("Local AI previews are unavailable for this recording.")
    }
    func dictationApplyTransform(_ handle: DictationRecordingHandle, source: DictationTextRevision,
                                 result: DictationTransformResult) async throws -> DictationRecordingMetadata {
        throw KeystormError.message("This recording does not support saved output versions.")
    }
    func dictationSelectOutput(_ handle: DictationRecordingHandle, id: UUID) async throws -> DictationRecordingMetadata {
        throw KeystormError.message("This recording does not support saved output versions.")
    }
    func dictationCaptureStatus(_ handle: DictationRecordingHandle) -> DictationCaptureStatus? { nil }
    func dictationCancel(_ handle: DictationRecordingHandle) async throws {
        try await dictationPause(handle)
        try await saveStoppedDictation(handle)
    }

    func saveStoppedDictation(_ handle: DictationRecordingHandle) async throws {
        do { try await dictationSave(handle, state: .cancelled, revision: nil, delivery: nil, failure: nil) }
        catch { throw DictationCancellationSaveFailure(underlying: error) }
    }
}

/// One serialized capture -> durable transcription -> at-most-once delivery operation.
@MainActor @Observable
final class DictationCoordinator {
    private(set) var state: DictationFlowState = .idle {
        didSet {
            if state != .starting && state != .processing, processingCueID != nil { processingCueID = nil }
            announceStateChange(from: oldValue)
        }
    }
    var resultText = "" {
        didSet { saveEditedResult() }
    }
    private(set) var message = "Choose Start dictation to record here." {
        didSet { messageRevision &+= 1 }
    }
    /// Advances on every `message` assignment, so views can announce a repeated identical status
    /// such as a second Copy. Paths that may re-run without a user action must not reassign an unchanged message.
    private(set) var messageRevision = 0
    /// The message revision this coordinator already spoke itself; views skip it so it is heard once.
    private(set) var spokenMessageRevision: Int?
    private(set) var destinationLabel = "Copy after recording"
    private(set) var handle: DictationRecordingHandle?
    private(set) var wantsRecordingHUD = false
    /// Set by the HUD's Dismiss, or after a delivered result was shown briefly. Keeps the HUD hidden for this take
    /// until the next Start or another take.
    private(set) var recordingHUDDismissed = false
    /// The latest Finish confirmed an insertion or sent a paste, so its result needs no Copy.
    private(set) var deliveredOnFinish = false
    /// A live dictation can show progress while opening its microphone or finishing its text.
    private(set) var processingCueID: UUID?
    private(set) var processingPhase: DictationProcessingPhase = .transcribing
    let preferences: DictationPreferences
    private(set) var contextStatus = "Context off"
    private(set) var contextProfile: DictationContextProfile?
    @ObservationIgnored private var capturedContext: DictationContextSnapshot?
    private(set) var captureMode: DictationQuickMode = .verbatim
    private(set) var recordingPurpose: DictationRecordingPurpose = .quick
    private(set) var outputMode: DictationOutputMode = .verbatim
    private(set) var outputVersions: [DictationOutputRevision] = []
    private(set) var activeOutputID: UUID?
    private(set) var transformPreview: DictationTransformResult?
    private(set) var longTransformPreview: LongDictationTransformResult?
    var hasTransformPreview: Bool { transformPreview != nil || longTransformPreview != nil }
    private(set) var isTransforming = false
    private var transformCancellable = false
    @ObservationIgnored private var transformTask: Task<Void, Never>?
    @ObservationIgnored private var transformGeneration = UUID()
    @ObservationIgnored private var previewSource: DictationTextRevision?
    var canCancelTransform: Bool { isTransforming && transformCancellable }
    var reservesCapture: Bool { hasActiveRecording || isTransforming }
    @ObservationIgnored private let backend: any DictationRecordingBackend
    @ObservationIgnored private let deliveryService: DictationDeliveryService
    private var target: DictationCapturedTarget?
    @ObservationIgnored private var captureFailure: DictationCaptureFailure?

    /// The intended destination, never a claim that Finish has already delivered the text.
    var recordingDestination: LocalizedStringResource? {
        guard state == .recording else { return nil }
        if recordingPurpose == .longRecording { return "Saves in Keystorm" }
        if let app = target?.descriptor,
           !preferences.blockedApplications.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) {
            return "Dictating to \(app.appName)"
        }
        return preferences.copyWhenNotInserted ? "Copies to clipboard" : "Saves in Keystorm"
    }

    @ObservationIgnored private var revision: DictationTextRevision?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var correctionGeneration = UUID()
    @ObservationIgnored private var correctionSubmission: Task<Void, Never>?
    @ObservationIgnored private var correctionConsentObservation: (any ExternalCorrectionCancellation)?
    @ObservationIgnored private var transition = false
    private var cancelling = false
    private var delivering = false
    private var committingOutput = false
    @ObservationIgnored private var captureInterruption: String?
    /// Set while the microphone is stopped without lost audio (route change, sleep, stall). Unlike an interruption it
    /// keeps the destination, so Finish can still insert.
    @ObservationIgnored private var captureSuspension: String?
    /// Why Clean or Email failed on the latest Finish, when the raw transcript went out in its place. The HUD and
    /// result view can show it; it clears when the next dictation starts.
    private(set) var cleanupFailureReason: String?
    /// A Start/Finish press that arrived while Start was still opening the microphone; it finishes once recording begins.
    @ObservationIgnored private var finishRequestedWhileStarting = false
    @ObservationIgnored private var beforeDestinationCheck: (state: DictationFlowState, wantsHUD: Bool)?
    /// How long a delivered result stays in the HUD before it hides; replaceable so tests need not wait.
    @ObservationIgnored var recordingHUDAutoHideDelay: Duration = .seconds(4)
    @ObservationIgnored private var recordingHUDAutoHide: Task<Void, Never>?
    /// The clipboard Copy writes to; replaceable so tests never touch the user's clipboard.
    @ObservationIgnored var pasteboard: NSPasteboard = .general
    @ObservationIgnored private var pendingEdits: [UUID: DictationTextRevision] = [:]
    @ObservationIgnored private var editLearningSources: [UUID: DictationTextRevision] = [:]
    @ObservationIgnored private var editSaves: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var editSaveTokens: [UUID: UUID] = [:]
    /// Speaks flow status for VoiceOver; replaceable so tests can observe announcements.
    @ObservationIgnored var announceStatus: @MainActor (String) -> Void = DictationCoordinator.postStatusAnnouncement
    @ObservationIgnored private var announcesStateChanges = true
    @ObservationIgnored private var announcesCancellation = false
    /// Set immediately before a failure settles into `.ready` or `.failed`, so that one transition
    /// speaks the complete final message (the reason) instead of the bare state name.
    @ObservationIgnored private var announcesSettleMessage = false
    var hasActiveRecording: Bool { cancelling || [.starting, .recording, .paused, .processing].contains(state) }
    var canCancel: Bool { hasActiveRecording && !cancelling && !delivering }
    var isTransitioning: Bool { transition || cancelling || isTransforming || state == .starting || state == .processing }
    /// Whether the last confirmed insertion is on offer for undo, and in which app. The menu item, shortcut and HUD
    /// button observe this.
    var insertionUndo: DictationUndoState { deliveryService.undoState }

    /// Undoes the last confirmed insertion when its destination is provably unchanged since; otherwise changes
    /// nothing and says why in `message`. Refused while a recording is in progress.
    @discardableResult
    func undoLastInsertion() async -> DictationUndoReceipt {
        guard !hasActiveRecording, !isTransitioning else {
            return DictationUndoReceipt(outcome: .refused,
                message: "Finish or cancel the current recording before undoing the last dictation.", destination: nil)
        }
        let receipt = await deliveryService.undoLastInsertion(exclusions: preferences.userExclusions)
        message = receipt.message
        return receipt
    }

    init(backend: any DictationRecordingBackend, delivery: DictationDeliveryService? = nil,
         preferences: DictationPreferences? = nil) {
        self.backend = backend
        self.preferences = preferences ?? DictationPreferences()
        deliveryService = delivery ?? DictationDeliveryService()
    }

    /// VoiceOver focus never reaches the nonactivating HUD while the user dictates into another app,
    /// so each real flow transition is spoken once. Message updates and clock ticks never announce.
    private func announceStateChange(from previous: DictationFlowState) {
        // A settle request covers only the assignment that follows it, spoken or not.
        let settleMessage = announcesSettleMessage && !message.isEmpty
        announcesSettleMessage = false
        // Intermediate states while cancelling stay silent; the cancel outcome is spoken once below.
        guard announcesStateChanges, !cancelling, beforeDestinationCheck == nil else { return }
        let cancelled = announcesCancellation
        announcesCancellation = false
        let announcement: String
        if cancelled {
            // A cancel that could not finish keeps the recording active.
            announcement = state == .recording ?
                String(localized: "Cancellation needs attention",
                       comment: "VoiceOver announcement when cancelling a dictation did not finish") :
                String(localized: "Dictation cancelled", comment: "VoiceOver announcement after a dictation is cancelled")
        } else {
            guard state != previous else { return }
            switch state {
            case .idle: return
            case .starting:
                announcement = String(localized: "Starting", comment: "VoiceOver announcement while dictation is starting")
            case .recording:
                announcement = String(localized: "Recording", comment: "VoiceOver announcement when dictation records or resumes")
            case .paused:
                announcement = captureInterruption == nil && captureSuspension == nil ?
                    String(localized: "Paused", comment: "VoiceOver announcement when dictation recording pauses") :
                    String(localized: "Recording interrupted and paused",
                           comment: "VoiceOver announcement when the microphone stops unexpectedly and the recording pauses")
            case .processing:
                announcement = String(localized: "Transcribing", comment: "VoiceOver announcement while saved audio is transcribed")
            case .ready:
                // During delivery the message already holds the outcome, such as "Pasted into Notes."
                if delivering && !message.isEmpty {
                    announcement = message
                } else if settleMessage {
                    announcement = String(localized: "Ready to copy. \(message)",
                        comment: "VoiceOver announcement when a dictation step failed but saved text is ready. The placeholder is the complete reason and next step.")
                } else {
                    announcement = String(localized: "Ready to copy", comment: "VoiceOver announcement when transcribed text is ready")
                }
            case .failed:
                announcement = settleMessage ?
                    String(localized: "Dictation failed. \(message)",
                           comment: "VoiceOver announcement when dictation fails. The placeholder is the reason.") :
                    String(localized: "Dictation failed", comment: "VoiceOver announcement when dictation fails")
            }
        }
        announceStatus(announcement)
    }

    /// Appended to the delivery outcome when Clean or Email failed and the raw transcript went out instead.
    private static let cleanupFailedNote = " Cleanup failed. Keystorm used the original transcript."

    /// Settles a failure with its complete message already in place, so the transition is spoken once
    /// with the reason and the status line does not repeat it after the state changed.
    private func settleFailure(_ state: DictationFlowState) {
        announcesSettleMessage = true
        self.state = state
        announcesSettleMessage = false
        if state == .failed { scheduleFailureHUDDismissal() }
    }

    /// Drops the captured destination without delivering it. A captured paste-fallback destination may hold
    /// accessibility mode Keystorm turned on for that app; releasing turns it off again. Delivery releases
    /// its own target, so a target handed to `deliver` is never released here.
    private func releaseTarget() {
        guard let target else { return }
        self.target = nil
        deliveryService.releaseCapturedTarget(target)
    }

    private static func postStatusAnnouncement(_ text: String) {
        // Unit tests may run without an application object.
        guard let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }

    private func clearCapturedContext() {
        capturedContext = nil
        contextProfile = nil
        contextStatus = "Context off"
    }

    func newDraft() {
        guard !hasActiveRecording, !isTransitioning else { return }
        stopExternalCorrectionObservation()
        clearCapturedContext()
        state = .idle
        wantsRecordingHUD = false
        transformPreview=nil; longTransformPreview=nil; previewSource=nil
        outputMode = .verbatim; outputVersions = []; activeOutputID = nil
        recordingPurpose = .quick
        handle = nil
        revision = nil
        releaseTarget()
        resultText = ""
        destinationLabel = "Copy after recording"
        message = "Choose Start dictation to record here."
    }

    func toggle() {
        switch state {
        case .idle, .ready, .failed: start()
        case .recording, .paused: finish()
        // A second press while the microphone is still opening must not be lost; it finishes once recording begins.
        case .starting:
            finishRequestedWhileStarting = true
            dismissRecordingHUD()
        case .processing: break
        }
    }

    func startLongRecording() { start(longRecording: true) }

    /// Transcribes an audio or video file as a Long recording. The file is read, saved and finished like a
    /// recording; when done, the result opens like any saved dictation. Cancel stops it.
    func transcribeFile(_ url: URL) {
        guard !reservesCapture, !isTransitioning else { return }
        stopExternalCorrectionObservation()
        clearCapturedContext()
        releaseTarget()
        transformPreview = nil; longTransformPreview = nil; previewSource = nil
        outputMode = .verbatim; outputVersions = []; activeOutputID = nil
        recordingPurpose = .longRecording
        captureMode = .verbatim
        handle = nil
        revision = nil
        resultText = ""
        destinationLabel = "Editor after transcription"
        wantsRecordingHUD = false
        processingPhase = .transcribing
        message = "Reading and transcribing “\(url.lastPathComponent)” on this Mac…"
        state = .processing
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let finished = try await self.backend.dictationTranscribeFile(url)
                guard !Task.isCancelled, !self.cancelling else { return }
                // `restore` refuses while a transcription is processing; this one has just ended.
                self.state = .idle
                self.restore(finished)
                if let notice = self.backend.dictationCompletionNotice(finished) { self.message += " " + notice }
            } catch {
                guard !self.cancelling else { return }
                self.message = error.localizedDescription
                self.recordingPurpose = .quick
                self.settleFailure(.failed)
            }
        }
    }

    private func start(longRecording: Bool = false) {
        guard !reservesCapture, !isTransitioning else { return }
        recordingHUDDismissed = false
        recordingHUDAutoHide?.cancel()
        stopExternalCorrectionObservation()
        // Sample the original app before opening the microphone or presenting UI. Only pre-roll may run while
        // Accessibility checks the destination. A blocked app or known secure-input holder never arms it.
        let app = longRecording ? nil : deliveryService.applicationAtStart()
        let exclusions = preferences.userExclusions
        if longRecording || deliveryService.mayStartMicrophoneEarly(in: app, exclusions: exclusions) {
            backend.dictationArmMicrophone()
        }
        releaseTarget()
        let contextSettings = preferences.contextSettings
        let pasteIntoOtherApps = preferences.pasteIntoOtherApps
        let defaultMode = preferences.mode
        let preset = preferences.appPreset(for: app?.bundleIdentifier)
        let previous = (state: state, wantsHUD: wantsRecordingHUD)
        beforeDestinationCheck = previous
        wantsRecordingHUD = false
        finishRequestedWhileStarting = false
        state = .starting
        operation = Task { [weak self] in
            guard let self else { return }
            defer {
                self.finishRequestedWhileStarting = false
                self.backend.dictationDisarmMicrophone()
            }
            let capture: DictationStartCapture
            if longRecording {
                capture = DictationStartCapture(target: .unavailable(.unsupportedApplication), context: nil)
            } else {
                capture = await self.deliveryService.captureForStart(in: app, contextSettings: contextSettings,
                    pasteIntoOtherApps: pasteIntoOtherApps, exclusions: exclusions)
            }
            guard !Task.isCancelled, !self.cancelling else {
                if case .ready(let captured) = capture.target { self.deliveryService.releaseCapturedTarget(captured) }
                return
            }
            if case .unavailable(let reason) = capture.target, reason.blocksRecording {
                self.state = previous.state
                self.beforeDestinationCheck = nil
                self.destinationLabel = "Copy after recording"
                self.message = reason.message
                self.clearCapturedContext()
                if previous.state == .idle {
                    self.wantsRecordingHUD = true
                    self.settleFailure(.failed)
                } else {
                    self.wantsRecordingHUD = previous.state == .failed && previous.wantsHUD
                    if self.announcesStateChanges {
                        self.spokenMessageRevision = self.messageRevision
                        self.announceStatus(self.message)
                    }
                    if previous.state == .failed { self.scheduleFailureHUDDismissal() }
                }
                return
            }
            self.beforeDestinationCheck = nil
            let startPreset = capture.applicationBundleIdentifier == nil ? nil : preset
            await self.beginCapture(capture, longRecording: longRecording, previousState: previous.state,
                                    defaultMode: defaultMode, preset: startPreset, contextMode: contextSettings.mode)
        }
    }

    private func beginCapture(_ startCapture: DictationStartCapture, longRecording: Bool, previousState: DictationFlowState,
                              defaultMode: DictationQuickMode, preset: DictationAppPreset?, contextMode: DictationContextMode) async {
        recordingPurpose = longRecording ? .longRecording : .quick
        capturedContext = startCapture.context
        contextProfile = capturedContext?.profile
        contextStatus = capturedContext == nil ?
            (contextMode == .off ? "Context off" : "Context unavailable") :
            (capturedContext?.availability == .nearbyText ? "Nearby text" : "App context")
        switch startCapture.target {
        case .ready(let captured):
            captureFailure = nil
            target = captured
            switch captured.strategy {
            case .qualifiedTextEdit:
                destinationLabel = captured.descriptor.appName
                message = "Choose Finish to insert the text in \(destinationLabel)."
            case .pasteFallback:
                destinationLabel = "Paste into \(captured.descriptor.appName)"
                message = "Choose Finish to paste into \(captured.descriptor.appName)."
            }
        case .unavailable(let reason):
            captureFailure = longRecording ? nil : reason
            destinationLabel = "Copy after recording"
            message = reason.message
        }
        wantsRecordingHUD = true
        if !longRecording && !recordingHUDDismissed { processingCueID = UUID() }
        if longRecording {
            destinationLabel = "Editor after recording"
            message = "Choose Finish to open the transcript here."
            clearCapturedContext()
        }
        announceStateChange(from: previousState)
        captureMode = longRecording ? .verbatim : (preset?.mode ?? defaultMode)
        if let preset {
            message += " " + String(localized: "Using the \(String(localized: preset.mode.title)) preset for \(preset.name).",
                comment: "Appended to the recording status when an app preset chose the dictation mode. Placeholders: mode name, app name.")
        }
        transformPreview = nil
        longTransformPreview = nil
        previewSource = nil
        outputMode = .verbatim
        outputVersions = []
        activeOutputID = nil
        captureInterruption = nil
        captureSuspension = nil
        cleanupFailureReason = nil
        deliveredOnFinish = false
        resultText = ""
        revision = nil
        handle = nil
        do {
            handle = try await backend.dictationBegin(mode: captureMode)
            if let handle {
                try await backend.dictationSetLearningScope(handle, appBundleID: target?.descriptor.bundleIdentifier)
                try await backend.dictationSetPurpose(handle, purpose: recordingPurpose)
            }
            guard !Task.isCancelled, !cancelling else { return }
            state = .recording
            if finishRequestedWhileStarting { finish() }
        } catch {
            guard !cancelling else { return }
            let failure = error.localizedDescription
            if let handle { try? await backend.dictationCancel(handle) }
            clearCapturedContext()
            releaseTarget()
            message = failure
            settleFailure(.failed)
        }
    }

    func pauseResume() {
        guard !isTransitioning, let handle, state == .recording || state == .paused else { return }
        let resuming = state == .paused
        if resuming { wantsRecordingHUD = true }
        transition = true
        operation = Task { [weak self] in
            guard let self else { return }
            defer { self.transition = false }
            do {
                if resuming { try await self.backend.dictationResume(handle) }
                else { try await self.backend.dictationPause(handle) }
                guard !Task.isCancelled, !self.cancelling else { return }
                if resuming { self.captureInterruption = nil; self.captureSuspension = nil }
                self.state = resuming ? .recording : .paused
                self.message = resuming ? "Recording." : "Recording paused."
            } catch { self.message = error.localizedDescription }
        }
    }

    func finish() {
        guard !isTransitioning, let handle, state == .recording || state == .paused || state == .failed else { return }
        let previouslyDismissed = recordingHUDDismissed
        let showCue = wantsRecordingHUD && recordingPurpose == .quick && state != .failed &&
            (!previouslyDismissed || finishRequestedWhileStarting)
        dismissRecordingHUD()
        if showCue { processingCueID = UUID() }
        let requestedMode = captureMode
        backend.dictationSetForegroundProcessing(handle, active: true)
        // An app blocked during the recording gets no context, like one blocked at Start: what was read from it
        // then never reaches the text model now.
        let destinationBlocked = target.map {
            preferences.userExclusions.applications.contains($0.descriptor.bundleIdentifier)
        } ?? false
        let context = !destinationBlocked && capturedContext?.isFresh() == true ? capturedContext : nil
        if capturedContext != nil && context == nil {
            clearCapturedContext()
            contextStatus = destinationBlocked ? "Context unavailable" : "Context expired"
        }
        deliveredOnFinish = false
        cleanupFailureReason = nil
        processingPhase = .transcribing
        state = .processing
        message = "Transcribing…"
        let interruptedBeforeFinish = captureInterruption != nil
        operation = Task { [weak self] in
            guard let self else { return }
            var deliveryAttempted = false
            var deliveryOutcome: DictationDeliveryOutcome?
            var copyReason = self.captureFailure?.explanation
            var clipboardMustBeKept = false
            var observationContext: (DictationCapturedTarget, DictationTextRevision, UUID)?
            do {
                defer {
                    self.delivering = false; self.committingOutput = false
                    self.clearCapturedContext()
                    self.backend.dictationSetForegroundProcessing(handle, active: false)
                }
                let source = try await self.backend.dictationComplete(handle)
                let completionNotice = self.backend.dictationCompletionNotice(handle)
                // An interruption before Finish only took the destination away; the saved audio was complete, so
                // its text still shows. One that arrives during Finish discards the result as before.
                if self.captureInterruption == nil || interruptedBeforeFinish {
                    self.revision = source
                    self.resultText = source.text
                }
                try Task.checkCancellation()
                var output = source
                if requestedMode.transformsOnFinish {
                    do {
                        output = try await self.transformOnFinish(source, mode: requestedMode, handle: handle, context: context)
                    } catch {
                        // A failed Clean must not cost the user their words. The raw transcript is already saved,
                        // so it goes out in Clean's place and the result says so. Cancellation, an interruption, or
                        // a saved source that changed underneath still end Finish as before.
                        guard !(error is CancellationError), !Task.isCancelled, !self.cancelling,
                              self.captureInterruption == nil || interruptedBeforeFinish,
                              (try? self.requireCurrentOutput(source, handle: handle)) != nil else { throw error }
                        self.committingOutput = false
                        self.cleanupFailureReason = error.localizedDescription
                        self.processingPhase = .inserting
                    }
                }
                if let target = self.target {
                    let requestID = UUID()
                    let pending = DictationDelivery(requestID: requestID, textRevisionID: output.id,
                        targetLabel: target.descriptor.appName)
                    // Completed output and a durable intent precede the external write.
                    try await self.backend.dictationSave(handle, state: .ready, revision: output, delivery: pending, failure: nil)
                    try Task.checkCancellation()
                    if requestedMode.transformsOnFinish { try self.requireCurrentOutput(output, handle: handle) }
                    deliveryAttempted = true
                    self.delivering = true
                    // Delivery owns the destination from here and releases it itself, so an interruption or
                    // shutdown during the write never releases a target mid-delivery.
                    self.target = nil
                    self.processingPhase = .inserting
                    self.message = (target.strategy == .pasteFallback ? "Pasting into " : "Confirming insertion in ") +
                        target.descriptor.appName + "…"
                    // Exclusions as they are now: an app or website blocked during the recording is never written to.
                    let receipt = await self.deliveryService.deliver(output.text, to: target, deliveryID: requestID,
                                                                     currentExclusions: { self.preferences.userExclusions })
                    let status: DictationDeliveryState
                    switch receipt.outcome {
                    case .confirmed: status = .inserted
                    case .failed: status = .failed
                    case .uncertain: status = .uncertain
                    case .targetChanged: status = .targetChanged
                    case .pasted: status = .pasted
                    }
                    deliveryOutcome = receipt.outcome
                    copyReason = receipt.message
                    clipboardMustBeKept = receipt.clipboardMustBeKept == true
                    self.deliveredOnFinish = receipt.outcome == .confirmed || receipt.outcome == .pasted
                    self.message = receipt.message + (self.cleanupFailureReason == nil ? "" : Self.cleanupFailedNote)
                    let attempted = DictationDelivery(requestID: requestID, textRevisionID: output.id,
                        targetLabel: receipt.destination.appName, state: status, detail: receipt.message)
                    // The write was already attempted, so its receipt must become durable even if this operation is
                    // cancelled now; otherwise the record stays pending. An unstructured task does not inherit
                    // cancellation. The operation still honours its own cancellation once the receipt is saved.
                    try await Task { @MainActor [output] in
                        try await self.backend.dictationSave(handle, state: .ready, revision: output,
                            delivery: attempted, failure: nil)
                    }.value
                    try Task.checkCancellation()
                    if receipt.outcome == .confirmed { observationContext = (target, output, requestID) }
                } else if self.cleanupFailureReason != nil {
                    self.message = "Cleanup failed. You can edit or copy the original transcript here."
                } else {
                    self.message = requestedMode.transformsOnFinish ?
                        (requestedMode == .email ? "Email text" : "Clean text") +
                        " saved locally. Find the original in Versions." :
                        "Your transcript is saved. You can edit or copy it here."
                }
                self.state = .ready
                if !self.deliveredOnFinish {
                    self.copyIfNotInserted(after: deliveryOutcome, clipboardMustBeKept: clipboardMustBeKept,
                        reason: copyReason, confirmation: (self.cleanupFailureReason == nil ? "" : "Cleanup failed. Keystorm used the original transcript. ") +
                            "Copied. Press ⌘V to paste.")
                }
                // The text is complete as far as the speech model went; say where it may not be.
                if let completionNotice, !self.message.contains(completionNotice) { self.message += " " + completionNotice }
            } catch {
                // Only a destination never handed to delivery is still held here.
                self.releaseTarget()
                if !deliveryAttempted { self.destinationLabel = "Copy after recording" }
                guard !self.cancelling else { return }
                if let interruption = self.captureInterruption {
                    self.recordingHUDDismissed = previouslyDismissed
                    self.state = .paused
                    // Before Finish the interruption alone explained the pause; now Finish itself also failed.
                    self.message = interruptedBeforeFinish && !(error is CancellationError) ?
                        interruption + " " + error.localizedDescription : interruption
                    return
                }
                if error is DictationNoSpeechError, self.revision == nil {
                    // Nothing was said: a tap on the hotkey, a silent pause. That is an empty result, not a failure,
                    // so the HUD closes without a red state. The recording stays in History.
                    try? await self.backend.dictationSave(handle, state: .cancelled, revision: nil, delivery: nil,
                        failure: error.localizedDescription)
                    guard !Task.isCancelled else { return }
                    self.wantsRecordingHUD = false
                    self.message = "No speech detected."
                    self.state = .idle
                    if self.announcesStateChanges {
                        self.spokenMessageRevision = self.messageRevision
                        self.announceStatus(self.message)
                    }
                    return
                }
                if requestedMode.transformsOnFinish, let metadata = self.backend.dictationMetadata(handle),
                   let saved = metadata.textRevision {
                    self.loadOutputMetadata(metadata)
                    self.revision = saved
                    self.resultText = saved.text
                }
                var failureMessage = error.localizedDescription
                if self.revision != nil, requestedMode.transformsOnFinish {
                    failureMessage += deliveryAttempted ?
                        " The text is saved. Check the destination before copying again." :
                        " Saved text is available to review or copy; nothing was inserted automatically."
                }
                // The complete message precedes the settle, so its single announcement includes the reason.
                self.message = failureMessage
                self.settleFailure(self.revision == nil ? .failed : .ready)
                if self.revision == nil {
                    try? await self.backend.dictationSave(handle, state: .failed, revision: nil, delivery: nil,
                        failure: error.localizedDescription)
                } else if !deliveryAttempted {
                    // Nothing was handed to the destination, so the saved text is copied like any other result.
                    self.copyIfNotInserted(after: nil, reason: error.localizedDescription,
                                           confirmation: "Copied. Press ⌘V to paste.")
                }
            }
            if let (destination, source, deliveryID) = observationContext {
                self.observeExternalCorrections(to: destination, source: source, handle: handle, deliveryID: deliveryID)
            }
        }
    }

    /// Clean and Email share one durable path: raw text is already saved; the transform must match every
    /// provenance field and pass its strict lexical validator before Original/output versions commit and
    /// delivery may start. Returns the committed output; any throw leaves the saved raw text as the current output.
    private func transformOnFinish(_ source: DictationTextRevision, mode requestedMode: DictationQuickMode,
                                   handle: DictationRecordingHandle,
                                   context: DictationContextSnapshot?) async throws -> DictationTextRevision {
        let finishMode = requestedMode.outputMode
        try requireCurrentOutput(source, handle: handle)
        processingPhase = .cleaning
        message = finishMode == .email ?
            "Formatting your email…" :
            "Cleaning up the transcript…"
        let cleaned = try await backend.dictationTransform(handle, source: source, mode: finishMode, context: context)
        try Task.checkCancellation()
        guard finishMode.preservesLexicalSequence,
              cleaned.mode == finishMode, cleaned.sourceRevisionID == source.id,
              cleaned.sourceSHA256 == DictationTransformPolicy.sourceDigest(source.text),
              cleaned.promptTemplateVersion == DictationTransformPolicy.templateVersion,
              cleaned.promptTemplateSHA256 == DictationTransformPolicy.promptTemplateSHA256(for: finishMode, context: context),
              cleaned.contextSHA256 == context?.digest,
              cleaned.generatedTokens > 0,
              cleaned.generatedTokens < DictationTransformPolicy.maxGeneratedTokens else {
            throw DictationTransformError.mismatchedResult
        }
        try DictationTransformPolicy.validateText(cleaned.text, source: source.text, mode: finishMode)
        try requireCurrentOutput(source, handle: handle)
        committingOutput = true
        let metadata = try await backend.dictationApplyTransform(handle, source: source, result: cleaned, context: context)
        committingOutput = false
        try Task.checkCancellation()
        try metadata.validateOutputHistory()
        guard metadata.id == handle.takeID,
              let saved = metadata.textRevision, saved.id == cleaned.jobID,
              metadata.activeOutputID == saved.id, metadata.outputMode == finishMode,
              saved.text.utf8.elementsEqual(cleaned.text.utf8),
              saved.rawText.utf8.elementsEqual(source.rawText.utf8),
              saved.sourceTranscriptIDs == source.sourceTranscriptIDs,
              let entry = metadata.outputHistory?.first(where: { $0.id == saved.id }),
              entry.sourceRevisionID == source.id, entry.sourceSHA256 == cleaned.sourceSHA256,
              entry.configurationID == cleaned.configurationID,
              entry.promptTemplateVersion == cleaned.promptTemplateVersion,
              entry.promptTemplateSHA256 == cleaned.promptTemplateSHA256,
              entry.contextSHA256 == cleaned.contextSHA256 else {
            throw DictationTransformError.mismatchedResult
        }
        try requireCurrentOutput(saved, handle: handle)
        loadOutputMetadata(metadata)
        revision = saved
        resultText = saved.text
        return saved
    }

    private func stopExternalCorrectionObservation() {
        correctionGeneration = UUID()
        correctionConsentObservation?.cancel(); correctionConsentObservation = nil
        deliveryService.stopCorrectionObservation()
        correctionSubmission?.cancel()
    }

    private func observeExternalCorrections(to target: DictationCapturedTarget, source: DictationTextRevision,
                                            handle: DictationRecordingHandle, deliveryID: UUID) {
        guard !Task.isCancelled, self.handle == handle, state == .ready, !isTransitioning,
              revision == source, resultText.utf8.elementsEqual(source.text.utf8),
              let consentID = backend.dictationExternalCorrectionConsentID,
              let metadata = backend.dictationMetadata(handle), metadata.textRevision == source,
              metadata.delivery?.state == .inserted, metadata.delivery?.requestID == deliveryID,
              metadata.delivery?.textRevisionID == source.id else { return }
        let generation = correctionGeneration
        let destinationBundleIdentifier = target.descriptor.bundleIdentifier
        let armed = deliveryService.startCorrectionObservation(to: target, deliveredText: source.text,
            deliveryID: deliveryID, isEnabled: { [weak self] in
                guard let self else { return false }
                // Blocking the app ends observation too, not just future dictation.
                return self.correctionGeneration == generation && self.handle == handle &&
                    !self.preferences.userExclusions.applications.contains(destinationBundleIdentifier) &&
                    self.state == .ready && !self.isTransitioning &&
                    self.revision == source && self.resultText.utf8.elementsEqual(source.text.utf8) &&
                    self.backend.dictationExternalCorrectionConsentID == consentID
            }, onObservation: { [weak self] observation in
                guard let self, self.correctionGeneration == generation,
                      self.handle == handle, self.state == .ready, !self.isTransitioning,
                      self.revision == source, self.backend.dictationExternalCorrectionConsentID == consentID else { return }
                self.correctionSubmission = Task { [weak self] in
                    guard let self, !Task.isCancelled, self.correctionGeneration == generation,
                          self.handle == handle, self.state == .ready, !self.isTransitioning,
                          self.revision == source, self.backend.dictationExternalCorrectionConsentID == consentID else { return }
                    await self.backend.dictationObservedExternalCorrection(handle, source: source, observation: observation)
                }
            })
        if armed {
            correctionConsentObservation = backend.dictationObserveExternalCorrectionConsentChanges { [weak self] in
                self?.stopExternalCorrectionObservation()
            }
            message += " Corrections in TextEdit can be collected briefly for Dictionary review."
        }
    }

    private func requireCurrentOutput(_ expected: DictationTextRevision, handle: DictationRecordingHandle) throws {
        guard let metadata = backend.dictationMetadata(handle), metadata.id == handle.takeID,
              metadata.textRevision == expected else {
            throw DictationTransformError.staleSource
        }
    }

    func restore(_ handle: DictationRecordingHandle) {
        guard !reservesCapture, !isTransitioning, let metadata = backend.dictationMetadata(handle) else { return }
        stopExternalCorrectionObservation()
        wantsRecordingHUD = false
        recordingHUDDismissed = false
        recordingHUDAutoHide?.cancel()
        transformPreview=nil; longTransformPreview=nil; previewSource=nil
        loadOutputMetadata(metadata)
        self.handle = handle
        captureMode = metadata.captureMode ?? .verbatim
        recordingPurpose = metadata.purpose ?? .quick
        captureFailure = nil
        clearCapturedContext()
        releaseTarget()
        revision = pendingEdits[handle.takeID] ?? metadata.textRevision
        if pendingEdits[handle.takeID] != nil { activeOutputID = nil }
        resultText = revision?.text ?? ""
        destinationLabel = "Copy after recording"
        // Opening a saved recording is a selection in the focused workspace, not a live transition.
        let announces = announcesStateChanges
        announcesStateChanges = false
        switch metadata.state {
        case .recording, .paused: state = .paused
        case .ready: state = .ready
        default: state = .failed
        }
        announcesStateChanges = announces
        message = state == .paused ? "Recording paused. Choose Resume or Finish." :
            (metadata.failureMessage ?? metadata.delivery?.detail ?? "Saved on this Mac.")
    }

    /// Audio tools operate only after the latest manual correction has reached durable storage.
    func flushForRecordingTools() async -> Bool {
        guard !reservesCapture, !isTransitioning, let handle else { return false }
        await editSaves[handle.takeID]?.value
        return self.handle == handle && !reservesCapture && !isTransitioning &&
            pendingEdits[handle.takeID] == nil
    }

    func audioSourceDidChange() {
        guard !reservesCapture, !isTransitioning, let handle else { return }
        pendingEdits[handle.takeID] = nil
        editLearningSources[handle.takeID] = nil
        restore(handle)
        message = "Audio version saved. Transcribe it to create a new current transcript. Earlier outputs remain in Versions."
    }

    /// Reprocessing saved audio stages a result in the editor, with no captured destination.
    func retranscribeSavedRecording() {
        guard !reservesCapture, !isTransitioning, let handle else { return }
        releaseTarget()
        stopExternalCorrectionObservation()
        clearCapturedContext()
        transformPreview=nil; longTransformPreview=nil; previewSource=nil
        processingPhase = .transcribing
        state = .processing
        message = "Transcribing the selected audio on this Mac…"
        backend.dictationSetForegroundProcessing(handle, active: true)
        operation = Task { [weak self] in
            guard let self else { return }
            defer { self.backend.dictationSetForegroundProcessing(handle, active: false) }
            do {
                await self.editSaves[handle.takeID]?.value
                try Task.checkCancellation()
                guard self.handle == handle, self.pendingEdits[handle.takeID] == nil else {
                    throw KeystormError.message("Save the current edit before transcribing this recording.")
                }
                let completed = try await self.backend.dictationComplete(handle)
                try Task.checkCancellation()
                guard self.handle == handle else { throw DictationTransformError.staleSource }
                self.revision = completed
                if let metadata = self.backend.dictationMetadata(handle) { self.loadOutputMetadata(metadata) }
                self.resultText = completed.text
                self.destinationLabel = "Copy after recording"
                self.wantsRecordingHUD = false
                self.message = "Transcript saved. Review, edit, transform, or copy it here."
                self.state = .ready
            } catch {
                self.message = error.localizedDescription
                self.settleFailure(.failed)
            }
        }
    }

    func prepareTransform(_ mode: DictationOutputMode) {
        guard state == .ready, !isTransitioning, let handle, let source = revision,
              !source.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stopExternalCorrectionObservation()
        wantsRecordingHUD = false
        transformPreview=nil; longTransformPreview=nil
        previewSource = nil
        isTransforming = true
        transformCancellable = true
        let generation = UUID()
        transformGeneration = generation
        message = "Preparing " + mode.displayTitle + " on this Mac…"
        backend.dictationSetForegroundProcessing(handle, active: true)
        transformTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.backend.dictationSetForegroundProcessing(handle, active: false)
                if self.transformGeneration == generation {
                    self.isTransforming = false
                    self.transformCancellable = false
                    self.transformTask = nil
                }
            }
            do {
                await self.editSaves[handle.takeID]?.value
                try Task.checkCancellation()
                guard self.handle == handle, self.revision?.id == source.id,
                      self.resultText.utf8.elementsEqual(source.text.utf8) else {
                    throw KeystormError.message("The source changed. Start a new preview from the current text.")
                }
                if source.text.utf8.count > DictationTransformPolicy.maxSourceUTF8 {
                    // Fail before any model load for modes that have no long, sectioned form.
                    guard LongDictationTransformService.supports(mode) else {
                        throw LongDictationTransformError.unsupportedMode
                    }
                    let result = try await self.backend.dictationLongTransform(handle, source: source, mode: mode)
                    try Task.checkCancellation()
                    guard self.transformGeneration == generation, self.handle == handle,
                          self.revision == source, self.resultText.utf8.elementsEqual(source.text.utf8),
                          result.sourceRevisionID == source.id, result.mode == mode,
                          result.sourceSHA256 == DictationTransformPolicy.sourceDigest(source.text) else {
                        throw DictationTransformError.staleSource
                    }
                    self.previewSource = source
                    self.longTransformPreview = result
                    self.message = "Review each section before you apply it. Keystorm keeps the original."
                } else {
                    let result = try await self.backend.dictationTransform(handle, source: source, mode: mode)
                    try Task.checkCancellation()
                    guard self.transformGeneration == generation, self.handle == handle,
                          self.revision?.id == source.id,
                          self.resultText.utf8.elementsEqual(source.text.utf8),
                          result.sourceRevisionID == source.id,
                          result.sourceSHA256 == DictationTransformPolicy.sourceDigest(source.text),
                          result.mode == mode else {
                        throw KeystormError.message("The source changed while generating. The saved text is unchanged.")
                    }
                    self.previewSource = source
                    self.transformPreview = result
                    self.message = "Review the preview before you apply it. Your saved text hasn’t changed."
                }
            } catch is CancellationError {
                if self.transformGeneration == generation { self.message = "Preview cancelled. Your saved text is unchanged." }
            } catch {
                if self.transformGeneration == generation { self.message = error.localizedDescription }
            }
        }
    }

    func cancelTransform() {
        guard canCancelTransform else { return }
        transformTask?.cancel()
        message = "Cancelling the local preview…"
    }

    func discardTransformPreview() {
        guard !isTransforming else { return }
        transformPreview=nil; longTransformPreview=nil
        previewSource = nil
        message = "Preview dismissed. Your saved text is unchanged."
    }

    func applyTransformPreview() {
        guard state == .ready, !isTransitioning, let handle, let source = previewSource,
              hasTransformPreview, revision?.id == source.id,
              resultText.utf8.elementsEqual(source.text.utf8) else { return }
        stopExternalCorrectionObservation()
        isTransforming = true
        transformCancellable = false
        message = "Saving the reviewed output…"
        let shortResult = transformPreview
        let longResult = longTransformPreview
        transformTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isTransforming = false; self.transformTask = nil }
            do {
                await self.editSaves[handle.takeID]?.value
                let metadata: DictationRecordingMetadata
                if let longResult {
                    metadata = try await self.backend.dictationApplyLongTransform(handle, source: source, result: longResult)
                } else if let shortResult {
                    metadata = try await self.backend.dictationApplyTransform(handle, source: source, result: shortResult)
                } else { throw DictationTransformError.staleSource }
                if self.pendingEdits[handle.takeID]?.id == source.id {
                    self.pendingEdits[handle.takeID] = nil
                    self.editLearningSources[handle.takeID] = nil
                }
                self.loadOutputMetadata(metadata)
                self.revision = metadata.textRevision
                self.resultText = metadata.textRevision?.text ?? ""
                self.transformPreview=nil; self.longTransformPreview=nil
                self.previewSource = nil
                self.message = "Applied. The original and earlier versions are available in Versions."
            } catch { self.message = error.localizedDescription }
        }
    }

    func selectOutput(_ id: UUID) {
        guard state == .ready, !isTransitioning, let handle else { return }
        stopExternalCorrectionObservation()
        wantsRecordingHUD = false
        isTransforming = true
        transformCancellable = false
        message = "Restoring the saved version…"
        let pendingRevisionID = pendingEdits[handle.takeID]?.id
        transformTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isTransforming = false; self.transformTask = nil }
            do {
                await self.editSaves[handle.takeID]?.value
                let metadata = try await self.backend.dictationSelectOutput(handle, id: id)
                if self.pendingEdits[handle.takeID]?.id == pendingRevisionID {
                    self.pendingEdits[handle.takeID] = nil
                    self.editLearningSources[handle.takeID] = nil
                }
                self.loadOutputMetadata(metadata)
                self.revision = metadata.textRevision
                self.resultText = metadata.textRevision?.text ?? ""
                self.transformPreview=nil; self.longTransformPreview=nil
                self.previewSource = nil
                self.message = "Restored. All saved versions are kept."
            } catch { self.message = error.localizedDescription }
        }
    }

    private func loadOutputMetadata(_ metadata: DictationRecordingMetadata) {
        outputMode = metadata.outputMode
        outputVersions = metadata.outputHistory ?? []
        activeOutputID = metadata.activeOutputID
    }

    func copyResult() {
        copyResult(confirmation: "Copied. Your edited text is saved locally.", announces: false)
    }

    /// Finish inserted nothing: its result goes on the clipboard through Copy's own path when the preference allows.
    /// An uncertain delivery is left alone: its text may have reached the destination, and a sent paste may have left
    /// its own staged result on the clipboard. Long recordings stay in the editor.
    /// A clipboard that could not be backed up for a paste is never replaced automatically either: the user copies.
    private func copyIfNotInserted(after outcome: DictationDeliveryOutcome?, clipboardMustBeKept: Bool = false,
                                   reason: String?, confirmation: String) {
        guard preferences.copyWhenNotInserted, recordingPurpose == .quick, !Task.isCancelled, !clipboardMustBeKept,
              outcome == nil || outcome == .failed || outcome == .targetChanged else { return }
        let status = reason.map { "\($0) \(confirmation)" } ?? confirmation
        copyResult(confirmation: status, announces: true, detail: status)
    }

    private func copyResult(confirmation: String, announces: Bool, detail: String? = nil) {
        guard state == .ready, !isTransitioning, let handle, let revision,
              resultText.utf8.elementsEqual(revision.text.utf8),
              !resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stopExternalCorrectionObservation()
        transition = true
        operation = Task { [weak self] in
            guard let self else { return }
            defer { self.transition = false }
            do {
                // Save edits first so the clipboard never becomes the only copy.
                await self.editSaves[handle.takeID]?.value
                try await self.backend.dictationSave(handle, state: .ready, revision: revision, delivery: nil, failure: nil)
                if self.pendingEdits[handle.takeID]?.id == revision.id { self.pendingEdits[handle.takeID] = nil }
                try Task.checkCancellation()
                self.pasteboard.clearContents()
                guard self.pasteboard.setString(revision.text, forType: .string) else {
                    throw KeystormError.message("The clipboard could not be written. Your text is saved locally.")
                }
                self.revision = revision
                self.message = confirmation
                // A copy the user did not ask for is spoken; VoiceOver focus never reaches the HUD.
                if announces, self.announcesStateChanges {
                    self.spokenMessageRevision = self.messageRevision
                    self.announceStatus(confirmation)
                }
                try await self.backend.dictationSave(handle, state: .ready, revision: revision,
                    delivery: DictationDelivery(requestID: UUID(), textRevisionID: revision.id, targetLabel: "Clipboard",
                                                state: .copied, detail: detail), failure: nil)
            } catch { self.message = error.localizedDescription }
        }
    }

    /// The HUD's Dismiss keeps it hidden for this take; the next Start shows it again.
    func dismissRecordingHUD() {
        processingCueID = nil
        recordingHUDAutoHide?.cancel()
        recordingHUDDismissed = true
    }

    private func scheduleFailureHUDDismissal() {
        recordingHUDAutoHide?.cancel()
        let delay = recordingHUDAutoHideDelay
        recordingHUDAutoHide = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, self?.state == .failed else { return }
            self?.recordingHUDDismissed = true
        }
    }

    /// Cancel never deletes acknowledged audio and drops the insertion capability immediately.
    func cancel() { cancel(discarding: false) }

    /// An accidental take is deleted after cancellation releases the capture reservation.
    private func cancel(discarding: Bool) {
        guard canCancel else { return }
        dismissRecordingHUD()
        let unfinishedDestination = beforeDestinationCheck
        // While starting, the start operation still owns an armed microphone: its own exit turns it off. Turning
        // it off here would only make that start open a second one.
        if state != .starting || unfinishedDestination != nil { backend.dictationDisarmMicrophone() }
        stopExternalCorrectionObservation()
        cancelling = true
        announcesCancellation = true
        clearCapturedContext()
        releaseTarget()
        destinationLabel = "Copy after recording"
        message = discarding ? "Cancelling…" : "Cancelling. Keeping saved audio…"
        let previous = operation
        previous?.cancel()
        let existingHandle = handle
        let interruptProcessing = state == .processing && !committingOutput
        operation = Task { [weak self] in
            guard let self else { return }
            var failure: String?
            var microphoneMayBeActive = false
            func stopCapture(_ handle: DictationRecordingHandle) async {
                do { try await self.backend.dictationCancel(handle) }
                catch {
                    failure = error.localizedDescription
                    microphoneMayBeActive = !(error is DictationCancellationSaveFailure)
                }
            }
            if interruptProcessing, let existingHandle { await stopCapture(existingHandle) }
            await previous?.value
            if let unfinishedDestination {
                // This Start only had microphone pre-roll. The previous settled handle still belongs to History.
                self.beforeDestinationCheck = nil
                self.wantsRecordingHUD = unfinishedDestination.wantsHUD
                self.cancelling = false
                self.state = unfinishedDestination.state
                self.message = discarding ? "Choose Start dictation to record here." : "Cancelled. Nothing was inserted."
                return
            }
            if !interruptProcessing || existingHandle == nil, let startedHandle = self.handle {
                await stopCapture(startedHandle)
            }
            var discardSessionID: UUID?
            if let handle = self.handle {
                do { try await self.backend.dictationSave(handle, state: .cancelled, revision: nil, delivery: nil, failure: failure) }
                catch { failure = error.localizedDescription }
                // Only a take that was cancelled cleanly is deleted; one still recording keeps its audio.
                if discarding, failure == nil {
                    discardSessionID = handle.sessionID
                } else if let metadata = self.backend.dictationMetadata(handle), let saved = metadata.textRevision {
                    self.loadOutputMetadata(metadata)
                    self.revision = saved
                    self.resultText = saved.text
                }
            }
            self.transition = false
            self.cancelling = false
            if let failure {
                self.message = "Cancellation needs attention: " + failure
                if microphoneMayBeActive {
                    self.recordingHUDDismissed = false
                    self.state = .recording
                } else {
                    self.wantsRecordingHUD = false
                    self.settleFailure(.failed)
                }
            } else if discarding {
                self.handle = nil
                self.revision = nil
                self.resultText = ""
                self.wantsRecordingHUD = false
                self.state = .idle
                self.message = "Choose Start dictation to record here."
                let revision = self.messageRevision
                if let discardSessionID, !(await self.backend.dictationDiscard(sessionID: discardSessionID)),
                   self.state == .idle, self.messageRevision == revision {
                    self.message = "Cancelled. The recording could not be removed from History; delete it there."
                }
            } else {
                self.state = self.revision == nil ? .idle : .ready
                self.message = "Cancelled. Saved audio is kept in History; nothing was inserted."
            }
        }
    }

    /// A start press that turned out to be a key chord (Fn+Delete, Fn+arrow, Right ⌥+L). The user never meant to
    /// dictate, so the take is cancelled like any other, then deleted with its audio instead of kept in History.
    func discardAccidentalStart() {
        // Paused too: a headset switching profiles inside the chord window pauses the take.
        guard canCancel, [.starting, .recording, .paused].contains(state) else { return }
        cancel(discarding: true)
    }

    /// Consume only the selected recording's backend status, outside observation tracking.
    func reconcileCaptureStatus(_ status: DictationCaptureStatus?) {
        guard let status, !cancelling, !transition,
              state == .recording || state == .paused || state == .processing else { return }
        switch status {
        case .recording:
            // A processing operation owns its transitions, never a clock/metadata observer.
            if state == .paused { state = .recording; message = "Recording." }
        case .paused:
            if state == .recording {
                releaseTarget()
                destinationLabel = "Copy after recording"
                state = .paused
                message = "Recording paused. Choose Resume to keep recording."
            }
        case .suspended(let reason):
            // Only a live recording moves. A paused or finishing one already owns its message and destination.
            guard state == .recording else { return }
            captureSuspension = reason
            // The destination stays held: delivery re-checks the field itself, and Resume continues this take.
            state = .paused
            message = reason + " Finish inserts what you said so far."
        case .interrupted(let reason):
            clearCapturedContext()
            releaseTarget()
            destinationLabel = "Copy after recording"
            let detail = "Recording interrupted: " + reason + " Keystorm kept the audio it saved and won’t paste this recording automatically."
            captureInterruption = detail
            // This observer re-runs without user action; reassigning the same text would be a new status.
            if message != detail { message = detail }
            if state == .processing {
                // The worker can take time to drain after an interruption.
                processingCueID = nil
                operation?.cancel()
            } else {
                state = .paused
            }
        }
    }

    func cancelForShutdown() {
        // The app is quitting; cancelled operations settling into failed or ready must not speak.
        announcesStateChanges = false
        processingCueID = nil
        stopExternalCorrectionObservation()
        clearCapturedContext()
        transformTask?.cancel()
        releaseTarget()
        operation?.cancel()
    }

    func requestAccessibilityPermission() { deliveryService.requestAccessibilityPermission() }
    func openAccessibilitySettings() { deliveryService.openAccessibilitySettings() }

    /// Let a confirmed paste restore its clipboard before the process exits.
    func waitForClipboardRestoration() async {
        await deliveryService.waitForClipboardRestoration()
    }

    /// Explicit test/termination join; UI actions never overlap another transition.
    func waitUntilSettled() async {
        // An operation can start the next one (Finish after a press during Start, Copy after Finish); join each.
        var joined: Task<Void, Never>?
        while let current = operation, current != joined {
            joined = current
            await current.value
        }
        await transformTask?.value
        await correctionSubmission?.value
        let pendingEdits = Array(editSaves.values)
        for save in pendingEdits { await save.value }
    }

    private func saveEditedResult() {
        guard state == .ready, let handle, var revision,
              !resultText.utf8.elementsEqual(revision.text.utf8) else { return }
        stopExternalCorrectionObservation()
        if editLearningSources[handle.takeID] == nil { editLearningSources[handle.takeID] = revision }
        let learningSource = editLearningSources[handle.takeID] ?? revision
        revision.id = UUID()
        revision.text = resultText
        revision.createdAt = Date()
        self.revision = revision
        activeOutputID = nil
        pendingEdits[handle.takeID] = revision
        editSaves[handle.takeID]?.cancel()
        let token = UUID()
        editSaveTokens[handle.takeID] = token
        editSaves[handle.takeID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.editSaveTokens[handle.takeID] == token {
                    self.editSaves[handle.takeID] = nil
                    self.editSaveTokens[handle.takeID] = nil
                }
            }
            do {
                try await Task.sleep(for: .milliseconds(300))
                try await self.backend.dictationSave(handle, state: .ready, revision: revision, delivery: nil, failure: nil)
                if self.pendingEdits[handle.takeID]?.id == revision.id {
                    self.pendingEdits[handle.takeID] = nil
                    self.editLearningSources[handle.takeID] = nil
                    await self.backend.dictationUserEdited(handle, source: learningSource, edited: revision)
                }
            } catch is CancellationError { }
            catch {
                if self.handle == handle { self.message = "Your edit could not be saved: " + error.localizedDescription }
            }
        }
    }
}
