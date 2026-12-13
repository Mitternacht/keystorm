import AppKit
import AVFoundation
import Foundation
import Testing
import os
@testable import Keystorm

/// Opt-in Finish timing harness, off by default: KEYSTORM_RUN_FINISH_LATENCY=1 enables it.
/// KEYSTORM_FINISH_LATENCY_COUNT sets the warm passes (default 100) and
/// KEYSTORM_FINISH_LATENCY_OUTPUT names a .json file or a directory (default: a temporary one).
///
/// Each pass feeds a WAV synthesized here with /usr/bin/say and afconvert through the production
/// segmented writer, then times the production Finish steps on installed local models: saved-audio
/// transcription (raw), Clean, and the in-process delivery step against an in-memory field.
/// No microphone, download, network, real Accessibility target or clipboard is used.
@MainActor
@Suite(.serialized, .exclusiveBenchmarkUse)
struct FinishLatencyTests {
    @Test("File-fed Finish passes are timed against the engineering budgets",
          .enabled(if: ProcessInfo.processInfo.environment["KEYSTORM_RUN_FINISH_LATENCY"] == "1"),
          .timeLimit(.minutes(120)))
    func finishPassesAgainstBudgets() async throws {
        try #require(AppLifecycle.bootstrap?.isReady != true,
            "The global app workspace started inside the benchmark host; this run would be contaminated.")
        let environment = ProcessInfo.processInfo.environment
        let warmPasses = FinishLatencyHarness.passCount(from: environment[FinishLatencyHarness.countVariable])
        let outputURL = FinishLatencyHarness.outputURL(from: environment[FinishLatencyHarness.outputVariable], now: Date())
        let models = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false).appendingPathComponent("Keystorm/Models", isDirectory: true)
        let installation = LocalInference(modelDirectory: models)
        try #require(await installation.isInstalled(ModelCatalog.primarySpeech),
            "The enabled benchmark requires the pinned local speech model in \(models.path). Nothing was downloaded.")
        let textInstalled = await installation.isInstalled(ModelCatalog.primaryText)
        try #require(FileManager.default.isExecutableFile(atPath: FinishLatencyHarness.sayPath) &&
            FileManager.default.isExecutableFile(atPath: FinishLatencyHarness.afconvertPath),
            "The enabled benchmark requires local speech synthesis tools. No audio was fetched instead.")
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("Keystorm-FinishLatency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await FinishLatencyHarness.synthesizeFixture(in: work)
        var report = FinishLatencyReport(fixture: fixture.metadata, textModelInstalled: textInstalled,
            requestedWarmPasses: warmPasses)
        let identity = try BenchmarkArtifactIdentity.capture()
        report.artifactIdentity = identity
        report.buildInstrumentation = try BenchmarkBuildInstrumentation.capture(identity: identity)

        // Cold: a fresh worker process for one pass, without a prewarm.
        let cold = WorkspaceModel(root: work.appendingPathComponent("ColdStore", isDirectory: true), modelDirectory: models)
        do {
            await cold.initialize(loadLibrary: true)
            try #require(cold.error == nil, "\(cold.error ?? "")")
            report.resourceSnapshots.append(FinishResourceSnapshot(label: "cold-before-models",
                measurements: await cold.runtimeResourceSnapshot()))
            report.passes.append(await runPass(index: 0, scenario: .cold, model: cold, audio: fixture.url,
                measuresClean: textInstalled))
        } catch {
            await cold.stopForTermination()
            throw error
        }
        await cold.stopForTermination()
        report.resourceSnapshots.append(FinishResourceSnapshot(label: "cold-worker-stopped",
            measurements: await cold.runtimeResourceSnapshot()))

        // Prewarmed first use, then warm passes, on a second fresh worker process.
        let warm = WorkspaceModel(root: work.appendingPathComponent("WarmStore", isDirectory: true), modelDirectory: models)
        do {
            await warm.initialize(loadLibrary: true)
            try #require(warm.error == nil, "\(warm.error ?? "")")
            if textInstalled {
                report.prewarm = await warm.prewarmTextModel()
                try #require(report.prewarm?.outcome == .loaded || report.prewarm?.outcome == .alreadyResident,
                    "The first-use prewarm did not complete successfully.")
            }
            report.resourceSnapshots.append(FinishResourceSnapshot(label: "text-prewarmed-before-first-pass",
                measurements: await warm.runtimeResourceSnapshot()))
            report.passes.append(await runPass(index: 1, scenario: .prewarmedFirst, model: warm, audio: fixture.url,
                measuresClean: textInstalled))
            for offset in 0..<warmPasses {
                report.passes.append(await runPass(index: 2 + offset, scenario: .warm, model: warm, audio: fixture.url,
                    measuresClean: textInstalled))
                // Preserve incomplete evidence if the external test connection is interrupted.
                // Missing requested passes remain an explicit qualification/comparison failure.
                if (offset + 1).isMultiple(of: 10) {
                    var checkpoint = report
                    checkpoint.hostWorkspaceInitialized = AppLifecycle.bootstrap?.isReady == true
                    checkpoint.complete()
                    let data = try FinishLatencyHarness.encode(checkpoint)
                    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: outputURL, options: .atomic)
                }
            }
            report.runtimeSummaries = warm.performanceSummaries
            // Diagnostic idle snapshots, outside every latency interval. No inference is requested.
            for index in 0..<3 {
                if index > 0 { try await Task.sleep(for: .seconds(2)) }
                report.resourceSnapshots.append(FinishResourceSnapshot(label: "warm-idle-\(index * 2)s",
                    measurements: await warm.runtimeResourceSnapshot()))
            }
        } catch {
            await warm.stopForTermination()
            throw error
        }
        await warm.stopForTermination()
        report.resourceSnapshots.append(FinishResourceSnapshot(label: "warm-worker-stopped",
            measurements: await warm.runtimeResourceSnapshot()))

        report.hostWorkspaceInitialized = AppLifecycle.bootstrap?.isReady == true
        report.complete()
        // Persist the complete evidence, failures included, before any assertion.
        let data = try FinishLatencyHarness.encode(report)
        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: outputURL, options: .atomic)
        Attachment.record(data, named: "finish-latency.json")
        print("FINISH_LATENCY_REPORT " + outputURL.path)
        for line in FinishLatencyHarness.summaryLines(report) { print(line) }
        try #require(!report.hostWorkspaceInitialized,
            "The global app workspace initialized during the benchmark; retained evidence is invalid for comparison.")

        let failures = report.passes.compactMap { pass in
            pass.failure.map { "pass \(pass.index) (\(pass.scenario.rawValue)): \($0)" }
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "; "))")
        #expect(report.passes.count == warmPasses + 2)
        let notInsertedExactlyOnce = report.passes.filter { $0.failure == nil && !$0.insertedExactlyOnce }.map(\.index)
        #expect(notInsertedExactlyOnce.isEmpty, "Passes not inserted exactly once: \(notInsertedExactlyOnce)")
        #expect(!report.qualificationRequested || report.qualified,
            "Qualification failed: \(report.qualificationFailures.joined(separator: "; "))")
    }

    /// One production Finish on a fresh take: raw, then Clean when installed, then delivery.
    private func runPass(index: Int, scenario: FinishLatencyScenario, model: WorkspaceModel,
                         audio: URL, measuresClean: Bool) async -> FinishLatencyPass {
        var pass = FinishLatencyPass(index: index, scenario: scenario)
        let adapter = FinishLatencyAdapter()
        let delivery = DictationDeliveryService(adapter: adapter,
            ownBundleIdentifier: "test.Keystorm.latency", ownProcessIdentifier: 999)
        do {
            // Start captures the destination before any audio, as the coordinator does.
            guard case .ready(let target) = await delivery.captureTarget() else {
                throw KeystormError.message("The in-memory destination was not captured.")
            }
            let recording = try await recordFixture(audio, into: model)
            model.dictationSetForegroundProcessing(recording, active: true)
            defer { model.dictationSetForegroundProcessing(recording, active: false) }

            let finishStarted = ContinuousClock.now
            let source = try await model.dictationComplete(recording)
            pass.rawMilliseconds = FinishLatencyHarness.milliseconds(since: finishStarted)
            pass.rawText = source.text
            var output = source
            if measuresClean {
                let cleanStarted = ContinuousClock.now
                let result = try await model.dictationTransform(recording, source: source, mode: .clean, context: nil)
                try DictationTransformPolicy.validateText(result.text, source: source.text, mode: .clean)
                let metadata = try await model.dictationApplyTransform(recording, source: source, result: result, context: nil)
                guard let saved = metadata.textRevision, saved.id == result.jobID,
                      saved.text.utf8.elementsEqual(result.text.utf8) else {
                    throw KeystormError.message("The committed Clean output did not match its generated result.")
                }
                output = saved
                pass.cleanMilliseconds = FinishLatencyHarness.milliseconds(since: cleanStarted)
                pass.finishToCleanMilliseconds = FinishLatencyHarness.milliseconds(since: finishStarted)
            }
            pass.outputText = output.text

            // A durable intent precedes the write; the timed step is the delivery itself.
            let requestID = UUID()
            try await model.dictationSave(recording, state: .ready, revision: output,
                delivery: DictationDelivery(requestID: requestID, textRevisionID: output.id,
                    targetLabel: target.descriptor.appName), failure: nil)
            let deliveryStarted = ContinuousClock.now
            let receipt = await delivery.deliver(output.text, to: target, deliveryID: requestID)
            pass.deliveryMilliseconds = FinishLatencyHarness.milliseconds(since: deliveryStarted)
            pass.deliveryOutcome = receipt.outcome.rawValue
            let persistStarted = ContinuousClock.now
            try await model.dictationSave(recording, state: .ready, revision: output,
                delivery: DictationDelivery(requestID: requestID, textRevisionID: output.id,
                    targetLabel: receipt.destination.appName,
                    state: receipt.outcome == .confirmed ? .inserted : .failed, detail: receipt.message), failure: nil)
            pass.receiptSaveMilliseconds = FinishLatencyHarness.milliseconds(since: persistStarted)
            pass.insertedExactlyOnce = receipt.outcome == .confirmed && adapter.writes == [output.text]
            if receipt.outcome != .confirmed { pass.failure = "Delivery outcome: \(receipt.outcome.rawValue). \(receipt.message)" }
        } catch {
            pass.failure = error.localizedDescription
        }
        // Keep grammar compilations, matcher counts, model loads and process snapshots beside each pass.
        // The diagnostic IPC occurs after delivery/receipt timing and never renews the model lease.
        pass.resourcesAfterPass = await model.runtimeResourceSnapshot()
        return pass
    }

    /// Feeds the fixture through the production segmented writer into a new take, as saved capture.
    private func recordFixture(_ audio: URL, into model: WorkspaceModel) async throws -> DictationRecordingHandle {
        let store = try #require(model.store)
        let input = try AVAudioFile(forReading: audio, commonFormat: .pcmFormatFloat32, interleaved: false)
        let sampleRate = input.processingFormat.sampleRate
        var session = VoiceSession()
        session.title = "Finish latency fixture"
        let brief = BriefDocument()
        let intervalID = UUID()
        let take = BriefTake(intervalID: intervalID, expectedRevision: brief.revisionID, status: .pending)
        session.brief = brief
        session.brief?.takes = [take]
        var metadata = DictationRecordingMetadata(id: take.id, state: .captured)
        metadata.captureMode = .clean
        session.dictation = DictationSession(recordings: [metadata])
        let directory = try await store.audioDirectory(session.id)
        let commits = FinishLatencyWriterReceipts()
        let writer = try SegmentedAudioWriter(directory: directory, format: input.processingFormat,
            intervalID: intervalID, startTime: 0,
            onCommit: { commits.commit($0) }, onFailure: { commits.fail($0) })
        let block = try #require(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 1_600))
        var cursor: Int64 = 0
        do {
            while cursor < input.length {
                let count = AVAudioFrameCount(min(1_600, input.length - cursor))
                try input.read(into: block, frameCount: count)
                guard block.frameLength == count else { throw KeystormError.message("Unexpected end of the fixture WAV.") }
                writer.enqueue(AVReadOnlyAudioPCMBuffer(copying: block), timestamp: CaptureTimestamp(
                    sampleTime: cursor, hostTime: AVAudioTime.hostTime(forSeconds: 100 + Double(cursor) / sampleRate)))
                cursor += Int64(count)
                // A short paced feed lets the writer drain without pretending to be the microphone clock.
                try await Task.sleep(for: .milliseconds(2))
            }
            try await writer.finish()
        } catch {
            try? await writer.finish()
            throw error
        }
        guard commits.failures.isEmpty else { throw KeystormError.message(commits.failures.joined(separator: " ")) }
        session.segments = commits.segments.sorted { $0.startTime < $1.startTime }
        guard !session.segments.isEmpty, session.segments.reduce(0, { $0 + $1.frameCount }) == cursor else {
            throw KeystormError.message("The production writer did not preserve the complete fixture.")
        }
        let startedAt = Date()
        session.intervals = [CaptureInterval(id: intervalID, startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(Double(cursor) / sampleRate), sampleRate: sampleRate, channelCount: 1)]
        try await store.save(session)
        let handle = DictationRecordingHandle(sessionID: session.id, takeID: take.id)
        // Loads the saved take into the workspace exactly as reopening a recording does.
        try await model.dictationSave(handle, state: .captured, revision: nil, delivery: nil, failure: nil)
        return handle
    }
}

