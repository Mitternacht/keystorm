import Foundation

/// Finds substantial audible regions omitted by a decoder's native word timeline.
/// This is an omission check, not language identification or a general speech-quality score.
enum SpeechGapRecovery {
    /// Validate the decoder's original repair-relative evidence before any clipping can hide a fault.
    static func validatedRepairWords(_ words: [TimedSpeechWord], repairStart: Double,
                                     repairDuration: Double, ownedGap: Range<Double>) throws -> [TimedSpeechWord] {
        guard repairStart.isFinite, repairStart >= 0, repairDuration.isFinite,
              (0.3...15).contains(repairDuration),
              ownedGap.lowerBound.isFinite, ownedGap.upperBound.isFinite,
              ownedGap.lowerBound >= repairStart - 0.000_001,
              ownedGap.upperBound <= repairStart + repairDuration + 0.000_001,
              ownedGap.lowerBound < ownedGap.upperBound,
              words.allSatisfy({
                  !$0.word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.word.utf8.count <= 4_096 &&
                  $0.startTime.isFinite && $0.endTime.isFinite &&
                  $0.startTime >= -0.1 && $0.endTime >= $0.startTime && $0.endTime <= repairDuration + 0.1
              }) else {
            throw KeystormError.message("The local speech repair returned invalid timing for its own audio. Nothing was inserted.")
        }
        // A fresh decoder on a short fragment can fall into a loop ("un precio de la precio de la precio"). Such
        // words are invented, not recovered, so the gap stays open instead.
        guard !hasDegenerateRepetition(words.map(\.word)) else { return [] }
        return words.compactMap { word in
            let start = repairStart + max(0, word.startTime)
            let end = repairStart + min(repairDuration, word.endTime)
            let midpoint = (start + end) / 2
            guard end >= start, midpoint >= ownedGap.lowerBound, midpoint < ownedGap.upperBound else { return nil }
            return TimedSpeechWord(word: word.word, startTime: max(ownedGap.lowerBound, start),
                                   endTime: min(ownedGap.upperBound, end))
        }
    }

