import CryptoKit
import Darwin
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN

/// One fixed-system-prefix snapshot for the currently loaded Qwen3.5 text model.
/// All attention, convolution and recurrent cache entries are copied for each job.
/// Dictated text and generated continuations never enter the retained snapshot.
final class LocalTextPrefixCache: @unchecked Sendable {
    static let maximumPrefixTokens = 1_024
    static let maximumRetainedBytes: UInt64 = 128 * 1_024 * 1_024
    private static let minimumPrefixTokens = 32

    struct Prepared {
        let input: LMInput
        let model: any LanguageModel
    }

    private struct Snapshot {
        let model: any LanguageModel
        let tokens: [Int]
        let caches: [KVCache]
        let bytes: UInt64
    }

    /// Where built prefixes are kept between workers, and what makes one valid. Building the Clean prefix costs
    /// about 730 ms on every text-model load; reading it back about 80 MB from disk.
    struct Persistence: Sendable {
        static let formatVersion = "keystorm-text-prefix-v2"
        /// A Clean and an Email prefix, about 80 MB each.
        static let maximumFiles = 2
        /// Keep recent installed, QA, and development builds independent while bounding obsolete builds.
        static let maximumIdentities = 6
        let directory: URL
        /// Changes whenever a stored cache could mean something else: model, revision, app binary, format.
        let identity: String

        static func root(in modelDirectory: URL) -> URL {
            modelDirectory.appendingPathComponent(".keystorm-text-prefix", isDirectory: true)
        }

        var identityDirectory: URL {
            let digest = SHA256.hash(data: Data((Self.formatVersion + "|" + identity).utf8))
            let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            return directory.appendingPathComponent("identity-\(name)", isDirectory: true)
        }

        func url(for tokens: [Int]) -> URL {
            var hasher = SHA256()
            tokens.withUnsafeBufferPointer { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
            let name = hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
            return identityDirectory.appendingPathComponent("prefix-\(name).safetensors")
        }

        func stagingURL() -> URL {
            identityDirectory.appendingPathComponent(".partial-\(UUID().uuidString).safetensors")
        }
    }

    private let lock = NSLock()
    private let persistence: Persistence?

    init(persistence: Persistence? = nil) {
        self.persistence = persistence
    }
    private var snapshot: Snapshot?
    private var baseTokensByMode: [DictationOutputMode: [Int]] = [:]
    private var builds: UInt64 = 0
    private var diskRestores: UInt64 = 0
    private var hits: UInt64 = 0
    private var reusedTokens: UInt64 = 0
    private var buildMicroseconds: UInt64 = 0
    private var preparationAttempts: UInt64 = 0
    private var preparationFailures: UInt64 = 0
    private var modelKind: UInt64 = 0
    private var candidateTokens: UInt64 = 0
    private var candidateBytes: UInt64 = 0
    private var lastBypass: Bypass = .none
    private enum Bypass: UInt64 {
        case none, unsupportedModel, unsupportedInput, shortPrefix, shortSuffix
        case noMemoryHeadroom, extraModelState, oversizedSnapshot
    }

    static func commonPrefixCount(systemTokens: [Int], inputTokens: [Int]) -> Int {
        var count = 0
        for (fixed, actual) in zip(systemTokens, inputTokens).prefix(maximumPrefixTokens) {
            guard fixed == actual else { break }
            count += 1
        }
        return count
    }

    static func commonBaseSystemTokens(for mode: DictationOutputMode, tokenize: (String) throws -> [Int]) throws -> [Int] {
        let base = try tokenize(DictationTransformPolicy.systemPrompt(for: mode))
        let context = DictationContextSnapshot(profile: .general, availability: .application)
        let contextual = try tokenize(DictationTransformPolicy.systemPrompt(for: mode, context: context))
        return Array(base.prefix(commonPrefixCount(systemTokens: base, inputTokens: contextual)))
    }