/// Fast checks of the harness arithmetic. These never run a model or synthesize audio.
@Suite(.exclusiveBenchmarkUse)
struct FinishLatencyHarnessTests {
    @Test("Nearest-rank percentiles match the runtime metrics convention")
    func nearestRankPercentiles() {
        let values = (1...20).map(Double.init)
        #expect(FinishLatencyHarness.percentile(values, 0.5) == 10)
        #expect(FinishLatencyHarness.percentile(values, 0.95) == 19)
        #expect(FinishLatencyHarness.percentile(values, 0.99) == 20)
        #expect(FinishLatencyHarness.percentile([], 0.5) == nil)
        #expect(FinishLatencyHarness.percentile([7], 0.95) == 7)
    }

    @Test("The pass count defaults to 100 and stays bounded",
          arguments: [(nil, 100), ("250", 250), ("0", 1), ("-3", 1), ("many", 100), ("50000", 10_000)] as [(String?, Int)])
    func passCount(value: String?, expected: Int) {
        #expect(FinishLatencyHarness.passCount(from: value) == expected)
    }

    @Test("Output names a JSON file, or a directory that receives a timestamped report")
    func outputLocation() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let file = FinishLatencyHarness.outputURL(from: "/tmp/latency/run.json", now: now)
        #expect(file.path == "/tmp/latency/run.json")
        let directory = FinishLatencyHarness.outputURL(from: "/tmp/latency", now: now)
        #expect(directory.path == "/tmp/latency/finish-latency-1800000000.json")
        let fallback = FinishLatencyHarness.outputURL(from: nil, now: now)
        #expect(fallback.lastPathComponent == "finish-latency-1800000000.json")
        #expect(fallback.path.hasPrefix(FileManager.default.temporaryDirectory.path))
    }

    @Test("Budgets use warm passes only, and failed passes are reported, never dropped")
    func budgetsUseWarmPasses() throws {
        var report = FinishLatencyReport(fixture: FinishLatencyFixture(text: "x", wordCount: 1, voice: "fixture",
            format: "fixture", frames: 16_000, sampleRate: 16_000, durationSeconds: 1, sha256: "0"),
            textModelInstalled: true, requestedWarmPasses: 3)
        var cold = FinishLatencyPass(index: 0, scenario: .cold)
        cold.rawMilliseconds = 9_000
        report.passes.append(cold)
        for (index, raw) in [400.0, 600, 900].enumerated() {
            var pass = FinishLatencyPass(index: 2 + index, scenario: .warm)
            pass.rawMilliseconds = raw
            pass.finishToCleanMilliseconds = raw + 1_000
            pass.deliveryMilliseconds = 5
            report.passes.append(pass)
        }
        var failed = FinishLatencyPass(index: 5, scenario: .warm)
        failed.failure = "Clean validation rejected the output."
        report.passes.append(failed)
        report.complete()
        let raw = try #require(report.budgets.first { $0.metric == "raw" && $0.percentile == "p95" })
        #expect(raw.observedMilliseconds == 900)
        #expect(raw.sampleCount == 3)
        #expect(raw.failedPasses == 1)
        #expect(raw.met == false)
        let delivery = try #require(report.budgets.first { $0.metric == "delivery" })
        #expect(delivery.met == true)
        let coldRaw = try #require(report.summaries.first { $0.scenario == "cold" && $0.metric == "raw" })
        #expect(coldRaw.count == 1 && coldRaw.p95Milliseconds == 9_000)
    }
}

