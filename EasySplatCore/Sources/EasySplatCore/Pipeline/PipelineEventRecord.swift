import Foundation

public struct PipelineEventRecord: Sendable {
    public let event: PipelineEvent
    public let timestamp: Date?

    static let timestampKey = "timestamp"

    private static let timestampLock = NSLock()
    private nonisolated(unsafe) static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
    private nonisolated(unsafe) static let wholeFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private struct DecodedRecord: Decodable {
        let event: PipelineEvent
        let timestamp: Date?

        private struct AnyKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        init(from decoder: Decoder) throws {
            event = try PipelineEvent(from: decoder)
            if let root = try? decoder.container(keyedBy: AnyKey.self),
               root.allKeys.count == 1,
               let key = root.allKeys.first,
               let payload = try? root.nestedContainer(keyedBy: AnyKey.self, forKey: key),
               let tsKey = AnyKey(stringValue: PipelineEventRecord.timestampKey),
               let text = try? payload.decodeIfPresent(String.self, forKey: tsKey) {
                timestamp = PipelineEventRecord.parseTimestamp(text)
            } else {
                timestamp = nil
            }
        }
    }

    public static func decode(line: Data) throws -> PipelineEventRecord {
        let decoded = try JSONDecoder().decode(DecodedRecord.self, from: line)
        return PipelineEventRecord(event: decoded.event, timestamp: decoded.timestamp)
    }

    public static func decodeLines(_ data: Data) -> [PipelineEventRecord] {
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { slice in
            guard let decoded = try? decoder.decode(DecodedRecord.self, from: Data(slice)) else { return nil }
            return PipelineEventRecord(event: decoded.event, timestamp: decoded.timestamp)
        }
    }

    static func formatTimestamp(_ date: Date) -> String {
        timestampLock.lock()
        defer { timestampLock.unlock() }
        return fractionalFormatter.string(from: date)
    }

    static func parseTimestamp(_ text: String) -> Date? {
        timestampLock.lock()
        defer { timestampLock.unlock() }
        return fractionalFormatter.date(from: text) ?? wholeFormatter.date(from: text)
    }

    static func stamping(_ encoded: Data, at date: Date) -> Data {
        let insertion: Int? = encoded.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.count >= 4, bytes[0] == UInt8(ascii: "{"), bytes[1] == UInt8(ascii: "\"") else {
                return nil
            }
            var index = 2
            while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                guard bytes[index] != UInt8(ascii: "\\") else { return nil }
                index += 1
            }
            guard index + 2 < bytes.count, bytes[index + 1] == UInt8(ascii: ":"), bytes[index + 2] == UInt8(ascii: "{") else {
                return nil
            }
            return index + 3
        }
        guard let insertion else { return encoded }
        let split = encoded.index(encoded.startIndex, offsetBy: insertion)
        let isEmptyPayload = split < encoded.endIndex && encoded[split] == UInt8(ascii: "}")
        var field = "\"\(timestampKey)\":\"\(formatTimestamp(date))\""
        if !isEmptyPayload { field += "," }
        var stamped = Data()
        stamped.reserveCapacity(encoded.count + field.utf8.count)
        stamped.append(encoded[..<split])
        stamped.append(contentsOf: field.utf8)
        stamped.append(encoded[split...])
        return stamped
    }
}