    /// Supports only the pinned text-only Qwen models. Their ordinary forward pass puts
    /// every state component in KVCache/MambaCache and returns no separate LMOutput.State.
    func prepare(_ input: LMInput, mode: DictationOutputMode, system: String, model: any LanguageModel,
                 maximumBytes: UInt64 = maximumRetainedBytes, tokenize: (String) throws -> [Int]) throws -> Prepared? {
        lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()
        preparationAttempts += 1
        modelKind = model is Qwen35Model ? 1 : (model is Qwen35TextModel ? 2 : 0)
        candidateTokens = 0
        candidateBytes = 0
        lastBypass = .none
        guard modelKind != 0 else { lastBypass = .unsupportedModel; return nil }
        guard input.text.tokens.ndim == 1, input.text.mask == nil,
              input.image == nil, input.video == nil, input.audio == nil else {
            lastBypass = .unsupportedInput
            return nil
        }
        // Only Clean and Email persist. The split for either mode is common to the unchanged system prompt
        // and its contextual form, which appends the same paragraph before any profile-specific instruction.
        let persistence = mode.preservesLexicalSequence ? self.persistence : nil
        let systemTokens: [Int]
        if mode.preservesLexicalSequence {
            if let cached = baseTokensByMode[mode] {
                systemTokens = cached
            } else {
                systemTokens = try Self.commonBaseSystemTokens(for: mode, tokenize: tokenize)
                baseTokensByMode[mode] = systemTokens
            }
        } else {
            systemTokens = try tokenize(system)
        }
        let allTokens = input.text.tokens.asArray(Int32.self).map(Int.init)
        let count = Self.commonPrefixCount(systemTokens: systemTokens, inputTokens: allTokens)
        candidateTokens = UInt64(count)
        guard count >= Self.minimumPrefixTokens,
              !mode.preservesLexicalSequence || count == systemTokens.count else { lastBypass = .shortPrefix; return nil }
        // A single-token suffix enters Qwen's compiled decodeStep instead of its general
        // prefill path. Preserve full prefill there: split and unsplit logits differ beyond
        // our equivalence bound, even when the sampled continuation happens to match.
        guard allTokens.count - count >= 2 else { lastBypass = .shortSuffix; return nil }
        guard maximumBytes > 0 else {
            snapshot = nil
            lastBypass = .noMemoryHeadroom
            return nil
        }
        let prefix = Array(allTokens.prefix(count))
        let retained: Snapshot
        if let cached = snapshot, cached.model === model, cached.tokens == prefix,
           cached.bytes <= maximumBytes {
            retained = cached
            candidateBytes = cached.bytes
            hits += 1
            reusedTokens += UInt64(count)
        } else {
            snapshot = nil
            let started = ContinuousClock.now
            let caches: [KVCache]
            let restored: Bool
            if let persistence, let stored = Self.restore(prefix, from: persistence,
                                                          matching: { try model.newCache(parameters: nil) }) {
                caches = stored
                restored = true
            } else {
                try Task.checkCancellation()
                caches = try model.newCache(parameters: nil)
                let prepared = try model.prepare(LMInput(tokens: MLXArray(prefix)),
                    cache: caches, state: nil, prefill: .init())
                let state: LMOutput.State?
                switch prepared {
                case .tokens(let remaining):
                    state = model(remaining[text: .newAxis], cache: caches, state: nil).state
                case .logits(let output):
                    state = output.state
                }
                // Fail closed if a future model needs extra state that this snapshot cannot copy.
                guard state == nil else { lastBypass = .extraModelState; return nil }
                eval(caches)
                restored = false
            }
            try Task.checkCancellation()
            let bytes = caches.flatMap { $0.innerState() }.reduce(UInt64(0)) { $0 + UInt64($1.nbytes) }
            candidateBytes = bytes
            guard bytes <= min(maximumBytes, Self.maximumRetainedBytes) else {
                lastBypass = .oversizedSnapshot
                return nil
            }
            retained = Snapshot(model: model, tokens: prefix, caches: caches, bytes: bytes)
            snapshot = retained
            if restored { diskRestores += 1 } else { builds += 1 }
            if !restored, let persistence { Self.persist(caches, tokens: prefix, to: persistence) }
            let elapsed = started.duration(to: .now).components
            buildMicroseconds += UInt64(max(0, elapsed.seconds)) * 1_000_000
                + UInt64(max(0, elapsed.attoseconds)) / 1_000_000_000_000
        }
        return Prepared(input: LMInput(tokens: input.text.tokens[count...]),
            model: PrefixContinuationModel(base: model, prefix: retained.caches))
    }

    // The digest is stored with the inode so both the data and its checksum are published by one rename.
    private static let digestAttribute = "dev.mitternacht.keystorm.prefix-sha256"
    private static let digestLength = 64