nonisolated enum FinishLatencyScenario: String, Encodable, CaseIterable, Sendable {
    /// Fresh worker process, no prewarm: process-cold speech and text.
    case cold
    /// Fresh worker process whose text model was prewarmed first; speech is still process-cold.
    case prewarmedFirst
    /// One reused worker with both models resident.
    case warm
}

nonisolated enum FinishLatencyMetric: String, CaseIterable, Sendable {
    case raw, clean, finishToClean, delivery, receiptSave

    func value(in pass: FinishLatencyPass) -> Double? {
        switch self {
        case .raw: pass.rawMilliseconds
        case .clean: pass.cleanMilliseconds
        case .finishToClean: pass.finishToCleanMilliseconds
        case .delivery: pass.deliveryMilliseconds
        case .receiptSave: pass.receiptSaveMilliseconds
        }
    }
}

nonisolated struct FinishLatencyFixture: Encodable, Sendable {
    let text: String
    let wordCount: Int
    let voice: String
    let format: String
    let frames: Int64
    let sampleRate: Double
    let durationSeconds: Double
    let sha256: String
}

nonisolated struct FinishLatencyPass: Encodable, Sendable {
    let index: Int
    let scenario: FinishLatencyScenario
    /// Finish to the complete raw transcript: dictationComplete on the whole saved take.
    var rawMilliseconds: Double?
    /// Clean generation, validation and durable commit of the output revision.
    var cleanMilliseconds: Double?
    var finishToCleanMilliseconds: Double?
    /// Commit-ready output to the confirmed in-memory write, excluding receipt persistence.
    var deliveryMilliseconds: Double?
    var receiptSaveMilliseconds: Double?
    var deliveryOutcome: String?
    var insertedExactlyOnce = false
    var rawText: String?
    var outputText: String?
    var failure: String?
    var resourcesAfterPass: [String: UInt64] = [:]

    init(index: Int, scenario: FinishLatencyScenario) {
        self.index = index
        self.scenario = scenario
    }
}

nonisolated struct FinishLatencySummary: Encodable, Sendable {
    let scenario: String
    let metric: String
    let count: Int
    let failedPasses: Int
    let p50Milliseconds: Double?
    let p95Milliseconds: Double?
    let p99Milliseconds: Double?
    let maximumMilliseconds: Double?
}

nonisolated struct FinishLatencyBudget: Encodable, Sendable {
    let measurement: String
    let scenario: String
    let metric: String
    let percentile: String
    let budgetMilliseconds: Double
    let observedMilliseconds: Double?
    let sampleCount: Int
    let failedPasses: Int
    /// Nil when nothing was measured, for example without an installed text model.
    let met: Bool?
}

nonisolated struct FinishResourceSnapshot: Encodable, Sendable {
    let label: String
    let sampledAt = Date()
    let measurements: [String: UInt64]
}

