import Foundation
import Testing
@testable import Keystorm

@Suite("Removing local models")
struct ModelRemovalTests {
    private func makeModelDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Keystorm-ModelRemoval-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("Remove deletes only that model's folder")
    func removeDeletesOnlyThatModel() async throws {
        let models = try makeModelDirectory()
        defer { try? FileManager.default.removeItem(at: models) }
        let speech = models.appendingPathComponent(ModelCatalog.primarySpeech.id, isDirectory: true)
        let text = models.appendingPathComponent(ModelCatalog.primaryText.id, isDirectory: true)
        for folder in [speech, text] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("weights".utf8).write(to: folder.appendingPathComponent("weight.bin"))
        }
        let inference = LocalInference(modelDirectory: models)
        try await inference.uninstall(ModelCatalog.primarySpeech)
        #expect(!FileManager.default.fileExists(atPath: speech.path))
        #expect(FileManager.default.fileExists(atPath: text.appendingPathComponent("weight.bin").path))
        #expect(await !inference.isInstalled(ModelCatalog.primarySpeech))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: models.path)
        #expect(!leftovers.contains { $0.hasPrefix(".removing-") })
        // Removing a model that is not there is harmless.
        try await inference.uninstall(ModelCatalog.primarySpeech)
    }

    @Test("Startup cleanup removes interrupted downloads and keeps installed models")
    func startupCleanupRemovesStaging() async throws {
        let models = try makeModelDirectory()
        defer { try? FileManager.default.removeItem(at: models) }
        let names = [".partial-parakeet-ultra-\(UUID())", ".replaced-qwen35-4b-4bit-\(UUID())",
                     ".removing-parakeet-v2-\(UUID())", ModelCatalog.primarySpeech.id, ".keystorm-text-prefix"]
        for name in names {
            try FileManager.default.createDirectory(at: models.appendingPathComponent(name, isDirectory: true),
                                                    withIntermediateDirectories: true)
        }
        await LocalInference(modelDirectory: models).removeAbandonedStaging()
        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: models.path))
        #expect(remaining == [ModelCatalog.primarySpeech.id, ".keystorm-text-prefix"])
    }
}
