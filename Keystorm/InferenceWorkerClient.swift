import CryptoKit
import Darwin
import Foundation
import os

/// Parent-side metadata stays cheap. All model execution occurs in a restartable
/// child of the same signed app; terminating a job cannot interrupt audio capture.
actor InferenceWorkerClient {
    private enum Phase { case none, speech, text }
    private struct Pending {
        let generation: UUID
        let continuation: CheckedContinuation<InferenceWorkerReply, any Error>
        let operation: InferenceWorkerOperation
        /// Memory and ping probes do not extend the model lease; real work does.
        let countsAsUse: Bool
        var timeout: Task<Void, Never>?
        /// The caller stopped waiting (a new dictation cancelled learning, Finish gave up on a slow load). The worker
        /// finishes the job and its reply is dropped, so a short job never costs the resident models. One that
        /// outlives `abandonGrace` ends the worker, as every cancellation used to.
        var abandoned = false
    }

    private let modelDirectory: URL
    private let executableURL: URL?
    private let provisionalOnly: Bool
    private var warmupSpeech: InferenceWorkerClient?
    private var provisionalDecode: Task<LiveSpeechPreviewResult, any Error>?
    private var warmupCleanup: Task<Void, Never>?
    private var shutdownGeneration = UUID()
    private var warmupMonitor: Task<Void, Never>?
    private var peakWarmupFootprint: UInt64 = 0
    private let metadata: LocalInference
    private var worker: InferenceWorkerProcess?
    private var readerTask: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    private var pending: [UUID: Pending] = [:]
    private var phase: Phase = .none
    private var lastWorkerMemory: [String: UInt64] = [:]
    private var lastFailureMemory: [String: UInt64] = [:]
    private var lastWorkerTerminationStatus: UInt64 = 0
    private var idleRelease: Task<Void, Never>?
    /// The worker stays warm for a long lease (see `ModelResidencyPolicy`), never for a fixed
    /// 30 seconds. The policy is read again at every check, so a Settings change applies at once.
    private var lease: ModelResidencyLease
    private let residencyPolicy: @Sendable () -> ModelResidencyPolicy
    private let clock: @Sendable () -> ContinuousClock.Instant
    private var defersPrewarmForPressure = false
    private var latestPressureEvent: UInt64 = 0
    private var memoryPressureSource: (any DispatchSourceMemoryPressure)?
    /// Set by critical memory pressure during a job: the worker leaves as soon as that job ends.
    private var unloadWhenIdle = false
    /// Warming never starts while artifacts may change on disk.
    private var installsInProgress = 0
    /// How long an abandoned job may keep running before the worker is ended.
    private let abandonGrace: Duration
    /// Calls waiting for an abandoned job to drain before they send their own.
    private var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// `idleRetention` replaces the policy's lease. Tests use it to expire a worker quickly;
    /// the app leaves it nil and follows the "Keep model loaded" preference.
    init(modelDirectory: URL, executableURL: URL? = Bundle.main.executableURL,
         idleRetention: Duration? = nil,
         residencyPolicy: @escaping @Sendable () -> ModelResidencyPolicy = { ModelResidencyPolicy.stored(in: .standard) },
         clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
         abandonGrace: Duration = .seconds(4), provisionalOnly: Bool = false) {
        self.provisionalOnly = provisionalOnly
        self.modelDirectory = modelDirectory
        self.executableURL = executableURL
        self.abandonGrace = abandonGrace
        self.residencyPolicy = residencyPolicy
        self.clock = clock
        lease = ModelResidencyLease(policy: residencyPolicy(), leaseOverride: idleRetention, now: clock())
        metadata = LocalInference(modelDirectory: modelDirectory)
    }

    deinit {
        memoryPressureSource?.cancel()
        idleRelease?.cancel()
        readerTask?.cancel()
        if let worker {
            if worker.process.isRunning { worker.process.terminate() }
            try? worker.input.fileHandleForWriting.close()
        }
    }

    func isInstalled(_ model: ModelDescriptor) async -> Bool { await metadata.isInstalled(model) }
    func removeOrphanedTextPrefixes() async { await metadata.removeOrphanedTextPrefixes() }

    func configuration(for model: ModelDescriptor) async throws -> ProcessingConfiguration {
        try await metadata.configuration(for: model)
    }

    func verifiedConfiguration(for model: ModelDescriptor) async throws -> ProcessingConfiguration? {
        try await metadata.verifiedConfiguration(for: model)
    }

    var integrityVerificationCount: Int { Int(lastWorkerMemory["integrityVerificationCount"] ?? 0) }

    func install(_ model: ModelDescriptor, progress: @escaping @Sendable (Double) -> Void) async throws -> ProcessingConfiguration {
        installsInProgress += 1
        defer { installsInProgress -= 1 }
        await shutdown()
        return try await metadata.install(model, progress: progress)
    }

    /// The worker is ended first, so no process still maps the files being removed.
    func uninstall(_ model: ModelDescriptor) async throws {
        installsInProgress += 1
        defer { installsInProgress -= 1 }
        await shutdown()
        try await metadata.uninstall(model)
    }

    func removeAbandonedStaging() async { await metadata.removeAbandonedStaging() }

    func prepareSpeech(model: ModelDescriptor) async throws {
        _ = try await configuration(for: model)
        await transition(to: .speech)
        _ = try await call(InferenceWorkerRequest(operation: .prepareSpeech, modelID: model.id), timeoutSeconds: 180)
    }

    /// Loads only audited files already installed on this Mac. This call never
    /// opens the microphone, downloads a model, or starts a generation job.
    func prepareText() async throws {
        _ = try await configuration(for: ModelCatalog.primaryText)
        await transition(to: .text)
        _ = try await call(InferenceWorkerRequest(operation: .prepareText), timeoutSeconds: 180)
    }

    /// Best-effort warming before a Clean or Email Finish. Every outcome is quiet: nothing is
    /// thrown or shown, and the real transform still loads on demand. It never queues behind
    /// or interrupts another job, never reloads a resident model, never runs during an install,
    /// and never opens the microphone or network. The worker also refuses to evict a resident
    /// speech model for it. Cancelling an in-flight warm-up abandons it like any job: it still finishes loading
    /// in the worker, and only one that outlives `abandonGrace` ends the worker.
    func prewarmText() async -> TextPrewarmOutcome {
        installMemoryPressureMonitor()
        let generation = shutdownGeneration
        guard !Task.isCancelled else { return .cancelled }
        if let stopping { await stopping.value }
        guard installsInProgress == 0 else { return .installing }
        guard await metadata.isInstalled(ModelCatalog.primaryText) else { return .unavailable }
        // Shutdown or an install may have overtaken the on-disk model check.
        guard generation == shutdownGeneration, !Task.isCancelled else { return .cancelled }
        guard installsInProgress == 0 else { return .installing }
        let resident = worker?.process.isRunning == true && lastWorkerMemory["textModelLoaded"] == 1
        let releasing = pending.values.contains { $0.operation == .releaseText }
        if let deferral = Self.prewarmDeferral(underPressure: defersPrewarmForPressure,
                                              releasing: releasing, resident: resident) {
            if deferral == .alreadyResident { scheduleIdleRelease() }
            return deferral
        }
        guard pending.isEmpty, warmupSpeech == nil, !provisionalOnly else { return .busy }
        phase = .text
        // Creating a client allocates no process. Only a visible dictation can start its
        // short-lived Core ML decoder while the main worker loads the cleanup model.
        let speech = InferenceWorkerClient(modelDirectory: modelDirectory, executableURL: executableURL,
                                          provisionalOnly: true)
        warmupSpeech = speech
        let outcome: TextPrewarmOutcome
        do {
            _ = try await call(InferenceWorkerRequest(operation: .prepareText),
                               timeoutSeconds: TextPrewarmPolicy.workerTimeoutSeconds)
            outcome = .loaded
        } catch {
            outcome = Task.isCancelled || error is CancellationError ? .cancelled : .failed
        }
        if warmupSpeech === speech { retireWarmupSpeech() }
        return outcome
    }

    nonisolated static func prewarmDeferral(underPressure: Bool, releasing: Bool, resident: Bool) -> TextPrewarmOutcome? {
        if underPressure { return .memoryPressure }
        if releasing { return .releasing }
        return resident ? .alreadyResident : nil
    }

    /// Returns nil when the warm-up finished between the HUD's observation and this call.
    func transcribePreviewDuringWarmup(samples: [Float], model: ModelDescriptor) async throws -> LiveSpeechPreviewResult? {
        guard let speech = warmupSpeech, warmupCleanup == nil, provisionalDecode == nil,
              pending.values.contains(where: { $0.operation == .prepareText && !$0.abandoned }) else { return nil }
        let task = Task { try await speech.transcribePreview(samples: samples, model: model) }
        provisionalDecode = task
        if warmupMonitor == nil {
            warmupMonitor = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.sampleWarmupFootprint(speech)
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
                }
            }
        }
        defer { if warmupSpeech === speech { provisionalDecode = nil } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    private var workerPID: pid_t? { worker?.process.processIdentifier }

    private static func footprint(of pid: pid_t) -> UInt64? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? usage.ri_phys_footprint : nil
    }

    private func sampleWarmupFootprint(_ speech: InferenceWorkerClient) async {
        guard let auxiliaryPID = await speech.workerPID, warmupSpeech === speech,
              let primaryPID = workerPID else { return }
        guard let primary = Self.footprint(of: primaryPID), let auxiliary = Self.footprint(of: auxiliaryPID) else {
            retireWarmupSpeech()
            return
        }
        let total = LocalInference.processFootprint() + primary + auxiliary
        peakWarmupFootprint = max(peakWarmupFootprint, total)
        if total >= InferenceWorkerMemoryShare.total { retireWarmupSpeech() }
    }

    /// Close admission synchronously. Finish can use the main worker while the
    /// speech process exits. Its share remains reserved until the child is reaped.
    @discardableResult
    private func retireWarmupSpeech() -> Task<Void, Never>? {
        if let warmupCleanup { return warmupCleanup }
        guard let speech = warmupSpeech else { return nil }
        warmupMonitor?.cancel()
        warmupMonitor = nil
        let decode = provisionalDecode
        decode?.cancel()
        let cleanup = Task {
            await speech.shutdown()
            _ = await decode?.result
            self.provisionalDecode = nil
            self.warmupSpeech = nil
            self.warmupCleanup = nil
        }
        warmupCleanup = cleanup
        return cleanup
    }

    func transcribePreview(samples: [Float], model: ModelDescriptor) async throws -> LiveSpeechPreviewResult {
        // Reject malformed/big input before launching a worker or switching phases.
        let pcm = try LiveSpeechPreviewPCM.encode(samples)
        _ = try await configuration(for: model)
        await transition(to: .speech)
        let request = InferenceWorkerRequest(operation: .speechPreview, modelID: model.id)
        let reply = try await call(request, timeoutSeconds: 30, previewPCM: pcm)
        guard let result = reply.speechPreview else {
            throw KeystormError.message("The speech worker returned no ephemeral preview.")
        }
        try result.validate(sampleCount: samples.count)
        return result
    }

    func transcribe(segments: [AudioSegment], directory: URL, model: ModelDescriptor) async throws -> TranscriptRevision {
        try await transcribeWindow(segments: segments, directory: directory, model: model).transcript
    }

    func transcribeWindow(segments: [AudioSegment], directory: URL, model: ModelDescriptor,
                          coreSegmentID: UUID? = nil) async throws -> SpeechWindowResult {
        _ = try await configuration(for: model)
        await transition(to: .speech)
        var request = InferenceWorkerRequest(operation: .speech, modelID: model.id,
            audioDirectory: directory, segments: segments)
        request.coreSegmentID = coreSegmentID
        let reply = try await call(request, timeoutSeconds: 180)
        guard let result = reply.speech else { throw KeystormError.message("The speech worker returned no complete result.") }
        return result
    }

    func transform(_ request: DictationTransformRequest) async throws -> DictationTransformResult {
        try LocalInference.validateTransformRequest(request)
        try Task.checkCancellation()
        if request.mode == .verbatim { return try LocalInference.verbatimTransform(request) }
        let installed = try await configuration(for: ModelCatalog.primaryText)
        guard installed == request.configuration else {
            throw KeystormError.message("The installed text-model configuration changed. Select its current revision again.")
        }
        await transition(to: .text)
        let reply = try await call(InferenceWorkerRequest(operation: .transform, transform: request), timeoutSeconds: 180)
        try Task.checkCancellation()
        guard let result = reply.transform else {
            throw KeystormError.message("The local worker returned no complete dictation transform.")
        }
        try LocalInference.validateTransformReply(result, request: request)
        return result
    }

    /// The caller queues learning only while capture is idle and cancels this task
    /// before starting a new take. It shares the same one-job worker admission guard.
    func classifyCorrection(_ request: CorrectionClassificationRequest) async throws -> CorrectionClassificationResult {
        try LocalInference.validateCorrectionRequest(request)
        try Task.checkCancellation()
        let installed = try await configuration(for: ModelCatalog.primaryText)
        guard installed == request.configuration else {
            throw KeystormError.message("The installed correction model configuration changed.")
        }
        await transition(to: .text)
        let reply = try await call(InferenceWorkerRequest(operation: .classifyCorrection, correction: request), timeoutSeconds: 90)
        try Task.checkCancellation()
        guard let result = reply.correction else {
            throw KeystormError.message("The local worker returned no complete correction classification.")
        }
        try CorrectionLearningPolicy.validate(result, request: request)
        return result
    }

    func extract(transcripts: [TranscriptRevision], contexts: [ContextSnapshot],
                 config: ProcessingConfiguration, priorFacts: [Fact] = []) async throws -> [Fact] {
        await transition(to: .text)
        let source = transcripts.map(\.text).joined(separator: "\n")
        let excerpt = LocalInference.contextExcerpt(for: source, from: contexts, byteLimit: 8_000)
        let digest = SHA256.hash(data: Data(excerpt.utf8)).map { String(format: "%02x", $0) }.joined()
        let boundedContext = excerpt.isEmpty ? [] : [ContextSnapshot(title: "Explicitly selected reference excerpts", content: excerpt, sha256: digest)]
        let boundedFacts = Array(LocalInference.relevantFacts(for: source, from: priorFacts, byteLimit: 12_000).prefix(128))
        let request = InferenceWorkerRequest(operation: .extraction, transcripts: transcripts,
            contexts: boundedContext, configuration: config, priorFacts: boundedFacts)
        let reply = try await call(request, timeoutSeconds: 300)
        guard let facts = reply.facts else { throw KeystormError.message("The extraction worker returned no complete facts.") }
        return facts
    }

    func proposeBriefEdits(command: String, document: BriefDocument, targetSection: BriefSectionKind,
                           selectedBlockIDs: [UUID], sources: [SourceReference],
                           config: ProcessingConfiguration) async throws -> [BriefEdit] {
        await transition(to: .text)
        // Carry only the explicitly selected section. Document history is never an LLM prompt.
        var bounded = BriefDocument()
        bounded.revisionID = document.revisionID
        bounded.sections = BriefSectionKind.allCases.map { kind in
            BriefSection(kind: kind, blocks: kind == targetSection ? document.section(kind).blocks.filter {
                selectedBlockIDs.isEmpty || selectedBlockIDs.contains($0.id)
            } : [])
        }
        let request = InferenceWorkerRequest(operation: .edit, configuration: config,
            command: command, document: bounded, targetSection: targetSection,
            selectedBlockIDs: selectedBlockIDs, sources: sources)
        let reply = try await call(request, timeoutSeconds: 300)
        guard let edits = reply.edits else { throw KeystormError.message("The edit worker returned no complete proposal.") }
        return edits
    }

    /// Finished jobs leave their model and immutable grammar resources resident for the lease
    /// of the "Keep model loaded" preference (15 minutes by default), or until memory pressure.
    /// One child owns both models; every actual inference job remains serialized.
    func finishTextJob() { scheduleIdleRelease() }
    func finishSpeechJob() { scheduleIdleRelease() }

    /// A process exit provides a stronger teardown boundary than releasing model references.
    func releaseSpeech() async {
        if phase == .speech || lastWorkerMemory["speechModelLoaded"] == 1 { await stopWorker(reason: CancellationError()) }
        else if let stopping { await stopping.value }
    }

    /// Unloads only the text model, inside the worker. The worker and its speech model (tens of MB) stay warm,
    /// so the next dictation starts without a process launch or a speech load.
    func releaseText() async {
        guard let generation = worker?.generation, phase == .text || lastWorkerMemory["textModelLoaded"] == 1,
              // Never at the cost of a job in flight: its caller would be cancelled.
              pending.values.allSatisfy(\.abandoned) else { return }
        // The request deadline and transport handlers own teardown for this generation.
        _ = try? await call(InferenceWorkerRequest(operation: .releaseText), timeoutSeconds: 30,
                            existingGeneration: generation)
    }

    func shutdown() async {
        shutdownGeneration = UUID()
        let cleanup = retireWarmupSpeech()
        await stopWorker(reason: CancellationError())
        await cleanup?.value
    }

    func memorySnapshot() async -> [String: UInt64] {
        if let stopping { await stopping.value }
        let parent = LocalInference.processFootprint()
        if worker != nil, pending.isEmpty {
            _ = try? await call(InferenceWorkerRequest(operation: .memory), timeoutSeconds: 10)
        }
        let child = worker == nil ? 0 : (lastWorkerMemory["processFootprint"] ?? 0)
        var measurements: [String: UInt64] = [
            "processFootprint": parent + child,
            "parentFootprint": parent,
            "peakConcurrentWarmupFootprint": peakWarmupFootprint,
            "workerFootprint": child,
            "workerPID": worker.map { UInt64($0.process.processIdentifier) } ?? 0,
            "mlxActive": lastWorkerMemory["mlxActive"] ?? 0,
            "mlxCache": lastWorkerMemory["mlxCache"] ?? 0,
            "mlxPeak": lastWorkerMemory["mlxPeak"] ?? 0,
            "integrityVerificationCount": lastWorkerMemory["integrityVerificationCount"] ?? 0,
            "integrityCacheHits": lastWorkerMemory["integrityCacheHits"] ?? 0,
            "workerMemoryIsCached": pending.isEmpty ? 0 : 1,
            "lastWorkerTerminationStatus": lastWorkerTerminationStatus
        ]
        measurements.merge(lastWorkerMemory.filter {
            $0.key.hasPrefix("grammar") || $0.key.hasPrefix("textModel") || $0.key.hasPrefix("speechModel") ||
            $0.key.hasPrefix("transform") ||
            ["workerPeakFootprint", "workerRequestPeakFootprint", "workerMemoryCeiling", "workerFootprintSamples"].contains($0.key)
        }) { _, new in new }
        for (key, value) in lastFailureMemory { measurements["lastFailure." + key] = value }
        if let warmupSpeech {
            let live = await warmupSpeech.memorySnapshot()
            let footprint = live["workerFootprint"] ?? 0
            measurements["provisionalWorkerFootprint"] = footprint
            measurements["provisionalWorkerPID"] = live["workerPID"] ?? 0
            measurements["processFootprint"] = parent + child + footprint
        }
        return measurements
    }

    func ping() async throws -> InferenceWorkerIdentity {
        let reply = try await call(InferenceWorkerRequest(operation: .ping), timeoutSeconds: 10)
        return InferenceWorkerIdentity(processID: reply.processID, protocolVersion: reply.version)
    }

    #if DEBUG
    /// Exercises worker-side validation independently of the public samples encoder.
    func sendPreviewPCMForTesting(_ pcm: Data, model: ModelDescriptor) async throws -> LiveSpeechPreviewResult {
        await transition(to: .speech)
        let request = InferenceWorkerRequest(operation: .speechPreview, modelID: model.id)
        let reply = try await call(request, timeoutSeconds: 30, previewPCM: pcm)
        guard let result = reply.speechPreview else { throw KeystormError.message("No test preview was returned.") }
        return result
    }

    func waitInWorkerForTesting() async throws {
        _ = try await call(InferenceWorkerRequest(operation: .debugWait), timeoutSeconds: 60)
    }

    func shortWaitInWorkerForTesting() async throws {
        _ = try await call(InferenceWorkerRequest(operation: .debugShortWait), timeoutSeconds: 30)
    }

    /// Holds the install guard without touching any model files.
    func beginInstallForTesting() { installsInProgress += 1 }
    func endInstallForTesting() { installsInProgress = max(0, installsInProgress - 1) }

    /// Integration-test fault injection affects only this client's private worker.
    func simulateWorkerCrashForTesting() async {
        guard let worker else { return }
        _ = kill(worker.process.processIdentifier, SIGKILL)
        await stopWorker(reason: KeystormError.message("Injected worker failure."))
    }
    #endif

    private func transition(to next: Phase) async {
        if let stopping { await stopping.value }
        // Phase is the last requested priority, not permission for concurrent work.
        // The single pending-job guard below still owns all model computation. A job whose caller gave up only
        // drains, so the next caller's priority already applies.
        if pending.values.allSatisfy(\.abandoned) { phase = next }
    }

    private func call(_ original: InferenceWorkerRequest, timeoutSeconds: UInt64,
                      existingGeneration: UUID? = nil, previewPCM: Data? = nil) async throws -> InferenceWorkerReply {
        try Task.checkCancellation()
        if let stopping { await stopping.value }
        // A job whose caller gave up is still running in the worker. Wait for it (at most its grace) rather than
        // refuse: the models it keeps warm are the reason it was not ended.
        while !pending.isEmpty, pending.values.allSatisfy(\.abandoned) {
            // A caller cancelled while it waits leaves at once (Escape must not sit out the grace).
            let waiter = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled { continuation.resume() } else { drainWaiters[waiter] = continuation }
                }
            } onCancel: {
                Task { [weak self] in await self?.resumeDrainWaiter(waiter) }
            }
            try Task.checkCancellation()
            if let stopping { await stopping.value }
        }
        try Task.checkCancellation()
        guard pending.isEmpty else { throw KeystormError.message("Wait for the current local worker job to finish.") }
        let box: InferenceWorkerProcess
        if let existingGeneration {
            guard let worker, worker.generation == existingGeneration,
                  phase == .text || lastWorkerMemory["textModelLoaded"] == 1 else { throw CancellationError() }
            box = worker
        } else {
            box = try ensureWorker()
        }
        idleRelease?.cancel()
        idleRelease = nil
        let countsAsUse = ![.memory, .ping, .releaseText].contains(original.operation)
        if countsAsUse { lease.touch(at: clock()) }
        var request = original
        request.parentFootprint = LocalInference.processFootprint()
        request.memoryShare = provisionalOnly ? .provisionalSpeech : (warmupSpeech == nil ? .whole : .warmingText)
        let frame = try InferenceWorkerCodec.frameRequest(request, previewPCM: previewPCM)
        let requestID = request.id
        let generation = box.generation
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(timeoutSeconds)) } catch { return }
                    await self?.requestTimedOut(requestID, generation: generation)
                }
                pending[requestID] = Pending(generation: generation, continuation: continuation, operation: request.operation,
                                             countsAsUse: countsAsUse, timeout: timeout)
                Task.detached(priority: .userInitiated) { [weak self] in
                    do { try box.input.fileHandleForWriting.write(contentsOf: frame) }
                    catch { await self?.transportFailed(generation: generation) }
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.requestCancelled(requestID, generation: generation) }
        }
    }

    private func ensureWorker() throws -> InferenceWorkerProcess {
        if let worker, worker.process.isRunning { return worker }
        guard let executableURL, FileManager.default.isExecutableFile(atPath: executableURL.path),
              executableURL.lastPathComponent == "Keystorm" else {
            throw KeystormError.message("The installed Keystorm executable is unavailable for local inference.")
        }
        let box = InferenceWorkerProcess()
        box.process.executableURL = executableURL
        box.process.arguments = [InferenceWorkerDaemon.argument, "--model-directory", modelDirectory.path]
        // Test injection and DYLD overrides must never bootstrap a test runner in the child.
        box.process.environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("XCTest") && !$0.key.hasPrefix("XCInject") && !$0.key.hasPrefix("DYLD_")
        }
        box.process.standardInput = box.input
        box.process.standardOutput = box.output
        box.process.standardError = FileHandle.nullDevice
        guard fcntl(box.input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw KeystormError.message("Cannot create a safe local worker pipe.")
        }
        let generation = box.generation
        box.process.terminationHandler = { [weak self] _ in
            Task { await self?.processExited(generation: generation) }
        }
        try box.process.run()
        worker = box
        // A fresh worker gets a full lease even when its first call is only a probe.
        lease.touch(at: clock())
        installMemoryPressureMonitor()
        let reader = InferenceWorkerFrameReader(file: box.output.fileHandleForReading)
        readerTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                while let line = try reader.nextLine() {
                    // Any very early runtime output is ignored unless it has our exact prefix.
                    guard line.starts(with: InferenceWorkerCodec.prefix) else { continue }
                    let reply = try InferenceWorkerCodec.decode(InferenceWorkerReply.self, from: line)
                    await self?.receive(reply, generation: generation)
                }
                await self?.transportFailed(generation: generation)
            } catch { await self?.transportFailed(generation: generation) }
        }
        return box
    }

    private func receive(_ reply: InferenceWorkerReply, generation: UUID) async {
        guard worker?.generation == generation, reply.version == 1,
              let waiting = pending.removeValue(forKey: reply.id), waiting.generation == generation else { return }
        waiting.timeout?.cancel()
        lastWorkerMemory = reply.memory
        if !reply.succeeded { lastFailureMemory = reply.memory }
        if waiting.operation == .releaseText, reply.succeeded { phase = .speech }
        if waiting.operation != .releaseText || reply.succeeded {
            scheduleIdleRelease(countsAsUse: waiting.countsAsUse)
        }
        defer { resumeDrainWaiters() }
        let largestChildFootprint = max(reply.memory["workerRequestPeakFootprint"] ?? 0, reply.memory["processFootprint"] ?? 0)
        let sampledRequestExceeded = largestChildFootprint >= (reply.memory["workerMemoryCeiling"] ?? UInt64.max)
        if sampledRequestExceeded || LocalInference.processFootprint() + (reply.memory["processFootprint"] ?? 0) >= 6 * 1_024 * 1_024 * 1_024 {
            lastFailureMemory = reply.memory
            let parentMiB = LocalInference.processFootprint() / 1_048_576
            let childMiB = (reply.memory["processFootprint"] ?? 0) / 1_048_576
            let ceilingMiB = (reply.memory["workerMemoryCeiling"] ?? 0) / 1_048_576
            let error = KeystormError.message("The combined app and inference worker exceeded the provisional Mac memory budget (parent \(parentMiB) MiB, worker \(childMiB) MiB, worker ceiling \(ceilingMiB) MiB). Saved sources are preserved.")
            if !waiting.abandoned { waiting.continuation.resume(throwing: error) }
            await stopWorker(reason: error)
            return
        }
        // Its caller already got a cancellation; the reply only proves the worker is free and healthy.
        if waiting.abandoned { return }
        if reply.succeeded { waiting.continuation.resume(returning: reply) }
        else {
            if let failure = reply.transformFailure,
               failure.message.utf8.count <= 8_192,
               failure.generatedEnvelope.utf8.count <= DictationTransformPolicy.maxOutputUTF8 * 6 + 1024,
               (0...2048).contains(failure.generatedTokens) {
                waiting.continuation.resume(throwing: failure)
            } else {
                waiting.continuation.resume(throwing: KeystormError.message(reply.error ?? "The local model job failed. Saved audio is preserved."))
            }
        }
    }

    /// The caller is released at once; the worker and its resident models are not ended for a job that is about
    /// to finish. See `Pending.abandoned`.
    private func requestCancelled(_ id: UUID, generation: UUID) async {
        guard var entry = pending[id], entry.generation == generation, !entry.abandoned else { return }
        entry.abandoned = true
        // A release keeps its own deadline. Let a Core ML compile finish under its original deadline too,
        // so the next transcription can use it even if the initiating caller stopped waiting.
        if entry.operation != .releaseText, entry.operation != .prepareSpeech {
            entry.timeout?.cancel()
            let grace = abandonGrace
            entry.timeout = Task { [weak self] in
                do { try await Task.sleep(for: grace) } catch { return }
                await self?.abandonedJobOutlivedGrace(id, generation: generation)
            }
        }
        pending[id] = entry
        entry.continuation.resume(throwing: CancellationError())
    }

    private func abandonedJobOutlivedGrace(_ id: UUID, generation: UUID) async {
        guard pending[id]?.generation == generation else { return }
        await stopWorker(reason: CancellationError())
    }

    private func resumeDrainWaiters() {
        let waiters = drainWaiters.values
        drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func resumeDrainWaiter(_ id: UUID) {
        drainWaiters.removeValue(forKey: id)?.resume()
    }

    private func requestTimedOut(_ id: UUID, generation: UUID) async {
        guard pending[id]?.generation == generation else { return }
        await stopWorker(reason: KeystormError.message("The local worker exceeded this job's time limit. Saved sources are preserved; retry a smaller section."))
    }

    private func transportFailed(generation: UUID) async {
        guard worker?.generation == generation else { return }
        await stopWorker(reason: KeystormError.message("The local inference worker stopped. Saved audio and document changes are preserved. Retry to start a fresh worker."))
    }

    private func processExited(generation: UUID) async { await transportFailed(generation: generation) }

    /// Ending a job (or an explicit finish) restarts the lease. A timer sleeps toward its end in
    /// bounded steps and re-reads the policy each time, so it also follows a Settings change.
    private func scheduleIdleRelease(countsAsUse: Bool = true) {
        idleRelease?.cancel()
        idleRelease = nil
        guard let generation = worker?.generation, pending.isEmpty else { return }
        if countsAsUse { lease.touch(at: clock()) }
        idleRelease = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = await self?.idleWait(generation: generation) else { return }
                if wait <= .zero {
                    await self?.releaseIdleWorker(generation: generation)
                    return
                }
                do { try await Task.sleep(for: wait) } catch { return }
            }
        }
    }

    /// Nil when this worker is gone or busy, so the timer stops. Zero means release now.
    private func idleWait(generation: UUID) -> Duration? {
        guard worker?.generation == generation, pending.isEmpty else { return nil }
        lease.policy = residencyPolicy()
        if unloadWhenIdle { return .zero }
        return lease.nextCheck(at: clock())
    }

    /// The lease (and memory pressure) governs the text model, which holds nearly all of the worker's memory.
    /// The speech model is tens of MB, so a worker holding only speech stays up for the next dictation. A worker
    /// with nothing loaded, or any worker under "Until idle", leaves entirely.
    private func releaseIdleWorker(generation: UUID) {
        guard !Task.isCancelled, worker?.generation == generation, pending.isEmpty else { return }
        idleRelease = nil
        // Sending an unload cancels the idle timer like any request. Use a separate task for that send.
        Task { [weak self] in await self?.releaseIfLeaseExpired(generation: generation) }
    }

    /// Unloads the text model only when its lease has run out (or memory pressure asked for it).
    /// Safe to call at any time: a busy or still-leased worker is left alone.
    func releaseIfLeaseExpired() async {
        guard let generation = worker?.generation else { return }
        await releaseIfLeaseExpired(generation: generation)
    }

    private func releaseIfLeaseExpired(generation: UUID) async {
        guard worker?.generation == generation, pending.isEmpty else { return }
        lease.policy = residencyPolicy()
        guard unloadWhenIdle || lease.isExpired(at: clock()) else { return }
        let lastActivity = lease.lastActivity
        unloadWhenIdle = false
        if lastWorkerMemory["textModelLoaded"] == 1 || phase == .text { await releaseText() }
        guard worker?.generation == generation, pending.isEmpty, lease.lastActivity == lastActivity else { return }
        if lastWorkerMemory["speechModelLoaded"] != 1 || residencyPolicy() == .untilIdle {
            await stopWorker(reason: CancellationError())
        }
    }

    /// The lease is the only reason a healthy worker leaves; this is the other one. The system
    /// asks apps to shrink, and the worker holds several gigabytes of model weights.
    private func installMemoryPressureMonitor() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                             queue: .global(qos: .utility))
        let sequence = OSAllocatedUnfairLock(initialState: UInt64(0))
        source.setEventHandler { [weak self, source] in
            let order = sequence.withLock { value in
                value += 1
                return value
            }
            let events = source.data
            let pressure: ModelMemoryPressure? = events.contains(.critical) ? .critical : (events.contains(.warning) ? .warning : nil)
            Task { [weak self] in await self?.handleMemoryPressure(pressure, sequence: order) }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func handleMemoryPressure(_ pressure: ModelMemoryPressure?, sequence: UInt64) async {
        guard sequence > latestPressureEvent else { return }
        latestPressureEvent = sequence
        defersPrewarmForPressure = pressure != nil
        guard let pressure, worker != nil else { return }
        if pressure == .critical { retireWarmupSpeech() }
        // A job nobody waits for anymore never holds off an unload the system asked for.
        switch lease.action(for: pressure, hasPendingJob: pending.values.contains { !$0.abandoned }, at: clock()) {
        case .keep: break
        case .unloadAfterJob: unloadWhenIdle = true
        // The text model is almost all of it. Critical pressure with nothing left to free ends the worker too.
        case .unloadNow:
            if lastWorkerMemory["textModelLoaded"] == 1 { await releaseText() }
            else if pressure == .critical { await stopWorker(reason: CancellationError()) }
        }
    }

    #if DEBUG
    func simulateMemoryPressureForTesting(_ pressure: ModelMemoryPressure?, sequence: UInt64? = nil) async {
        await handleMemoryPressure(pressure, sequence: sequence ?? latestPressureEvent + 1)
    }
    #endif

    private func stopWorker(reason: any Error) async {
        idleRelease?.cancel()
        idleRelease = nil
        unloadWhenIdle = false
        if let stopping { await stopping.value; return }
        guard let box = worker else { phase = .none; resumeDrainWaiters(); return }
        worker = nil
        phase = .none
        lastWorkerMemory = [:]
        readerTask?.cancel()
        readerTask = nil
        for entry in pending.values {
            entry.timeout?.cancel()
            // An abandoned job's caller was already released with a cancellation.
            if !entry.abandoned { entry.continuation.resume(throwing: reason) }
        }
        pending.removeAll()
        resumeDrainWaiters()
        let stop = Task.detached {
            try? box.input.fileHandleForWriting.close()
            if box.process.isRunning { box.process.terminate() }
            let killFallback = Task.detached {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if box.process.isRunning { _ = kill(box.process.processIdentifier, SIGKILL) }
            }
            box.process.waitUntilExit()
            killFallback.cancel()
            try? box.output.fileHandleForReading.close()
        }
        stopping = stop
        await stop.value
        lastWorkerTerminationStatus = UInt64(max(0, box.process.terminationStatus))
        stopping = nil
    }
}

/// Process and pipe handles are touched only by the client actor, the one pipe
/// writer/reader, and Foundation's termination callback. Their lifetimes are shared.
private final class InferenceWorkerProcess: @unchecked Sendable {
    let generation = UUID()
    let process = Process()
    let input = Pipe()
    let output = Pipe()
}