nonisolated struct FinishLatencyReport: Encodable, Sendable {
    let schemaVersion = 1
    let benchmarkKind = "finish-components-v1"
    var hostWorkspaceInitialized = false
    var artifactIdentity: BenchmarkArtifactIdentity?
    var buildInstrumentation: BenchmarkBuildInstrumentation?
    var resourceSnapshots: [FinishResourceSnapshot] = []
    let resourceSamplingScope = "After-pass and short idle diagnostic snapshots, outside latency timing. Includes parent/worker footprint, model load and grammar counters when available. Not continuous sampling, a true combined peak, battery measurement, or sustained-memory qualification."
    let purpose = "Opt-in file-fed timing of the production Finish steps against the engineering budgets. Budgets are targets, not results."
    let generatedAt = Date()
    let operatingSystem = ProcessInfo.processInfo.operatingSystemVersionString
    let hardwareModel = RuntimePerformanceReport.hardwareModel
    let physicalMemoryBytes = ProcessInfo.processInfo.physicalMemory
    let logicalProcessors = ProcessInfo.processInfo.activeProcessorCount
    let thermalStateAtStart = ProcessInfo.processInfo.thermalState.rawValue
    var thermalStateAtEnd: Int?
    let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    let buildConfiguration = FinishLatencyHarness.buildConfiguration
    let speechModelID = ModelCatalog.primarySpeech.id
    let speechModelRevision = ModelCatalog.primarySpeech.revision
    let textModelID = ModelCatalog.primaryText.id
    let textModelRevision = ModelCatalog.primaryText.revision
    let fixture: FinishLatencyFixture
    let textModelInstalled: Bool
    let requestedWarmPasses: Int
    let qualificationRequested: Bool
    private(set) var qualificationFailures: [String] = []
    private(set) var qualified = false
    var prewarm: TextPrewarmRun?
    var passes: [FinishLatencyPass] = []
    var summaries: [FinishLatencySummary] = []
    var budgets: [FinishLatencyBudget] = []
    var runtimeSummaries: [RuntimeMetricSummary] = []
    let fixtureFeedPauseMilliseconds = 2
    let limitations = "Each pass feeds a locally synthesized English WAV through the production segmented writer at up to about fifty times real time (100 ms of audio per 2 ms pause), then times WorkspaceModel.dictationComplete (transcription of the whole saved take, so an upper bound on a live tail whose earlier windows were already transcribed during recording), dictationTransform plus dictationApplyTransform (Clean), and DictationDeliveryService.deliver against an in-memory field. No microphone, capture drain, HUD, coordinator UI, physical shortcut, real Accessibility target, app or clipboard is involved. Cold and prewarmed-first passes use fresh worker processes; OS file and compiled-shader caches may already be warm. Warm passes reuse one worker with both models resident; only they are compared with the budgets. Failed passes are listed and counted; they contribute no timing samples. Synthetic single-speaker English does not establish ASR accuracy, mixed-language behavior, thermal or battery behavior."

    init(fixture: FinishLatencyFixture, textModelInstalled: Bool, requestedWarmPasses: Int,
         qualificationRequested: Bool = ProcessInfo.processInfo.environment["KEYSTORM_PERF_QUALIFY"] == "1") {
        self.fixture = fixture
        self.textModelInstalled = textModelInstalled
        self.requestedWarmPasses = requestedWarmPasses
        self.qualificationRequested = qualificationRequested
    }

    mutating func complete() {
        thermalStateAtEnd = ProcessInfo.processInfo.thermalState.rawValue
        summaries = FinishLatencyScenario.allCases.flatMap { scenario -> [FinishLatencySummary] in
            let scoped = passes.filter { $0.scenario == scenario }
            return FinishLatencyMetric.allCases.compactMap { metric -> FinishLatencySummary? in
                guard !scoped.isEmpty else { return nil }
                let values = scoped.filter { $0.failure == nil }.compactMap { metric.value(in: $0) }.sorted()
                return FinishLatencySummary(scenario: scenario.rawValue, metric: metric.rawValue, count: values.count,
                    failedPasses: scoped.filter { $0.failure != nil }.count,
                    p50Milliseconds: FinishLatencyHarness.percentile(values, 0.5),
                    p95Milliseconds: FinishLatencyHarness.percentile(values, 0.95),
                    p99Milliseconds: FinishLatencyHarness.percentile(values, 0.99),
                    maximumMilliseconds: values.last)
            }
        }
        let warm = passes.filter { $0.scenario == .warm }
        let failed = warm.filter { $0.failure != nil }.count
        budgets = FinishLatencyHarness.budgets.map { budget -> FinishLatencyBudget in
            let values = warm.filter { $0.failure == nil }.compactMap { budget.metric.value(in: $0) }.sorted()
            let observed = FinishLatencyHarness.percentile(values, budget.fraction)
            return FinishLatencyBudget(measurement: budget.measurement, scenario: FinishLatencyScenario.warm.rawValue,
                metric: budget.metric.rawValue, percentile: budget.label, budgetMilliseconds: budget.milliseconds,
                observedMilliseconds: observed, sampleCount: values.count, failedPasses: failed,
                met: observed.map { $0 <= budget.milliseconds })
        }
        qualificationFailures = []
        qualified = false
        guard qualificationRequested else { return }
        if hostWorkspaceInitialized { qualificationFailures.append("The global app workspace contaminated the run.") }
        if artifactIdentity == nil { qualificationFailures.append("The measured app identity is missing.") }
        if buildInstrumentation?.llvmProfileInstrumented != false {
            qualificationFailures.append("Verified absence of LLVM profile/coverage instrumentation is required.")
        }
        if buildConfiguration != "Release" { qualificationFailures.append("A true Release build is required.") }
        if !textModelInstalled { qualificationFailures.append("The local text model was not installed.") }
        if warm.count < 100 || warm.count != requestedWarmPasses {
            qualificationFailures.append("At least 100 complete warm passes are required.")
        }
        if passes.contains(where: { $0.failure != nil || !$0.insertedExactlyOnce }) {
            qualificationFailures.append("Every pass must complete and insert exactly once.")
        }
        if lowPowerMode || thermalStateAtStart > 1 || (thermalStateAtEnd ?? 3) > 1 {
            qualificationFailures.append("Low Power Mode must be off and thermal state nominal or fair at both endpoints.")
        }
        let workerIDs = Set(warm.compactMap { $0.resourcesAfterPass["workerPID"] })
        if workerIDs.count != 1 || workerIDs.contains(0) ||
            warm.contains(where: { $0.resourcesAfterPass["speechModelLoaded"] != 1 ||
                $0.resourcesAfterPass["textModelLoaded"] != 1 }) {
            qualificationFailures.append("Warm passes must keep one worker and both models resident.")
        }
        for key in ["speechModelLoads", "textModelLoads"] {
            let values = warm.compactMap { $0.resourcesAfterPass[key] }
            if values.count != warm.count || Set(values).count != 1 {
                qualificationFailures.append("Warm passes reloaded a model or lack the counter: " + key)
            }
        }
        for budget in budgets where budget.met != true {
            qualificationFailures.append("\(budget.metric) \(budget.percentile) did not meet \(budget.budgetMilliseconds) ms.")
        }
        qualified = qualificationFailures.isEmpty
    }
}

