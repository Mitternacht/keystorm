import Foundation

/// Paces preview starts from measured decode cost. Saved transcription and Finish keep
/// at least half the inference lane even when a preview takes several seconds.
nonisolated enum LivePreviewPacing {
    static let firstWindowInterval: Duration = .milliseconds(100)
    static let steadyInterval: Duration = .milliseconds(2_250)
    static let maximumWorkerShare = 0.5
    static let decodedSecondsPerSecond = 2.0
    static let shortDictationSeconds = 15.0

    static func interval(sequence: Int64, lastDecode: Duration, decodedSamples: Int = 0, isDictation: Bool = false, recovering: Bool = false) -> Duration {
        guard sequence > 0 else { return firstWindowInterval }
        let audioInterval = Duration.seconds(Double(decodedSamples) / Double(LiveSpeechPreviewPCM.sampleRate) / decodedSecondsPerSecond)
        let workerInterval = max(.zero, lastDecode) * (1 / maximumWorkerShare)
        if isDictation {
            // A recovery may replay the whole ring. Pace the next spoken words by actual
            // worker occupancy; charging half the replay's audio length freezes the HUD.
            let cadence: Duration = recovering ? .milliseconds(150) : max(.milliseconds(300), min(.milliseconds(400), audioInterval))
            return max(cadence, workerInterval)
        }
        return max(steadyInterval, audioInterval, workerInterval)
    }

    /// Failures and cancellation consume the same worker time as successful recognition.
    /// Recording in defer keeps retry scheduling from using a previous, shorter decode.
    @MainActor
    static func measureAttempt<Result>(
        now: () -> ContinuousClock.Instant = { .now },
        recordDuration: (Duration) -> Void,
        operation: () async throws -> Result
    ) async rethrows -> Result {
        let started = now()
        defer { recordDuration(started.duration(to: now())) }
        return try await operation()
    }
}

