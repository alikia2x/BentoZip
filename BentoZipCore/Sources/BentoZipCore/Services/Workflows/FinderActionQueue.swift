import Foundation

public enum FinderExtensionAction: String, Codable, Sendable {
    case compress
    case compressTo
    case extract
    case browse
}

public struct FinderActionRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let action: FinderExtensionAction
    public let paths: [String]
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        action: FinderExtensionAction,
        paths: [String],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.action = action
        self.paths = paths
        self.createdAt = createdAt
    }

    public var validFileURLs: [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        for path in paths where path.hasPrefix("/") {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL
            if seen.insert(standardized.path).inserted {
                urls.append(standardized)
            }
        }
        return urls
    }
}

public enum FinderActionQueueDefaults {
    public static let appGroupIdentifier = "group.com.alikia2x.bentozip"
    public static let notificationName = Notification.Name("com.alikia2x.bentozip.finderActionAvailable")
    public static let maxRequestAge: TimeInterval = 300
}

/// File-backed FIFO queue stored inside the shared App Group container for zero-prompt IPC
/// between `BentoZipFinderExtension` and the main `BentoZip` app.
public struct FinderActionQueue: Sendable {
    public let directoryURL: URL

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    public static func sharedQueueURL(fileManager: FileManager = .default) -> URL? {
        fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: FinderActionQueueDefaults.appGroupIdentifier
        )?.appendingPathComponent("Library/Application Support/BentoZip/PendingFinderActions", isDirectory: true)
    }

    public func enqueue(_ request: FinderActionRequest, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let millis = Int64((request.createdAt.timeIntervalSince1970 * 1000.0).rounded())
        let fileName = "\(String(format: "%016lld", millis))-\(request.id.uuidString).json"
        let targetURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
        let data = try JSONEncoder().encode(request)
        try data.write(to: targetURL, options: [.atomic])
    }

    public func drain(
        now: Date = Date(),
        maxAge: TimeInterval = FinderActionQueueDefaults.maxRequestAge,
        fileManager: FileManager = .default
    ) -> [FinderActionRequest] {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let sortedFiles = files
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var requests: [FinderActionRequest] = []
        let decoder = JSONDecoder()

        for fileURL in sortedFiles {
            defer { try? fileManager.removeItem(at: fileURL) }
            guard let data = try? Data(contentsOf: fileURL),
                  let request = try? decoder.decode(FinderActionRequest.self, from: data) else {
                continue
            }
            let age = now.timeIntervalSince(request.createdAt)
            guard age <= maxAge, !request.validFileURLs.isEmpty else {
                continue
            }
            requests.append(request)
        }

        return requests
    }
}