nonisolated enum FinishLatencyHarness {
    static let countVariable = "KEYSTORM_FINISH_LATENCY_COUNT"
    static let outputVariable = "KEYSTORM_FINISH_LATENCY_OUTPUT"
    static let defaultPassCount = 100
    static let maximumPassCount = 10_000
    static let sayPath = "/usr/bin/say"
    static let afconvertPath = "/usr/bin/afconvert"
    static let preferredVoice = "Samantha"
    /// Short case: at most 30 words and 15 seconds.
    static let fixtureText = "Please keep the invoice local, not in the cloud. Send the short summary to Anna by Friday and keep forty two files in the project folder."

    static let longFixtureText = "The morning rain has stopped and the sun is coming through the kitchen window. I am going to walk down to the bakery and pick up some fresh bread. After lunch we can take the train to the coast and spend the afternoon by the water. Please bring a jacket because the air gets cool when the sun goes down."

    static var buildConfiguration: String {
        #if DEBUG
        return "Debug; optimization disabled"
        #else
        return "Release"
        #endif
    }

    /// Targets on the reference machine with installed assets.
    static let budgets: [(measurement: String, metric: FinishLatencyMetric, fraction: Double, label: String, milliseconds: Double)] = [
        ("Finish to raw final, ≤30 words / ≤15 s", .raw, 0.95, "p95", 800),
        ("Finish to completed Clean result, same short case", .finishToClean, 0.5, "p50", 700),
        ("Finish to completed Clean result, same short case", .finishToClean, 0.95, "p95", 1_500),
        ("Commit-ready result to confirmed supported-field delivery", .delivery, 0.95, "p95", 100)
    ]

    static func passCount(from value: String?) -> Int {
        guard let value, let count = Int(value.trimmingCharacters(in: .whitespaces)) else { return defaultPassCount }
        return min(maximumPassCount, max(1, count))
    }

    /// A value ending in .json is the report file; any other value is a directory for it.
    static func outputURL(from value: String?, now: Date) -> URL {
        let name = "finish-latency-\(Int(now.timeIntervalSince1970)).json"
        guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("Keystorm-FinishLatency-Results", isDirectory: true)
                .appendingPathComponent(name)
        }
        let url = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        return url.pathExtension.lowercased() == "json" ? url : url.appendingPathComponent(name)
    }

    /// Nearest rank, as RuntimeMetricSamples reports it.
    static func percentile(_ sorted: [Double], _ fraction: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let rank = Int((Double(sorted.count) * fraction).rounded(.up))
        return sorted[min(sorted.count - 1, max(0, rank - 1))]
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1_000_000_000_000_000
    }

    static func encode(_ report: FinishLatencyReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(report)
    }

    static func summaryLines(_ report: FinishLatencyReport) -> [String] {
        func format(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "n/a" }
        var lines: [String] = []
        if let prewarm = report.prewarm {
            lines.append("FINISH_LATENCY_PREWARM outcome=\(prewarm.outcome.rawValue) ms=\(format(prewarm.milliseconds))")
        }
        for summary in report.summaries where summary.count > 0 || summary.failedPasses > 0 {
            lines.append("FINISH_LATENCY \(summary.scenario) \(summary.metric) n=\(summary.count) failed=\(summary.failedPasses) " +
                "p50=\(format(summary.p50Milliseconds)) p95=\(format(summary.p95Milliseconds)) max=\(format(summary.maximumMilliseconds))")
        }
        for budget in report.budgets {
            let verdict = budget.met.map { $0 ? "met" : "missed" } ?? "not measured"
            lines.append("FINISH_LATENCY_BUDGET \(budget.metric) \(budget.percentile) observed=\(format(budget.observedMilliseconds)) " +
                "budget=\(format(budget.budgetMilliseconds)) \(verdict) n=\(budget.sampleCount) failed=\(budget.failedPasses)")
        }
        return lines
    }

    /// Synthesizes the fixture on this Mac: say, then afconvert to mono PCM16 at 16 kHz. Nothing is downloaded.
    static func synthesizeFixture(in directory: URL, sustained: Bool = false) async throws -> (url: URL, metadata: FinishLatencyFixture) {
        let fixtureText = sustained ? longFixtureText : Self.fixtureText
        let stem = sustained ? "sustained" : "fixture"
        let speech = directory.appendingPathComponent(stem + ".aiff")
        let wav = directory.appendingPathComponent(stem + ".wav")
        var voice = preferredVoice
        var status = try await runTool(sayPath, ["-v", voice, "-o", speech.path, fixtureText])
        if status != 0 {
            voice = "system default"
            status = try await runTool(sayPath, ["-o", speech.path, fixtureText])
        }
        try #require(status == 0, "/usr/bin/say could not synthesize the local fixture.")
        let converted = try await runTool(afconvertPath, ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", speech.path, wav.path])
        try #require(converted == 0, "afconvert could not produce mono PCM16 16 kHz audio.")
        let file = try AVAudioFile(forReading: wav)
        try #require(file.fileFormat.sampleRate == 16_000 && file.fileFormat.channelCount == 1 &&
            file.fileFormat.commonFormat == .pcmFormatInt16, "The fixture must be mono PCM16 at 16 kHz.")
        let duration = Double(file.length) / 16_000
        let words = fixtureText.split(whereSeparator: \.isWhitespace).count
        try #require(file.length > 0 && (sustained ? duration > 15 : duration <= 15 && words <= 30),
            "The fixture must exercise the intended short or sustained recording path.")
        let metadata = FinishLatencyFixture(text: fixtureText, wordCount: words, voice: voice,
            format: "WAVE, mono PCM16, 16 kHz (say + afconvert)", frames: file.length, sampleRate: 16_000,
            durationSeconds: duration, sha256: try CaptureDurability.sha256(wav))
        return (wav, metadata)
    }

    /// Runs a local tool off the main actor. Output is discarded; only the exit status matters.
    private static func runTool(_ path: String, _ arguments: [String]) async throws -> Int32 {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }.value
    }
}

/// An in-memory field standing in for a qualified destination. It reports no secure state,
/// keeps its own text and selection, and records every write.
@MainActor
private final class FinishLatencyField: DictationDeliveryField {}

@MainActor
private final class FinishLatencyAdapter: DictationDeliveryAdapter {
    private let field = FinishLatencyField()
    private let processIdentifier: Int32 = 4_242
    private var current = DictationFieldSnapshot(text: "Before  after", selection: NSRange(location: 7, length: 0))
    private(set) var writes: [String] = []

