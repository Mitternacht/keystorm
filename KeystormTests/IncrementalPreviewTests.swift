import Foundation
import Testing
@testable import Keystorm

struct IncrementalPreviewTests {
    @Test("Preview reuse replaces the revisable tail and retains older provisional words")
    func revisesTail() throws {
        var preview = IncrementalPreviewTranscript()
        let first = window(start: 0, end: 8, sequence: 1)
        let plan = preview.plan(for: first)
        _ = preview.accept(text: "keep 256 not 512", words: [
            word("keep", 0.5, 1), word("256", 3.1, 3.5), word("not", 5, 5.5), word("512", 7, 7.5)
        ], plan: plan)
        let second = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        #expect(second.window.samples.count < first.samples.count)
        #expect(second.window.endTime == 8.5)
        let start = second.window.startTime
        let revisedResult = preview.accept(text: "256 not 1024", words: [
            word("256", 3.1 - start, 3.5 - start),
            word("not", 5 - start, 5.5 - start), word("1024", 7 - start, 7.5 - start)
        ], plan: second)
        let revised = try #require(revisedResult)
        #expect(revised.text == "keep 256 not 1024")
        #expect(revised.words.map(\.word) == ["keep", "256", "not", "1024"])
    }

    @Test("Invalid timing and discontinuities never stitch unrelated text")
    func fallsBack() throws {
        var preview = IncrementalPreviewTranscript()
        let plan = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "original", words: [], plan: plan)
        #expect(preview.plan(for: window(start: 0, end: 9, sequence: 2)).window.startTime == 0)
        _ = preview.accept(text: "old", words: [word("old", 1, 2)], plan: plan)
        let next = preview.plan(for: window(start: 8, end: 10, sequence: 3, discontinuities: 1))
        let resultResult = preview.accept(text: "new", words: [word("new", 0.5, 1)], plan: next)
        let result = try #require(resultResult)
        #expect(result.text == "new")
        #expect(result.startTime == 8)
    }

    @Test("Confirmed context with an empty revisable tail removes the obsolete provisional words")
    func emptyTail() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep gone", words: [word("keep", 3, 3.5), word("gone", 7, 7.5)], plan: first)
        let next = preview.plan(for: window(start: 0, end: 9, sequence: 2))
        let resultResult = preview.accept(text: "keep", words: [
            word("keep", 3 - next.window.startTime, 3.5 - next.window.startTime)
        ], plan: next)
        let result = try #require(resultResult)
        #expect(result.text == "keep")
        #expect(result.words.map(\.word) == ["keep"])
    }

    @Test("Preview duty cycle stays below half even when a decode takes several seconds")
    func slowWorkerShare() throws {
        #expect(LivePreviewPacing.interval(sequence: 2, lastDecode: .seconds(3)) >= .seconds(6))
    }

    @Test("A rolling ring decodes only the revisable tail and keeps relative word times")
    func rollingRing() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 20, end: 32, sequence: 1))
        _ = preview.accept(text: "older latest", words: [word("older", 6.5, 7), word("latest", 11, 11.5)], plan: first)
        let next = preview.plan(for: window(start: 20.5, end: 32.5, sequence: 2))
        #expect(next.window.samples.count == 104_000)
        let resultResult = preview.accept(text: "older revised", words: [
            word("older", 0.5, 1), word("revised", 4.5, 5)
        ], plan: next)
        let result = try #require(resultResult)
        #expect(result.text == "older revised")
        #expect(result.startTime == 20.5)
        #expect(result.words.first?.startTime == 6)
        #expect(result.words.last?.startTime == 10)
    }

    @Test("A word crossing the four-second boundary stays wholly revisable")
    func crossingRevisionBoundary() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep old tail", words: [
            word("keep", 3, 3.5), word("old", 4.25, 4.75), word("tail", 7, 7.5)
        ], plan: first)
        // The nominal boundary is 4.5 s; the crossing word moves it back to 4.25 s.
        // Extra context independently confirms the retained "keep".
        let next = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        #expect(next.window.startTime == 2.5)
        let resultResult = preview.accept(text: "keep revised tail", words: [
            word("keep", 0.5, 1), word("revised", 1.75, 2.25), word("tail", 4.5, 5)
        ], plan: next)
        let result = try #require(resultResult)
        #expect(result.text == "keep revised tail")
        #expect(result.words.map(\.word) == ["keep", "revised", "tail"])
        #expect(result.words.dropFirst().first?.startTime == 4.25)
    }

    @Test("A new interval never inherits an earlier interval's words or sequence")
    func intervalChangeResetsReuse() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 99))
        _ = preview.accept(text: "old tail", words: [
            word("old", 1, 2), word("tail", 7, 7.5)
        ], plan: first)
        let nextInterval = UUID()
        let next = preview.plan(for: window(start: 0, end: 8.5, sequence: 1, intervalID: nextInterval))
        #expect(next.window.startTime == 0)
        let resultResult = preview.accept(text: "new", words: [word("new", 3, 3.5)], plan: next)
        let result = try #require(resultResult)
        #expect(result.text == "new")
        #expect(result.words.map(\.word) == ["new"])
        #expect(preview.plan(for: window(start: 0, end: 9, sequence: 2,
            intervalID: nextInterval)).window.startTime == 2.5)
    }

    @Test("Incomplete, unordered or nonfinite timings force a full-window retry")
    func invalidTimings() throws {
        for words in [
            [word("partial", 1, 2)],
            [word("whole", 3, 4), word("sentence", 1, 2)],
            [word("whole sentence", .nan, 2)]
        ] {
            var preview = IncrementalPreviewTranscript()
            let first = preview.plan(for: window(start: 0, end: 10, sequence: 1))
            let resultResult = preview.accept(text: "whole sentence", words: words, plan: first)
            let result = try #require(resultResult)
            #expect(result.text == "whole sentence")
            #expect(result.words.isEmpty)
            #expect(preview.plan(for: window(start: 0, end: 11, sequence: 2)).window.startTime == 0)
        }
    }

    @Test("A stale decode cannot replace newer planning state")
    func staleResult() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep tail", words: [word("keep", 3, 3.5), word("tail", 7, 7.5)], plan: first)
        let second = preview.plan(for: window(start: 0, end: 9, sequence: 2))
        _ = preview.accept(text: "keep new", words: [word("keep", 0.5, 1), word("new", 3, 3.5)], plan: second)
        _ = preview.accept(text: "old", words: [], plan: first)
        #expect(preview.plan(for: window(start: 0, end: 10, sequence: 3)).window.startTime > 0)
    }

    @Test("Word reuse keeps Unicode intact and never exceeds the HUD bound")
    func boundedUnicode() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 12, sequence: 1))
        let old = String(repeating: "👩🏽‍💻", count: 1_500)
        _ = preview.accept(text: old + " anchor", words: [word(old, 2, 3), word("anchor", 7, 7.5)], plan: first)
        let next = preview.plan(for: window(start: 0, end: 12.5, sequence: 2))
        let new = String(repeating: "ä", count: 1_500)
        let resultResult = preview.accept(text: "anchor " + new, words: [
            word("anchor", 0.5, 1), word(new, 3, 3.5)
        ], plan: next)
        let result = try #require(resultResult)
        #expect(result.text.count <= 2_400)
        #expect(result.words.map(\.word).joined(separator: " ") == result.text)
        #expect(result.text == "anchor " + new)
    }


    @Test("An untimed cropped response preserves the display and forces one full-window retry")
    func invalidCroppedResponseRetriesFullWindow() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep old tail", words: [
            word("keep", 3, 3.5), word("old", 5, 5.5), word("tail", 7, 7.5)
        ], plan: first)
        let cropped = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        #expect(cropped.window.startTime > 0)
        let rejected = preview.accept(text: "new tail", words: [], plan: cropped)
        #expect(rejected == nil, "An incomplete cropped result must never replace the full preview.")
        let retry = preview.plan(for: window(start: 0, end: 9, sequence: 3))
        #expect(retry.window.startTime == 0)
        let restoredResult = preview.accept(text: "keep new tail", words: [], plan: retry)
        let restored = try #require(restoredResult)
        #expect(restored.text == "keep new tail")
        #expect(restored.words.isEmpty)
    }

    @Test("A newly shifted word at a cropped boundary retries instead of dropping that word")
    func shiftedBoundaryWordRetriesFullWindow() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep old tail", words: [
            word("keep", 3, 3.5), word("old", 4.25, 4.75), word("tail", 7, 7.5)
        ], plan: first)
        let cropped = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        #expect(cropped.window.startTime == 2.5)
        // Confirm the old prefix, but shift "revised" across the revision boundary.
        let rejected = preview.accept(text: "keep revised tail", words: [
            word("keep", 0.5, 1), word("revised", 1.5, 1.9), word("tail", 4.5, 5)
        ], plan: cropped)
        #expect(rejected == nil)
        #expect(preview.plan(for: window(start: 0, end: 9, sequence: 3)).window.startTime == 0)
    }


    @Test("A word shifted wholly into the revisable tail cannot duplicate a retained word")
    func wordShiftedRightRetriesFullWindow() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep boundary tail", words: [
            word("keep", 1, 2), word("boundary", 4.25, 4.4), word("tail", 7, 7.5)
        ], plan: first)
        let cropped = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        #expect(cropped.window.startTime == 4)
        let rejected = preview.accept(text: "boundary tail", words: [
            word("boundary", 0.6, 0.8), word("tail", 3, 3.5)
        ], plan: cropped)
        #expect(rejected == nil, "A shifted word must not become 'keep boundary boundary tail'.")
        let retry = preview.plan(for: window(start: 0, end: 9, sequence: 3))
        #expect(retry.window.startTime == 0)
        let recoveredResult = preview.accept(text: "keep boundary tail", words: [
            word("keep", 1, 2), word("boundary", 4.6, 4.8), word("tail", 7, 7.5)
        ], plan: retry)
        let recovered = try #require(recoveredResult)
        #expect(recovered.text == "keep boundary tail")
    }

    @Test("A word shifted wholly before the revisable tail cannot disappear")
    func wordShiftedLeftRetriesFullWindow() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep boundary tail", words: [
            word("keep", 3.5, 3.9), word("boundary", 4.6, 4.8), word("tail", 7, 7.5)
        ], plan: first)
        let cropped = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        #expect(cropped.window.startTime == 3)
        let rejected = preview.accept(text: "keep boundary tail", words: [
            word("keep", 0.5, 0.9), word("boundary", 1.25, 1.4), word("tail", 4, 4.5)
        ], plan: cropped)
        #expect(rejected == nil, "A shifted word must not become 'keep tail'.")
        let retry = preview.plan(for: window(start: 0, end: 9, sequence: 3))
        #expect(retry.window.startTime == 0)
        let recoveredResult = preview.accept(text: "keep boundary tail", words: [
            word("keep", 3.5, 3.9), word("boundary", 4.25, 4.4), word("tail", 7, 7.5)
        ], plan: retry)
        let recovered = try #require(recoveredResult)
        #expect(recovered.text == "keep boundary tail")
    }

    @Test("Matching acoustic overlap permits reuse despite small timing changes")
    func matchingOverlapKeepsIncrementalDecode() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep boundary old", words: [
            word("keep", 1, 2), word("boundary", 4.25, 4.4), word("old", 7, 7.5)
        ], plan: first)
        let cropped = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        #expect(cropped.window.samples.count == 72_000)
        let result = preview.accept(text: "boundary revised", words: [
            word("boundary", 0.1, 0.35), word("revised", 3, 3.5)
        ], plan: cropped)
        let accepted = try #require(result)
        #expect(accepted.text == "keep boundary revised")
        #expect(accepted.words.map(\.word) == ["keep", "boundary", "revised"])
        #expect(preview.plan(for: window(start: 0, end: 9, sequence: 3)).window.startTime > 0)
    }

    @Test("A zero-duration word on the boundary belongs to the revisable tail once")
    func zeroDurationBoundaryWordIsNotDuplicated() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep boundary tail", words: [
            word("keep", 3, 3.5), word("boundary", 4.5, 4.5), word("tail", 7, 7.5)
        ], plan: first)
        let cropped = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        let result = preview.accept(text: "keep boundary tail", words: [
            word("keep", 0.5, 1), word("boundary", 2, 2), word("tail", 4.5, 5)
        ], plan: cropped)
        let accepted = try #require(result)
        #expect(accepted.words.map(\.word) == ["keep", "boundary", "tail"])
        #expect(accepted.text == "keep boundary tail")
    }


    @Test("A formerly empty overlap is extended and cannot duplicate a word shifted beyond half a second")
    func emptyOverlapExtendsToConfirmAnchor() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep boundary tail", words: [
            word("keep", 1, 2), word("boundary", 3.7, 3.9), word("tail", 7, 7.5)
        ], plan: first)
        let cropped = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        #expect(cropped.window.startTime <= 3.2)
        #expect(cropped.window.startTime > 3)
        let start = cropped.window.startTime
        let rejected = preview.accept(text: "boundary tail", words: [
            word("boundary", 4.55 - start, 4.8 - start), word("tail", 7 - start, 7.5 - start)
        ], plan: cropped)
        #expect(rejected == nil)
        #expect(preview.plan(for: window(start: 0, end: 9, sequence: 3)).window.startTime == 0)
    }

    @Test("A distant retained word uses the full ring instead of an unbounded crop extension")
    func distantAnchorFallsBackToFullRing() throws {
        var preview = IncrementalPreviewTranscript()
        let first = preview.plan(for: window(start: 0, end: 8, sequence: 1))
        _ = preview.accept(text: "keep tail", words: [
            word("keep", 1, 2), word("tail", 7, 7.5)
        ], plan: first)
        let next = preview.plan(for: window(start: 0, end: 8.5, sequence: 2))
        #expect(next.window.startTime == 0)
        #expect(next.window.samples.count == 136_000)
        let emptyResult = preview.accept(text: "", words: [], plan: next)
        let empty = try #require(emptyResult)
        #expect(empty.text.isEmpty)
        #expect(empty.words.isEmpty)
    }

    @MainActor
    @Test("Slow failed and cancelled previews retain their worker cost for retry pacing")
    func slowFailedAttemptBacksOff() async throws {
        for cancelled in [false, true] {
            let origin = ContinuousClock.now
            var elapsed: Duration = .zero
            var measured: Duration = .milliseconds(20)
            do {
                let _: Void = try await LivePreviewPacing.measureAttempt(
                    now: { origin.advanced(by: elapsed) },
                    recordDuration: { measured = $0 }
                ) {
                    elapsed = .seconds(8)
                    if cancelled { throw CancellationError() }
                    throw PreviewAttemptFailure.expected
                }
                Issue.record("The timing wrapper must propagate the attempt's failure.")
            } catch {
                let expected = cancelled ? error is CancellationError : error is PreviewAttemptFailure
                #expect(expected)
            }
            #expect(measured == .seconds(8))
            let retryAfter = origin.advanced(by: elapsed + .seconds(2))
            let pacedNext = origin.advanced(by: LivePreviewPacing.interval(sequence: 1, lastDecode: measured))
            let nextStart = max(retryAfter, pacedNext)
            #expect(origin.duration(to: nextStart) == .seconds(16))
            #expect(origin.advanced(by: elapsed).duration(to: nextStart) == .seconds(8),
                "An eight-second failure must leave at least eight seconds to other work, not only two.")
        }
    }

    @Test("A dictation overlap can move across its previous boundary when the timed words agree",
          arguments: ["may", "might", "may may"])
    func dictationAnchor(_ response: String) {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 2.45, sequence: 1))
        _ = preview.accept(text: "keep May earlier", words: [
            word("keep", 0.1, 0.3), word("May", 1.7, 1.9), word("earlier", 2.2, 2.4)
        ], plan: first)
        let plan = preview.plan(for: window(start: 0, end: 2.65, sequence: 2))
        let start = plan.window.startTime
        var words = [word(response == "might" ? "might" : "may", 1.82 - start, 2.08 - start)]
        if response == "may may" { words.append(word("may", 1.94 - start, 2.14 - start)) }
        words.append(word("again", 2.3 - start, 2.6 - start))
        let result = preview.accept(text: response + " again", words: words, plan: plan)
        #expect(result?.text == (response == "may" ? "keep May again" : nil))
    }

    @Test("The first dictation preview includes the opening even if recognition starts late")
    func delayedFirstDictationPreview() {
        let preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 4, sequence: 1))
        #expect(first.window.startTime == 0)
    }

    @Test("A delayed dictation update retains earlier words through a pause")
    func dictationAcrossSilence() throws {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 3, sequence: 1))
        _ = preview.accept(text: "first words", words: [
            word("first", 0.1, 0.3), word("words", 0.5, 0.8)
        ], plan: first)
        let next = preview.plan(for: window(start: 0, end: 4.8, sequence: 2, sample: 0))
        #expect(next.window.startTime <= 3 && next.window.startTime >= 2.5)
        #expect(preview.accept(text: "", words: [], plan: next)?.text == "first words")
        let third = preview.plan(for: window(start: 0, end: 6.4, sequence: 3))
        #expect(preview.accept(text: "again", words: [word("again", 5.8 - third.window.startTime, 6.1 - third.window.startTime)], plan: third)?.text == "first words again")
    }

    @Test("An empty recognition of audible input rechecks the missed words")
    func dictationEmptyDuringSpeech() throws {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 3, sequence: 1))
        _ = preview.accept(text: "first", words: [word("first", 0.1, 0.4)], plan: first)
        let clipped = preview.plan(for: window(start: 0, end: 4.8, sequence: 2))
        #expect(clipped.window.startTime > 0)
        #expect(preview.accept(text: "", words: [], plan: clipped) == nil)
        let retry = preview.plan(for: window(start: 0, end: 5.2, sequence: 3))
        #expect(retry.window.startTime == 0)
        let retried = preview.accept(text: "first missed", words: [
            word("first", 0.1, 0.4), word("missed", 4.1, 4.5)
        ], plan: retry)
        let recovered = try #require(retried)
        #expect(recovered.text == "first missed")
    }

    @Test("An early shifted anchor cannot create an out-of-order word sequence")
    func dictationShiftedAnchor() {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 2, sequence: 1))
        _ = preview.accept(text: "keep May", words: [
            word("keep", 0.1, 0.3), word("May", 1.2, 1.45)
        ], plan: first)
        let next = preview.plan(for: window(start: 0, end: 2.3, sequence: 2))
        let start = next.window.startTime
        let words = [word("may", 1.05 - start, 1.35 - start), word("again", 1.12 - start, 1.55 - start)]
        #expect(preview.accept(text: "may again", words: words, plan: next) == nil)
    }

    @Test("Rolling dictation keeps spoken words until saved transcription can replace them")
    func dictationBeyondRing() throws {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let initial = preview.plan(for: window(start: 0, end: 12, sequence: 1))
        _ = preview.accept(text: "opening last", words: [
            word("opening", 0.1, 0.4), word("last", 11.6, 11.9)
        ], plan: initial)
        let next = preview.plan(for: window(start: 0.8, end: 12.8, sequence: 2))
        let start = next.window.startTime
        let merged = preview.accept(text: "last word", words: [
            word("last", 11.6 - start, 11.9 - start), word("word", 12.1 - start, 12.6 - start)
        ], plan: next)
        let result = try #require(merged)
        #expect(result.text == "opening last word")
        #expect(abs(result.startTime + result.words[0].startTime - 0.1) < 0.001)
    }

    @Test("An isolated revision to an earlier timed word waits for another decode while the tail advances")
    func dictationEarlierRevision() {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 0.8, sequence: 1))
        _ = preview.accept(text: "we send notes", words: [
            word("we", 0.01, 0.08), word("send", 0.10, 0.30), word("notes", 0.52, 0.70)
        ], plan: first)
        let next = preview.plan(for: window(start: 0, end: 0.95, sequence: 2))
        let start = next.window.startTime
        let result = preview.accept(text: "we sent messages today", words: [
            word("we", 0.01 - start, 0.08 - start), word("sent", 0.10 - start, 0.30 - start),
            word("messages", 0.52 - start, 0.72 - start), word("today", 0.78 - start, 0.93 - start)
        ], plan: next)
        #expect(result?.text == "we send messages today")

        // A missing anchor triggers an independent wider decode of the disputed sound.
        let ambiguous = preview.plan(for: window(start: 0, end: 1, sequence: 3))
        #expect(preview.accept(text: "other", words: [
            word("other", 0.8 - ambiguous.window.startTime, 0.93 - ambiguous.window.startTime)
        ], plan: ambiguous) == nil)
        let wider = preview.plan(for: window(start: 0, end: 1.05, sequence: 4))
        #expect(wider.window.startTime == 0)
        let confirmed = preview.accept(text: "we sent messages today", words: [
            word("we", 0.01, 0.08), word("sent", 0.10, 0.30),
            word("messages", 0.52, 0.72), word("today", 0.78, 0.93)
        ], plan: wider)
        #expect(confirmed?.text == "we sent messages today")
    }

    @Test("A provisional full stop at the acoustic edge does not become a mid-sentence period")
    func dictationEdgePunctuation() {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 0.7, sequence: 1))
        let result = preview.accept(text: "Keep it local.", words: [
            word("Keep", 0.01, 0.15), word("it", 0.2, 0.3), word("local.", 0.4, 0.67)
        ], plan: first)
        #expect(result?.text == "Keep it local")
    }

    @Test("Right context confirms or releases a deferred period when the word becomes the splice anchor",
          arguments: [true, false])
    func corroboratedAnchorPunctuation(confirmed: Bool) {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let opening = preview.plan(for: window(start: 0, end: 2, sequence: 1))
        let provisional = preview.accept(text: "Stay local.", words: [
            word("Stay", 0.7, 0.95), word("local.", 1.4, 1.7)
        ], plan: opening)
        #expect(provisional?.text == "Stay local")
        let next = preview.plan(for: window(start: 0, end: 2.5, sequence: 2))
        let start = next.window.startTime
        let anchor = confirmed ? "local." : "local"
        let result = preview.accept(text: anchor + " Tomorrow", words: [
            word(anchor, 1.4 - start, 1.7 - start), word("Tomorrow", 2.1 - start, 2.45 - start)
        ], plan: next)
        #expect(result?.text == "Stay " + anchor + " Tomorrow")
    }

    @Test("A normal crop uses less left context while an ambiguous splice retains wider validation")
    func dictationAnchorContextDuringRecovery() {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let opening = preview.plan(for: window(start: 0, end: 4, sequence: 1))
        _ = preview.accept(text: "first earlier later edge", words: [
            word("first", 0.1, 0.3), word("earlier", 1.8, 2.1),
            word("later", 2.8, 3.1), word("edge", 3.8, 3.95)
        ], plan: opening)
        let normal = preview.plan(for: window(start: 0, end: 4.1, sequence: 2))
        #expect(abs(normal.window.startTime - 2.6) < 0.001)
        #expect(preview.accept(text: "misheard", words: [word("misheard", 0.3, 0.5)], plan: normal) == nil)
        let retry = preview.plan(for: window(start: 0, end: 4.3, sequence: 3))
        #expect(abs(retry.window.startTime - 1.5) < 0.001)
        let result = preview.accept(text: "earlier words", words: [
            word("earlier", 0.3, 0.6), word("words", 2.3, 2.6)
        ], plan: retry)
        #expect(result?.text == "first earlier words")
    }

    @Test("An available timed anchor just outside the ordinary short crop avoids a full ring replay")
    func dictationUsesAvailableBoundedAnchor() {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let opening = preview.plan(for: window(start: 0, end: 12, sequence: 1))
        _ = preview.accept(text: "old anchor syllable", words: [
            word("old", 0.1, 0.4), word("anchor", 10.6, 10.9), word("syllable", 11.7, 11.95)
        ], plan: opening)
        let next = preview.plan(for: window(start: 0.6, end: 12.6, sequence: 2))
        let start = next.window.startTime
        #expect(start > 10 && start < 10.6)
        let result = preview.accept(text: "anchor syllables follow", words: [
            word("anchor", 10.6 - start, 10.9 - start), word("syllables", 11.7 - start, 11.96 - start),
            word("follow", 12.1 - start, 12.45 - start)
        ], plan: next)
        #expect(result?.text == "old anchor syllables follow")
    }

    @Test("Retiming an unrelated older word does not duplicate its neighbor")
    func dictationRetimeIsNotAWordRevision() {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 0.8, sequence: 1))
        _ = preview.accept(text: "the notes today", words: [
            word("the", 0.10, 0.30), word("notes", 0.32, 0.5), word("today", 0.6, 0.78)
        ], plan: first)
        let next = preview.plan(for: window(start: 0, end: 1.05, sequence: 2))
        // Force a full-window retry: no old word matches the crop, including its anchor.
        _ = preview.accept(text: "changed", words: [
            word("changed", 0.7 - next.window.startTime, 0.9 - next.window.startTime)
        ], plan: next)
        let wider = preview.plan(for: window(start: 0, end: 1.1, sequence: 3))
        let result = preview.accept(text: "keep the notes today", words: [
            word("keep", 0.10, 0.30), word("the", 0.32, 0.48),
            word("notes", 0.52, 0.76), word("today", 0.86, 1.05)
        ], plan: wider)
        #expect(result?.text == "keep the notes today")
    }

    @Test("Full recovery keeps earlier speech when the decoder omits the ring's leading language")
    func dictationFullRecoveryPreservesMissedOpening() {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 12, sequence: 1))
        _ = preview.accept(text: "save five files wir sprechen", words: [
            word("save", 5.2, 5.6), word("five", 5.7, 6), word("files", 6.1, 6.5),
            word("wir", 11.3, 11.55), word("sprechen", 11.65, 11.94)
        ], plan: first)
        let next = preview.plan(for: window(start: 4, end: 16, sequence: 2))
        #expect(next.window.startTime == 4)
        let result = preview.accept(text: "wir sprechen jetzt", words: [
            word("wir", 7.32, 7.56), word("sprechen", 7.66, 7.94), word("jetzt", 10.1, 10.5)
        ], plan: next)
        #expect(result?.text == "save five files wir sprechen jetzt")
    }

    @Test("Full recovery preserves a word divided by the rolling ring when the following sound still matches",
          arguments: [true, false])
    func dictationFullRecoveryPreservesCrossingWord(matched: Bool) {
        var preview = IncrementalPreviewTranscript(isDictation: true)
        let first = preview.plan(for: window(start: 0, end: 12, sequence: 1))
        _ = preview.accept(text: "files Wir zuletzt", words: [
            word("files", 3.48, 4.2),
            word("Wir", 4.2, 4.44), word("zuletzt", 11.6, 11.94)
        ], plan: first)
        let next = preview.plan(for: window(start: 4, end: 16, sequence: 2))
        #expect(next.window.startTime == 4)
        let opening = matched ? "Wir" : "Sie"
        let result = preview.accept(text: opening + " sprechen", words: [
            word(opening, 0.24, 0.56), word("sprechen", 0.58, 0.96)
        ], plan: next)
        #expect(result?.text == (matched ? "files Wir sprechen" : "Sie sprechen"))
        if matched, let result, let first = result.words.first {
            #expect(abs(result.startTime + first.startTime - 3.48) < 0.001)
        }
    }

    private enum PreviewAttemptFailure: Error { case expected }

    private func window(start: Double, end: Double, sequence: Int64,
                        discontinuities: Int64 = 0, sample: Float = 0.1,
                        intervalID: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!) -> LiveAudioWindow {
        LiveAudioWindow(intervalID: intervalID,
            sequence: sequence, startTime: start, endTime: end,
            samples: Array(repeating: sample, count: Int((end - start) * 16_000)),
            droppedBuffers: 0, discontinuityCount: discontinuities, bufferIssue: nil)
    }

    private func word(_ text: String, _ start: Double, _ end: Double) -> TimedSpeechWord {
        TimedSpeechWord(word: text, startTime: start, endTime: end)
    }
}