    static func markingUnknownTokens(in text: String) -> String {
        guard text.contains("<unk>") else { return text }
        return text.replacingOccurrences(of: #"(?<=\S)<unk>"#, with: " [unclear]", options: .regularExpression)
            .replacingOccurrences(of: "<unk>", with: "[unclear]")
    }

    struct SuspectSpan {
        let wordIndices: Range<Int>
        let evidence: Range<Double>
        let crops: [Range<Double>]
    }

    /// The caller supplies only lexical token times from the full-window decoder.
    /// Numeric unknowns use their own word and two small margins. Other weak
    /// words need a short phrase bounded on both sides by distinct quiet pauses.
    static func suspectSpans(samples: [Float], words: [TimedSpeechWord], unknownEnds: [Double],
                             weakTimes: [Double]) -> [SuspectSpan] {
        guard !samples.isEmpty, samples.count <= 240_000 else { return [] }
        let duration = Double(samples.count) / 16_000
        guard words.allSatisfy({ $0.startTime.isFinite && $0.endTime.isFinite && $0.startTime >= 0 &&
            $0.endTime >= $0.startTime && $0.endTime <= duration }) else { return [] }
        var suspects: [SuspectSpan] = []
        func crop(_ span: Range<Double>, pad: Double) -> Range<Double> {
            max(0, span.lowerBound - pad)..<min(duration, span.upperBound + pad)
        }
        for index in words.indices where words[index].word.contains("<unk>") && words[index].word.contains(where: \.isNumber) {
            let word = words[index]
            guard let end = unknownEnds.first(where: { $0 >= word.startTime && $0 <= word.endTime + 0.001 }),
                  end > word.startTime, word.endTime - word.startTime <= 2 else { continue }
            let span = word.startTime..<word.endTime
            let evidence = max(0, word.startTime - 0.06)..<min(duration, end + 0.10)
            suspects.append(SuspectSpan(wordIndices: index..<index + 1, evidence: evidence,
                                        crops: [crop(span, pad: 0.12), crop(span, pad: 0.24)]))
            if suspects.count == 2 { return suspects }
        }
        guard !weakTimes.isEmpty else { return suspects }
        var pauses: [Range<Double>] = []
        var quietStart: Int?
        for offset in stride(from: 0, to: samples.count, by: 160) {
            let frame = samples[offset..<min(samples.count, offset + 160)]
            if frame.reduce(0, { $0 + $1 * $1 }) < 0.000001 * Float(frame.count) {
                quietStart = quietStart ?? offset
            } else if let start = quietStart {
                if offset - start >= 2_240 {
                    pauses.append((Double(start) / 16_000)..<(Double(offset) / 16_000))
                }
                quietStart = nil
            }
        }
        for (before, after) in zip(pauses, pauses.dropFirst()) {
            let left = (before.lowerBound + before.upperBound) / 2
            let right = (after.lowerBound + after.upperBound) / 2
            guard (0.35...2.5).contains(right - left),
                  weakTimes.contains(where: { $0 >= before.lowerBound - 0.08 && $0 < after.lowerBound }) else { continue }
            let owned = words.indices.filter {
                let middle = (words[$0].startTime + words[$0].endTime) / 2
                return middle >= before.lowerBound - 0.08 && middle < after.lowerBound
            }
            guard let first = owned.first, let last = owned.last, first > 0, last + 1 < words.count,
                  owned.count <= 8, !suspects.contains(where: { $0.wordIndices.overlaps(first..<last + 1) }) else { continue }
            let span = left..<right
            suspects.append(SuspectSpan(wordIndices: first..<last + 1, evidence: before.lowerBound..<after.upperBound,
                                        crops: [crop(span, pad: 0.06), crop(span, pad: 0.09)]))
            if suspects.count == 2 { break }
        }
        return suspects
    }

    /// Keep a disputed phrase only when two distinct crops agree, in time and in
    /// words, and both retain the digits and negation already heard.
    static func agreedRepair(original: [TimedSpeechWord], first: [TimedSpeechWord],
                             second: [TimedSpeechWord], reliableWords: [String] = []) -> [TimedSpeechWord]? {
        let stops = CharacterSet(charactersIn: ".,!?;:")
        func lexeme(_ word: String) -> String { word.trimmingCharacters(in: stops).lowercased() }
        let existing = original.map { lexeme($0.word) }
        let replacement = first.map { lexeme($0.word) }
        guard !original.isEmpty, (1...8).contains(first.count), replacement == second.map({ lexeme($0.word) }),
              !replacement.contains(where: { $0.isEmpty || $0.contains("<unk>") }),
              replacement != existing, !hasDegenerateRepetition(replacement),
              zip(first, second).allSatisfy({ abs(($0.startTime + $0.endTime) - ($1.startTime + $1.endTime)) <= 0.4 }),
              existing.filter(DictationTransformPolicy.isNegation) == replacement.filter(DictationTransformPolicy.isNegation)
        else { return nil }
        var remaining = replacement[...]
        for word in reliableWords {
            guard let index = remaining.firstIndex(of: lexeme(word)) else { return nil }
            remaining = remaining.suffix(from: remaining.index(after: index))
        }
        let knownNumbers = existing.map { $0.replacingOccurrences(of: "<unk>", with: "") }.filter { $0.contains(where: \.isNumber) }
        guard knownNumbers.isEmpty || knownNumbers == replacement.filter({ $0.contains(where: \.isNumber) }) else { return nil }
        // When an unknown symbol adjoins a number, require a genuinely decoded
        // word after that same number. Dropping the unknown would imply certainty.
        if existing.contains(where: { $0.contains("<unk>") }) {
            guard existing.count == 1, knownNumbers.count == 1, replacement.count == 2,
                  replacement.first == knownNumbers.first, replacement[1].allSatisfy(\.isLetter) else { return nil }
        } else {
            // The alternate-language evidence was measured for spoken times.
            // Admit only an independently decoded clock expression in that case.
            let clock = replacement.joined(separator: " ")
            guard clock.range(of: #"^(?:um\s+)?(?:[01]?\d|2[0-3])(?::[0-5]\d)?\s+uhr$"#,
                              options: .regularExpression) != nil else { return nil }
        }
        let endMarks = original.last!.word.reversed().prefix { ".,!?;:".contains($0) }.reversed()
        var repaired = first
        for index in repaired.indices {
            var word = repaired[index].word.trimmingCharacters(in: stops)
            if index == 0, original[0].word.first?.isLowercase == true,
               ["um", "am", "at", "in"].contains(word.lowercased()) { word = word.lowercased() }
            if index == repaired.count - 1 { word += String(endMarks) }
            repaired[index] = TimedSpeechWord(word: word, startTime: first[index].startTime, endTime: first[index].endTime)
        }
        return repaired
    }

    /// The same one to four words three times in a row, ignoring case and punctuation.
    static func hasDegenerateRepetition(_ words: [String]) -> Bool {
        let tokens = words.map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty }
        for length in 1...4 where tokens.count >= length * 3 {
            for start in 0...(tokens.count - length * 3) {
                let first = tokens[start..<start + length]
                if first.elementsEqual(tokens[start + length..<start + 2 * length]),
                   first.elementsEqual(tokens[start + 2 * length..<start + 3 * length]) { return true }
            }
        }
        return false
    }

    static func uncoveredSpeechRanges(samples: [Float], words: [TimedSpeechWord],
                                      sampleRate: Double = 16_000) -> [Range<Double>] {
        guard sampleRate.isFinite, sampleRate > 0, !samples.isEmpty,
              samples.count <= 240_000, samples.allSatisfy(\.isFinite) else { return [] }
        let duration = Double(samples.count) / sampleRate
        guard words.allSatisfy({
            $0.startTime.isFinite && $0.endTime.isFinite &&
            $0.startTime >= 0 && $0.endTime >= $0.startTime && $0.endTime <= duration
        }) else { return [] }
        let frameSize = max(1, Int(sampleRate * 0.02))
        var energy: [Double] = []
        for offset in stride(from: 0, to: samples.count, by: frameSize) {
            let end = min(samples.count, offset + frameSize)
            let sum = samples[offset..<end].reduce(0.0) { $0 + Double($1) * Double($1) }
            energy.append(sqrt(sum / Double(end - offset)))
        }
        let orderedEnergy = energy.sorted()
        let threshold = max(0.006, orderedEnergy[min(orderedEnergy.count - 1, orderedEnergy.count * 3 / 4)] * 0.12)
        var gaps: [Range<Double>] = []
        var through = 0.0
        for word in words.sorted(by: { $0.startTime < $1.startTime }) {
            if word.startTime - through >= 0.65 { gaps.append(through..<word.startTime) }
            through = max(through, word.endTime)
        }
        if duration - through >= 0.65 { gaps.append(through..<duration) }
        return Array(gaps.filter { gap in
            var audible = 0.0
            for index in energy.indices where energy[index] > threshold {
                let start = Double(index * frameSize) / sampleRate
                let end = min(duration, Double((index + 1) * frameSize) / sampleRate)
                audible += max(0, min(end, gap.upperBound) - max(start, gap.lowerBound))
            }
            return audible >= 0.2 - 0.000_001
        }.prefix(4))
    }
}