    var isTrusted: Bool { true }
    func requestPermission() {}
    func openSettings() {}
    func frontmostApplication() -> DictationDeliveryApplication? {
        DictationDeliveryApplication(processIdentifier: processIdentifier, bundleIdentifier: "com.apple.TextEdit", name: "TextEdit")
    }
    func focusedField(in application: DictationDeliveryApplication) throws -> any DictationDeliveryField { field }
    func sameField(_ lhs: any DictationDeliveryField, _ rhs: any DictationDeliveryField) -> Bool { lhs === rhs }
    func metadata(for field: any DictationDeliveryField) throws -> DictationFieldMetadata {
        DictationFieldMetadata(processIdentifier: processIdentifier, role: "AXTextArea", subrole: nil,
            isEnabled: true, isProtected: false, selectedTextIsSettable: true)
    }
    func snapshot(of field: any DictationDeliveryField, maximumUTF16: Int) throws -> DictationFieldSnapshot { current }
    func replaceSelectedText(_ text: String, in field: any DictationDeliveryField) -> DictationReplacementAcknowledgment {
        writes.append(text)
        current.text = (current.text as NSString).replacingCharacters(in: current.selection, with: text)
        current.selection = NSRange(location: current.selection.location + text.utf16.count, length: 0)
        return .accepted
    }
}

private final class FinishLatencyWriterReceipts: Sendable {
    private struct State { var segments: [AudioSegment] = []; var failures: [String] = [] }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var segments: [AudioSegment] { state.withLock { $0.segments } }
    var failures: [String] { state.withLock { $0.failures } }
    func commit(_ segment: AudioSegment) { state.withLock { $0.segments.append(segment) } }
    func fail(_ message: String) { state.withLock { $0.failures.append(message) } }
}