    /// A stored prefix only when everything about it still matches; anything else is deleted and rebuilt.
    static func restore(_ tokens: [Int], from persistence: Persistence,
                        matching freshCaches: () throws -> [KVCache]) -> [KVCache]? {
        let url = persistence.url(for: tokens)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var digest = Data(count: digestLength)
            let received = digest.withUnsafeMutableBytes {
                fgetxattr(file.fileDescriptor, digestAttribute, $0.baseAddress, $0.count, 0, 0)
            }
            // Allow room for the safetensors header as well as the bounded retained tensors.
            guard received == digestLength, try file.seekToEnd() <= maximumRetainedBytes + 1_048_576 else {
                throw KeystormError.message("The stored prompt prefix has invalid integrity metadata.")
            }
            try file.seek(toOffset: 0)
            guard digest == Data(try LocalInference.sha256(file).utf8) else {
                throw KeystormError.message("The stored prompt prefix has changed on disk.")
            }
            let (caches, metadata) = try MLX.withError { try loadPromptCache(url: url) }
            let fresh = try freshCaches()
            guard metadata["keystorm.identity"] == persistence.identity,
                  metadata["keystorm.tokens"] == String(tokens.count),
                  fresh.count == caches.count,
                  zip(fresh, caches).allSatisfy({ ObjectIdentifier(type(of: $0)) == ObjectIdentifier(type(of: $1)) }) else {
                throw KeystormError.message("The stored prompt prefix does not match the model and tokens.")
            }
            let now = Date()
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: persistence.identityDirectory.path)
            return caches
        } catch is CancellationError {
            return nil
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    /// Best effort: a failed write only means the next worker builds the prefix again.
    static func persist(_ caches: [KVCache], tokens: [Int], to persistence: Persistence) {
        let manager = FileManager.default
        let url = persistence.url(for: tokens)
        let partial = persistence.stagingURL()
        defer { try? manager.removeItem(at: partial) }
        do {
            try manager.createDirectory(at: persistence.identityDirectory, withIntermediateDirectories: true)
            removeAbandonedStagingFiles(in: persistence.identityDirectory)
            try savePromptCache(url: partial, cache: caches, metadata: [
                "keystorm.identity": persistence.identity, "keystorm.tokens": String(tokens.count)])
            let file = try FileHandle(forUpdating: partial)
            defer { try? file.close() }
            let digest = Data(try LocalInference.sha256(file).utf8)
            let written = digest.withUnsafeBytes {
                fsetxattr(file.fileDescriptor, digestAttribute, $0.baseAddress, $0.count, 0, 0)
            }
            guard written == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try file.synchronize()
            guard Darwin.rename(partial.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            return
        }
        prune(at: persistence.identityDirectory, keeping: Persistence.maximumFiles, except: url) {
            $0.lastPathComponent.hasPrefix("prefix-") && $0.deletingPathExtension().pathExtension.isEmpty &&
            $0.pathExtension == "safetensors"
        }
        prune(at: persistence.directory, keeping: Persistence.maximumIdentities, except: persistence.identityDirectory) {
            $0.lastPathComponent.hasPrefix("identity-") && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    private static func removeAbandonedStagingFiles(in directory: URL) {
        let manager = FileManager.default
        let cutoff = Date(timeIntervalSinceNow: -3_600)
        let files = (try? manager.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.lastPathComponent.hasPrefix(".partial-") && file.pathExtension == "safetensors" {
            if let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified < cutoff {
                try? manager.removeItem(at: file)
            }
        }
    }

    private static func prune(at directory: URL, keeping limit: Int, except current: URL, where belongs: (URL) -> Bool) {
        let manager = FileManager.default
        let stored = ((try? manager.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).filter(belongs)
        let older = stored.filter { $0.lastPathComponent != current.lastPathComponent }.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (old, _) in older.dropFirst(limit - 1) { try? manager.removeItem(at: old) }
    }

    func recordPreparationFailure() {
        lock.lock()
        preparationFailures += 1
        lock.unlock()
    }

    func clear() {
        lock.lock()
        snapshot = nil
        baseTokensByMode.removeAll()
        lock.unlock()
    }

    func statistics() -> [String: UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return ["textModelPrefixBuilds": builds, "textModelPrefixHits": hits,
                "textModelPrefixDiskRestores": diskRestores,
                "textModelPrefixReusedTokens": reusedTokens,
                "textModelPrefixBuildMicroseconds": buildMicroseconds,
                "textModelPrefixRetainedBytes": snapshot?.bytes ?? 0,
                "textModelPrefixPreparationAttempts": preparationAttempts,
                "textModelPrefixPreparationFailures": preparationFailures,
                "textModelPrefixModelKind": modelKind,
                "textModelPrefixCandidateTokens": candidateTokens,
                "textModelPrefixCandidateBytes": candidateBytes,
                "textModelPrefixLastBypassReason": lastBypass.rawValue]
    }
}

/// Supplies isolated populated caches to the existing guided loop without forking that loop.
/// It receives only the uncached suffix; KVCacheStorage infers the preceding token count
/// from the seeded cache offsets. Keystorm uses grammar-masked argmax and passes no
/// logits processor. A processor that depends on prompt history would need the complete
/// original prompt, since this adapter gives the guided loop only its suffix.
private final class PrefixContinuationModel: Module, LanguageModel {
    private let base: any LanguageModel
    private let prefix: [KVCache]

    init(base: any LanguageModel, prefix: [KVCache]) {
        self.base = base
        self.prefix = prefix
    }

    func newCache(parameters: GenerateParameters?) throws -> [KVCache] {
        guard parameters?.maxKVSize == nil, parameters?.kvCache == nil,
              parameters?.kvBits == nil, parameters?.kvScheme == nil else {
            throw KeystormError.message("This generation cache configuration cannot reuse the prepared prefix.")
        }
        return prefix.map { $0.copy() }
    }

    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?,
                 prefill: PrefillParameters) throws -> PrepareResult {
        try base.prepare(input, cache: cache, state: state, prefill: prefill)
    }

    func callAsFunction(_ input: LMInput.Text, cache: [KVCache]?, state: LMOutput.State?) -> LMOutput {
        base(input, cache: cache, state: state)
    }

    func nextTokenLogits(_ input: LMInput.Text, cache: [KVCache]?, state: LMOutput.State?) -> LMOutput {
        base.nextTokenLogits(input, cache: cache, state: state)
    }
}
