import Foundation

public struct LastOpenedRecord: Codable, Sendable, Equatable {
    public var openedAt: Date

    public init(openedAt: Date) {
        self.openedAt = openedAt
    }
}

public enum LastOpenedSidecar {
    private static let maximumBytes = 4 * 1_024

    public static func load(from url: URL) -> Date? {
        loadWithSettlement(from: url).date
    }

    // isSettled is false when the sidecar could not be read, as opposed to being absent or invalid
    public static func loadWithSettlement(from url: URL) -> (date: Date?, isSettled: Bool) {
        let parent = url.deletingLastPathComponent()
        do {
            try ProjectPaths(root: parent).validateRootDirectory()
        } catch {
            return (nil, error is ProjectPathError)
        }
        let data: Data
        do {
            data = try BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumBytes)
        } catch {
            return (nil, BoundedFileReader.isSettledReadFailure(error))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            guard let date = PipelineEventRecord.parseTimestamp(value) else { throw CocoaError(.fileReadCorruptFile) }
            return date
        }
        return ((try? decoder.decode(LastOpenedRecord.self, from: data))?.openedAt, true)
    }

    public static func save(_ moment: Date, to url: URL) throws {
        let encoder = JSONEncoder()
        // Clear Menu and the next open can fall in the same second.
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(PipelineEventRecord.formatTimestamp(date))
        }
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(LastOpenedRecord(openedAt: moment))
        let parent = url.deletingLastPathComponent()
        try ProjectPaths(root: parent).validateRootDirectory()
        try data.write(to: url, options: [.atomic])
    }
}