/// Reuses timed provisional words with half a second of acoustic context. Short dictation
/// revises a smaller tail. Missing alignment restarts from the available audio ring.
nonisolated struct IncrementalPreviewTranscript {
    struct Plan: Sendable {
        let window: LiveAudioWindow
        fileprivate let originalStart: Double
        fileprivate let replaceFrom: Double
        fileprivate let prefix: [TimedSpeechWord]
        /// Retained words that the cropped acoustic context must independently confirm.
        fileprivate let overlap: [String]
        fileprivate var anchor: TimedSpeechWord?
        fileprivate var isCropped = false
    }

    struct Result: Sendable {
        let text: String
        /// Relative to startTime, as RecordingHUDSession expects.
        let words: [TimedSpeechWord]
        let startTime: Double
        let endTime: Double
    }

    private var intervalID: UUID?
    private var discontinuities: Int64 = -1
    private var sequence: Int64 = -1
    private var endTime: Double = 0
    private var absoluteWords: [TimedSpeechWord] = []
    private var canReuse = false
    private let isDictation: Bool
    private enum Recovery { case normal, wider, full }
    private var recovery = Recovery.normal
    var needsDictationRetry: Bool { isDictation && recovery != .normal }
    private var lastWasSilent = false

    init(isDictation: Bool = false) { self.isDictation = isDictation }

    func plan(for window: LiveAudioWindow) -> Plan {
        let continuous = intervalID == window.intervalID && discontinuities == window.discontinuityCount &&
            window.sequence > sequence && window.endTime > endTime && window.startTime <= endTime
        if isDictation { return dictationPlan(window, continuous: continuous) }

        let full = Plan(window: window, originalStart: window.startTime, replaceFrom: window.startTime, prefix: [], overlap: [])
        guard canReuse, continuous, window.endTime - endTime <= 4, window.endTime - window.startTime > 4.5 else { return full }
        var boundary = max(window.startTime, min(window.endTime - 4, endTime))
        if let crossing = absoluteWords.first(where: { $0.startTime < boundary && $0.endTime > boundary }) {
            boundary = crossing.startTime
        }
        let prefix = absoluteWords.filter { $0.startTime >= window.startTime && $0.startTime < boundary && $0.endTime <= boundary }
        guard !prefix.isEmpty else { return full }
        let ordinaryStart = max(window.startTime, boundary - 0.5)
        var start = ordinaryStart
        if !prefix.contains(where: { $0.endTime >= ordinaryStart }), let anchor = prefix.last {
            start = max(window.startTime, anchor.startTime - 0.5)
            guard ordinaryStart - start <= 2 else { return full }
        }
        guard start > window.startTime else { return full }
        return cropped(window, from: start, boundary: boundary, prefix: prefix)
    }

    /// Re-decode one whole, identifiable word before the new speech. Only that word has to
    /// align. A clipped syllable at the very left of the audio is not a second anchor.
    private func dictationPlan(_ window: LiveAudioWindow, continuous: Bool) -> Plan {
        let full = Plan(window: window, originalStart: window.startTime, replaceFrom: window.startTime,
                        prefix: continuous ? absoluteWords.filter { $0.endTime < window.startTime } : [], overlap: [])
        guard continuous, recovery != .full else { return full }
        let boundary = min(endTime, window.endTime - (recovery == .wider ? 1.45 : 0.45))
        if canReuse, let index = absoluteWords.lastIndex(where: { $0.startTime >= window.startTime &&
            $0.startTime < boundary && $0.endTime <= boundary }) {
            let anchor = absoluteWords[index]
            let start = max(window.startTime, anchor.startTime - 0.30)
            if window.endTime - start <= (recovery == .wider ? 3.2 : 1.9) {
                var plan = cropped(window, from: start, boundary: anchor.endTime, prefix: Array(absoluteWords[...index]))
                plan.anchor = anchor
                return plan
            }
        }
        // A confirmed pause and a result without usable timings both need bounded recovery.
        // Include all new audio since the previous result. Keep old words only across clear silence.
        let start = max(window.startTime, min(endTime - 0.24, window.endTime - (lastWasSilent ? 0.8 : 2.0)))
        if start > window.startTime, window.endTime - start <= 3.2,
           lastWasSilent || (absoluteWords.last?.endTime ?? -.infinity) + 0.32 <= start {
            return cropped(window, from: start, boundary: start, prefix: absoluteWords)
        }
        return full
    }

    private func cropped(_ window: LiveAudioWindow, from start: Double, boundary: Double,
                         prefix: [TimedSpeechWord]) -> Plan {
        let offset = min(window.samples.count, max(0, Int(((start - window.startTime) * 16_000).rounded(.down))))
        let cut = window.startTime + Double(offset) / 16_000
        let suffix = LiveAudioWindow(intervalID: window.intervalID, sequence: window.sequence,
            startTime: cut, endTime: window.endTime, samples: Array(window.samples.dropFirst(offset)),
            droppedBuffers: window.droppedBuffers, discontinuityCount: window.discontinuityCount, bufferIssue: window.bufferIssue)
        return Plan(window: suffix, originalStart: min(window.startTime, prefix.first?.startTime ?? window.startTime),
                    replaceFrom: boundary, prefix: prefix,
                    overlap: prefix.filter { $0.endTime >= cut }.map { Self.normalized($0.word) }, isCropped: true)
    }

    /// Nil keeps the current display until a wider window can resolve the ambiguous splice.
    mutating func accept(text: String, words: [TimedSpeechWord], plan: Plan) -> Result? {
        let window = plan.window
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let quietWindow = isDictation && value.isEmpty && !window.samples.contains { $0 != 0 }
        let duration = window.endTime - window.startTime
        var previousStart = -1.0
        let valid = words.count <= 150 && words.allSatisfy { word in
            defer { previousStart = word.startTime }
            return !word.word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && word.startTime.isFinite && word.endTime.isFinite
                && word.startTime >= 0 && word.startTime >= previousStart
                && word.endTime >= word.startTime && word.endTime <= duration + 0.5
        } && words.reduce(0, { $0 + $1.word.count + 1 }) <= 2_400
        // Do not freeze text that was absent from the native word timings.
        let timedText = words.map(\.word).joined(separator: " ")
        let completeTimings = valid && (value.isEmpty ? words.isEmpty :
            !words.isEmpty && Self.normalized(value) == Self.normalized(timedText))
        let fresh = words.map {
            TimedSpeechWord(word: $0.word, startTime: window.startTime + $0.startTime,
                            endTime: window.startTime + $0.endTime)
        }
        // Confirm the overlap acoustically before retaining old words. A word may shift
        // wholly across the boundary without straddling it: timestamp-only filtering would
        // then duplicate a retained word or erase a revisable one. Changed or missing overlap
        // is ambiguous, so keep the current display and retry the complete ring.
        let freshOverlap = fresh.filter {
            $0.startTime < plan.replaceFrom && $0.endTime <= plan.replaceFrom
        }.map { Self.normalized($0.word) }
        let crossesBoundary = fresh.contains { $0.startTime < plan.replaceFrom && $0.endTime > plan.replaceFrom }
        var prefix = plan.prefix
        var tail = fresh.filter { $0.startTime >= plan.replaceFrom }
        if plan.anchor != nil {
            // The first complete word in the crop may change at a sentence boundary.
            // An earlier complete word can still establish a splice and revise that guess.
            let splice = prefix.indices.reversed().lazy.compactMap { index -> (Int, Int)? in
                let candidate = plan.prefix[index]
                guard candidate.startTime >= window.startTime, let match = Self.match(candidate, in: fresh),
                      fresh.dropFirst(match + 1).first.map({ $0.startTime >= candidate.startTime }) ?? true else { return nil }
                return (index, match)
            }.first
            guard completeTimings, let (index, match) = splice else {
                if window.sequence > sequence {
                    sequence = window.sequence
                    recovery = recovery == .normal ? .wider : .full
                }
                return nil
            }
            prefix = Array(prefix[...index])
            tail = Array(fresh.dropFirst(match + 1))
        } else if isDictation && plan.isCropped &&
                    (!completeTimings || (value.isEmpty && !quietWindow)) {
            // Crops can decode as empty even during speech. Recheck the full context once.
            if window.sequence > sequence {
                sequence = window.sequence
                recovery = .full
            }
            return nil
        } else if !isDictation && !plan.prefix.isEmpty &&
                    (!completeTimings || freshOverlap != plan.overlap || crossesBoundary) {
            if intervalID != window.intervalID || window.sequence > sequence {
                intervalID = window.intervalID
                discontinuities = window.discontinuityCount
                sequence = window.sequence
                canReuse = false
            }
            return nil
        }
        let combined = completeTimings ? prefix + tail : []
        var bounded = Array(combined.suffix(150))
        while bounded.reduce(0, { $0 + $1.word.count + 1 }) > 2_400 { bounded.removeFirst() }
        let start = plan.prefix.isEmpty || !completeTimings ? window.startTime :
            min(plan.originalStart, plan.prefix.first?.startTime ?? plan.originalStart)
        let rendered = completeTimings
            ? String(bounded.map(\.word).joined(separator: " ").suffix(2_400))
            : String(value.suffix(2_400))
        // A late result may be displayed only by the caller's own epoch guard; it must
        // never replace the state used to plan a newer window.
        if intervalID != window.intervalID || window.sequence > sequence {
            intervalID = window.intervalID
            discontinuities = window.discontinuityCount
            sequence = window.sequence
            endTime = window.endTime
            absoluteWords = bounded
            canReuse = completeTimings && !bounded.isEmpty
            recovery = .normal
            lastWasSilent = quietWindow
        }
        return Result(text: rendered, words: bounded.map {
            TimedSpeechWord(word: $0.word, startTime: max(0, $0.startTime - start),
                            endTime: max(0, $0.endTime - start))
        }, startTime: start, endTime: window.endTime)
    }

    private static func match(_ anchor: TimedSpeechWord, in fresh: [TimedSpeechWord]) -> Int? {
        // Sentence punctuation and case can change at the beginning of a short clip.
        // Keep internal punctuation, signs and decimal points significant.
        func key(_ word: String) -> String {
            String(word.reversed().drop(while: { ".,!?;:…".contains($0) }).reversed()).lowercased()
        }
        let expected = key(anchor.word)
        guard !expected.isEmpty else { return nil }
        let candidates = fresh.indices.filter { i in
            abs(fresh[i].startTime - anchor.startTime) <= 0.26 &&
            abs(fresh[i].endTime - anchor.endTime) <= 0.32 && key(fresh[i].word) == expected
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
