import Foundation
import SwiftData
@testable import BentoZipCore

enum CoordinatorTestHelpers {
    static func makeTempDir(prefix: String = "CoordinatorTest") throws -> URL {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor
    static func makeInMemoryPreferencesManager() throws -> PreferencesManager {
        let schema = Schema([AppPreferences.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let manager = PreferencesManager()
        manager.configure(with: container.mainContext)
        return manager
    }
}

final class MockArchiveEngine: ArchiveEngine, @unchecked Sendable {
    var listResult: Result<[FileEntry], Error> = .success([])
    var listHandler: ((URL, String?) async throws -> [FileEntry])?
    var extractHandler: ((URL, [FileEntry]?, URL, String?, @Sendable (ArchiveProgress) -> Void) async throws -> Void)?
    var createHandler: (([URL], URL, CompressionSettings, @escaping @Sendable (ArchiveProgress) -> Void) async throws -> Void)?
    var addHandler: ((URL, [URL], String?, @Sendable (ArchiveProgress) -> Void) async throws -> Void)?
    var removeHandler: ((URL, [FileEntry], String?) async throws -> Void)?

    func listEntries(in archiveURL: URL, password: String?) async throws -> [FileEntry] {
        if let listHandler {
            return try await listHandler(archiveURL, password)
        }
        return try listResult.get()
    }

    func extract(
        archiveURL: URL,
        entries: [FileEntry]?,
        to destinationURL: URL,
        password: String?,
        onProgress: @escaping @Sendable (ArchiveProgress) -> Void
    ) async throws {
        if let extractHandler {
            try await extractHandler(archiveURL, entries, destinationURL, password, onProgress)
        }
    }

    func create(
        from sourceURLs: [URL],
        to archiveURL: URL,
        settings: CompressionSettings,
        onProgress: @escaping @Sendable (ArchiveProgress) -> Void
    ) async throws {
        if let createHandler {
            try await createHandler(sourceURLs, archiveURL, settings, onProgress)
        }
    }

    func removeEntries(from archiveURL: URL, entries: [FileEntry], password: String?) async throws {
        if let removeHandler {
            try await removeHandler(archiveURL, entries, password)
        }
    }

    func addEntries(
        to archiveURL: URL,
        from sourceURLs: [URL],
        password: String?,
        onProgress: @escaping @Sendable (ArchiveProgress) -> Void
    ) async throws {
        if let addHandler {
            try await addHandler(archiveURL, sourceURLs, password, onProgress)
        }
    }
}