// The same serialized suite owns both model workloads, so they cannot contend for the GPU.
extension FinishLatencyTests {
    @Test("Synthetic capture through coordinator Finish records the complete application path",
          .enabled(if: ProcessInfo.processInfo.environment["KEYSTORM_RUN_COORDINATOR_LATENCY"] == "1"),
          .timeLimit(.minutes(120)))
    func syntheticCoordinatorLatency() async throws {
        try #require(AppLifecycle.bootstrap?.isReady != true,
            "The global app workspace started inside the benchmark host; this run would be contaminated.")
        let environment = ProcessInfo.processInfo.environment
        let warmCount = min(100, max(1, Int(environment["KEYSTORM_COORDINATOR_LATENCY_COUNT"] ?? "") ?? 10))
        let output = URL(fileURLWithPath: environment["KEYSTORM_COORDINATOR_LATENCY_OUTPUT"] ??
            "/tmp/Keystorm-ReleaseBenchmarks/coordinator.json")
        let models = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false).appendingPathComponent("Keystorm/Models", isDirectory: true)
        let installation = LocalInference(modelDirectory: models)
        try #require(await installation.isInstalled(ModelCatalog.primarySpeech), "The speech model must be installed.")
        try #require(await installation.isInstalled(ModelCatalog.primaryText), "The text model must be installed.")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Keystorm-CoordinatorLatency-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try await FinishLatencyHarness.synthesizeFixture(in: directory)
        var report = CoordinatorLatencyReport(fixture: fixture.metadata, requestedWarmPassesPerMode: warmCount)
        let identity = try BenchmarkArtifactIdentity.capture()
        report.artifactIdentity = identity
        report.buildInstrumentation = try BenchmarkBuildInstrumentation.capture(identity: identity)
        for mode in [DictationQuickMode.verbatim, .clean] {
            let source = try BenchmarkCaptureSource(audio: fixture.url)
            func workspace(_ label: String) -> WorkspaceModel {
                let model = WorkspaceModel(root: directory.appendingPathComponent(mode.rawValue + "-" + label),
                    modelDirectory: models,
                    capture: AudioCapture(sourceFactory: { source }, allowsDebugFixture: false))
                model.isLivePreviewVisible = { true }
                return model
            }
            var model = workspace("cold")
            do {
                await model.initialize()
                try #require(model.error == nil, "\(model.error ?? "")")
                report.passes.append(await coordinatorPass(index: 0, mode: mode, scenario: .cold,
                    model: model, source: source, expectedFrames: fixture.metadata.frames))
                if mode == .clean {
                    report.runtimeSummaries["clean-cold"] = model.performanceSummaries
                    await model.stopForTermination()
                    model = workspace("starting-during-prewarm")
                    await model.initialize()
                    try #require(model.prepareNextDictation(mode: .clean))
                    try #require(model.canDecodePreview(isDictation: true), "The shortcut must admit live speech during an active cleanup warm-up.")
                    let startup = await coordinatorPass(index: 0, mode: .clean, scenario: .cold,
                        model: model, source: source, expectedFrames: fixture.metadata.frames)
                    report.startDuringColdPrewarm = startup
                    #expect(startup.failure == nil, "Early shortcut during idle warm-up: \(startup.failure ?? "success")")
                    await model.stopForTermination()
                    model = workspace("prewarmed")
                    await model.initialize()
                    try #require(model.error == nil, "\(model.error ?? "")")
                    report.textPrewarm = await model.prewarmTextModel()
                    try #require(report.textPrewarm?.outcome == .loaded || report.textPrewarm?.outcome == .alreadyResident,
                        "The coordinator first-use prewarm did not complete successfully.")
                    report.passes.append(await coordinatorPass(index: 1, mode: mode, scenario: .prewarmedFirst,
                        model: model, source: source, expectedFrames: fixture.metadata.frames))
                }
                for index in 0..<warmCount {
                    report.passes.append(await coordinatorPass(index: index + 2, mode: mode, scenario: .warm,
                        model: model, source: source, expectedFrames: fixture.metadata.frames))
                }
                if mode == .clean {
                    let long = try await FinishLatencyHarness.synthesizeFixture(in: directory, sustained: true)
                    report.longFixture = long.metadata
                    report.longClean = await coordinatorPass(index: warmCount + 2, mode: mode, scenario: .warm,
                        model: model, source: source, expectedFrames: long.metadata.frames,
                        sustainedAudio: try BenchmarkCaptureSource(audio: long.url))
                }
            } catch {
                await model.stopForTermination()
                throw error
            }
            report.runtimeSummaries[mode.rawValue + "-series"] = model.performanceSummaries
            await model.stopForTermination()
        }
        // Align the synthetic fixture once, after all timed passes and worker shutdowns.
        let file = try AVAudioFile(forReading: fixture.url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: pcm)
        let channel = try #require(pcm.floatChannelData?[0])
        let alignment = try await installation.transcribePreview(samples: Array(UnsafeBufferPointer(start: channel,
            count: Int(pcm.frameLength))), model: ModelCatalog.primarySpeech)
        report.fixtureWordTimings = alignment.words
        report.hostWorkspaceInitialized = AppLifecycle.bootstrap?.isReady == true
        report.complete()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(report)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: output, options: .atomic)
        Attachment.record(data, named: "coordinator-latency.json")
        print("COORDINATOR_LATENCY_REPORT " + output.path)
        for summary in report.summaries {
            print("COORDINATOR_LATENCY \(summary.mode) \(summary.scenario) \(summary.metric) n=\(summary.count) p50=\(summary.p50Milliseconds) p95=\(summary.p95Milliseconds)")
        }
        try #require(!report.hostWorkspaceInitialized,
            "The global app workspace initialized during the benchmark; retained evidence is invalid for comparison.")
        let failures = (report.passes + [report.startDuringColdPrewarm, report.longClean].compactMap { $0 }).compactMap(\.failure)
        #expect(failures.isEmpty, "\(failures.joined(separator: "; "))")
        #expect(report.passes.count == warmCount * 2 + 3)
    }

    private func coordinatorPass(index: Int, mode: DictationQuickMode, scenario: FinishLatencyScenario,
                                 model: WorkspaceModel, source: BenchmarkCaptureSource,
                                 expectedFrames: Int64, sustainedAudio: BenchmarkCaptureSource? = nil) async -> CoordinatorLatencyPass {
        var pass = CoordinatorLatencyPass(index: index, mode: mode.rawValue, scenario: scenario)
        let adapter = FinishLatencyAdapter()
        let preferences = DictationPreferences()
        preferences.mode = mode
        let coordinator = DictationCoordinator(backend: model,
            delivery: DictationDeliveryService(adapter: adapter, ownBundleIdentifier: "test.Keystorm.latency",
                ownProcessIdentifier: 999), preferences: preferences)
        let pasteboard = NSPasteboard.withUniqueName()
        coordinator.pasteboard = pasteboard
        coordinator.announceStatus = { _ in }
        defer { coordinator.cancelForShutdown(); pasteboard.releaseGlobally() }
        var lastMetricID = model.performanceMeasurements.last?.id
        func collectMetrics() {
            let recent = model.performanceMeasurements
            guard lastMetricID != recent.last?.id else { return }
            let start = recent.lastIndex { $0.id == lastMetricID }.map { $0 + 1 } ?? recent.startIndex
            pass.runtimeMeasurements.append(contentsOf: recent[start...])
            lastMetricID = recent.last?.id
        }
        do {
            let start = ContinuousClock.now
            coordinator.toggle()
            await coordinator.waitUntilSettled()
            pass.startToCaptureReadyMilliseconds = FinishLatencyHarness.milliseconds(since: start)
            guard coordinator.state == .recording, model.isRecording else {
                throw KeystormError.message("Capture did not start: " + coordinator.message)
            }
            let feedStarted = ContinuousClock.now
            var lastVisibleText = ""
            try await source.feed(from: sustainedAudio) {
                collectMetrics()
                guard let text = model.recordingHUDSnapshot?.transcript, !text.isEmpty, text != lastVisibleText else { return }
                lastVisibleText = text
                pass.visibleFixtureText.append(text)
                pass.liveTextUpdateMilliseconds.append(FinishLatencyHarness.milliseconds(since: feedStarted))
            }
            let feedDuration = FinishLatencyHarness.milliseconds(since: feedStarted)
            pass.fixtureFeedMilliseconds = feedDuration
            let endpoints = [0.0] + pass.liveTextUpdateMilliseconds + [feedDuration]
            pass.longestLiveTextGapMilliseconds = zip(endpoints, endpoints.dropFirst()).map { $1 - $0 }.max()
            let finish = ContinuousClock.now
            coordinator.finish()
            await coordinator.waitUntilSettled()
            pass.finishToReadyMilliseconds = FinishLatencyHarness.milliseconds(since: finish)
            guard coordinator.state == .ready, coordinator.deliveredOnFinish,
                  adapter.writes == [coordinator.resultText], !coordinator.resultText.isEmpty else {
                throw KeystormError.message("Finish did not insert exactly once: " + coordinator.message)
            }
            guard mode != .clean || coordinator.cleanupFailureReason == nil else {
                throw KeystormError.message("Clean fell back to raw: " + (coordinator.cleanupFailureReason ?? "unknown"))
            }
            guard let handle = coordinator.handle,
                  let session = model.sessions.first(where: { $0.id == handle.sessionID }),
                  let take = session.brief?.takes.first(where: { $0.id == handle.takeID }) else {
                throw KeystormError.message("The completed recording was not retained.")
            }
            pass.savedFrames = session.takeSegments(take).reduce(Int64(0)) { $0 + $1.frameCount }
            guard pass.savedFrames == expectedFrames else {
                throw KeystormError.message("The complete source audio was not preserved.")
            }
            collectMetrics()
            let metrics = pass.runtimeMeasurements
            guard sustainedAudio != nil || metrics.filter({ $0.kind == "speech.window" }).count == 1 else {
                throw KeystormError.message("The short dictation did not use one saved-audio decode at Finish.")
            }
            guard metrics.contains(where: { $0.kind == "speech.firstLiveText" }),
                  metrics.filter({ $0.kind == "speech.previewPublished" }).count >= 2 else {
                throw KeystormError.message("The visible bubble did not receive live text and repeated previews before Finish.")
            }
            // Observe actual published text changes across the start, middle and end of speech.
            guard pass.liveTextUpdateMilliseconds.count >= 7,
                  let gap = pass.longestLiveTextGapMilliseconds, gap < 2_500 else {
                throw KeystormError.message("The visible transcript published too few updates or stalled for 2.5 seconds during speech.")
            }
            if let warming = metrics.first(where: { $0.kind == "text.prewarm" }), warming.milliseconds > 2_500,
               !metrics.contains(where: { $0.kind == "speech.previewPublishedDuringWarmup" }) {
                throw KeystormError.message("A long cold cleanup load acquired the worker without publishing any concurrent live text.")
            }
            pass.captureDrainMilliseconds = metrics.last(where: { $0.kind == "capture.drain" })?.milliseconds
            guard pass.captureDrainMilliseconds != nil else {
                throw KeystormError.message("Capture drain was not observed inside Finish.")
            }
            pass.insertedExactlyOnce = true
            pass.outputText = coordinator.resultText
        } catch {
            pass.failure = "\(mode.rawValue) \(scenario.rawValue) pass \(index): " + error.localizedDescription
            coordinator.cancelForShutdown()
            await coordinator.waitUntilSettled()
            await model.pauseRecording()
        }
        collectMetrics()
        pass.previewAudioMilliseconds = pass.runtimeMeasurements.filter { $0.kind == "speech.previewAudio" }
            .reduce(0) { $0 + $1.milliseconds }
        pass.resourcesAfterPass = await model.runtimeResourceSnapshot()
        return pass
    }
}

/// Preloaded immutable PCM follows the same source seam as AVAudioEngine. It never opens a microphone.
@MainActor
private final class BenchmarkCaptureSource: CaptureSource {
    private struct Chunk {
        let buffer: AVReadOnlyAudioPCMBuffer
        let frames: Int64
    }
    private let format: AVAudioFormat
    private let chunks: [Chunk]
    private var deliver: (@Sendable (AVReadOnlyAudioPCMBuffer, CaptureTimestamp) -> Void)?
    private var hostOrigin: UInt64 = 0

    init(audio: URL) throws {
        let file = try AVAudioFile(forReading: audio, commonFormat: .pcmFormatFloat32, interleaved: false)
        format = file.processingFormat
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
        var loaded: [Chunk] = []
        while file.framePosition < file.length {
            let count = AVAudioFrameCount(min(1_600, file.length - file.framePosition))
            try file.read(into: buffer, frameCount: count)
            guard buffer.frameLength == count else { throw KeystormError.message("The fixture WAV ended early.") }
            loaded.append(Chunk(buffer: AVReadOnlyAudioPCMBuffer(copying: buffer), frames: Int64(count)))
        }
        chunks = loaded
    }

    func requestAccess() async -> Bool { true }
    func open() async throws -> AVAudioFormat {
        guard deliver == nil else { throw KeystormError.message("The fixture source is already delivering.") }
        return format
    }
    func start(deliver: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, CaptureTimestamp) -> Void,
               onEvent: @escaping @Sendable (CaptureSourceEvent) -> Void) throws {
        self.deliver = deliver
        hostOrigin = AVAudioTime.hostTime(forSeconds: ProcessInfo.processInfo.systemUptime)
    }
    func stop() { deliver = nil }

    func feed(from alternate: BenchmarkCaptureSource?, observe: () -> Void) async throws {
        let started = ContinuousClock.now
        var cursor: Int64 = 0
        for chunk in alternate?.chunks ?? chunks {
            let due = started.advanced(by: .seconds(Double(cursor + chunk.frames) / format.sampleRate))
            try await Task.sleep(for: max(.zero, ContinuousClock.now.duration(to: due)))
            try Task.checkCancellation()
            guard let deliver else { throw KeystormError.message("The fixture capture stopped before all frames arrived.") }
            let offset = AVAudioTime.hostTime(forSeconds: Double(cursor) / format.sampleRate)
            deliver(chunk.buffer, CaptureTimestamp(sampleTime: cursor, hostTime: hostOrigin + offset))
            cursor += chunk.frames
            observe()
        }
    }
}

nonisolated private struct CoordinatorLatencyPass: Encodable {
    let index: Int
    let mode: String
    let scenario: FinishLatencyScenario
    var startToCaptureReadyMilliseconds: Double?
    var fixtureFeedMilliseconds: Double?
    var finishToReadyMilliseconds: Double?
    var captureDrainMilliseconds: Double?
    var savedFrames: Int64?
    var insertedExactlyOnce = false
    var outputText: String?
    var failure: String?
    var resourcesAfterPass: [String: UInt64] = [:]
    var runtimeMeasurements: [RuntimeMeasurement] = []
    var visibleFixtureText: [String] = []
    var liveTextUpdateMilliseconds: [Double] = []
    var longestLiveTextGapMilliseconds: Double?
    var previewAudioMilliseconds: Double = 0
}

nonisolated private struct CoordinatorLatencySummary: Encodable {
    let mode: String
    let scenario: String
    let metric: String
    let count: Int
    let p50Milliseconds: Double
    let p95Milliseconds: Double
}

nonisolated private struct CoordinatorLatencyReport: Encodable {
    let schemaVersion = 1
    let benchmarkKind = "coordinator-synthetic-v1"
    var fixtureWordTimings: [TimedSpeechWord] = []
    var startDuringColdPrewarm: CoordinatorLatencyPass?
    var longFixture: FinishLatencyFixture?
    var longClean: CoordinatorLatencyPass?
    var hostWorkspaceInitialized = false
    var artifactIdentity: BenchmarkArtifactIdentity?
    var buildInstrumentation: BenchmarkBuildInstrumentation?
    let generatedAt = Date()
    let buildConfiguration = FinishLatencyHarness.buildConfiguration
    let hardwareModel = RuntimePerformanceReport.hardwareModel
    let operatingSystem = ProcessInfo.processInfo.operatingSystemVersionString
    let thermalStateAtStart = ProcessInfo.processInfo.thermalState.rawValue
    var thermalStateAtEnd: Int?
    let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    let fixture: FinishLatencyFixture
    let requestedWarmPassesPerMode: Int
    var textPrewarm: TextPrewarmRun?
    var passes: [CoordinatorLatencyPass] = []
    var summaries: [CoordinatorLatencySummary] = []
    var runtimeSummaries: [String: [RuntimeMetricSummary]] = [:]
    let qualified = false
    let scope = "Real-time preloaded synthetic PCM enters the production AudioCapture source seam. Start runs the coordinator and durable capture setup; Finish includes source stop, writer drain, transcription, optional Clean, validation, durable delivery intent, in-memory insertion and receipt persistence. Physical hotkey latency, hardware microphone startup, HUD paint, real Accessibility/app insertion, battery and sustained qualification are excluded. Cold means a fresh worker when the recording begins; normal prewarming during the recording is enabled. The independent text-prewarmed-first case applies only to Clean. Diagnostic distributions, not a physical end-to-end qualification."

    mutating func complete() {
        thermalStateAtEnd = ProcessInfo.processInfo.thermalState.rawValue
        let metrics: [(String, KeyPath<CoordinatorLatencyPass, Double?>)] = [
            ("startToCaptureReady", \.startToCaptureReadyMilliseconds),
            ("finishToReady", \.finishToReadyMilliseconds),
            ("captureDrain", \.captureDrainMilliseconds)
        ]
        for mode in ["verbatim", "clean"] {
            for scenario in FinishLatencyScenario.allCases {
                let selected = passes.filter { $0.mode == mode && $0.scenario == scenario && $0.failure == nil }
                for (name, key) in metrics {
                    let values = selected.compactMap { $0[keyPath: key] }.sorted()
                    guard let median = FinishLatencyHarness.percentile(values, 0.5),
                          let p95 = FinishLatencyHarness.percentile(values, 0.95) else { continue }
                    summaries.append(CoordinatorLatencySummary(mode: mode, scenario: scenario.rawValue,
                        metric: name, count: values.count, p50Milliseconds: median, p95Milliseconds: p95))
                }
            }
        }
    }
}
