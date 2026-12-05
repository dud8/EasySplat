import Foundation

public struct PipelineEventRecord: Sendable {
    public let event: PipelineEvent
    public let timestamp: Date?

    static let timestampKey = "timestamp"

    public static func decode(line: Data) throws -> PipelineEventRecord {
        let event = try JSONDecoder().decode(PipelineEvent.self, from: line)
        var timestamp: Date?
        if let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
           object.count == 1,
           let payload = object.values.first as? [String: Any],
           let text = payload[timestampKey] as? String {
            timestamp = parseTimestamp(text)
        }
        return PipelineEventRecord(event: event, timestamp: timestamp)
    }

    public static func decodeLines(_ data: Data) -> [PipelineEventRecord] {
        data.split(separator: 0x0A).compactMap { try? decode(line: Data($0)) }
    }

    static func formatTimestamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt))
    }

    static func parseTimestamp(_ text: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
            return date
        }
        return try? Date.ISO8601FormatStyle().parse(text)
    }

    static func stamping(_ encoded: Data, at date: Date) -> Data {
        let bytes = [UInt8](encoded)
        guard bytes.count >= 4, bytes[0] == UInt8(ascii: "{"), bytes[1] == UInt8(ascii: "\"") else {
            return encoded
        }
        var index = 2
        while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
            guard bytes[index] != UInt8(ascii: "\\") else { return encoded }
            index += 1
        }
        guard index + 2 < bytes.count, bytes[index + 1] == UInt8(ascii: ":"), bytes[index + 2] == UInt8(ascii: "{") else {
            return encoded
        }
        let insertion = index + 3
        let isEmptyPayload = insertion < bytes.count && bytes[insertion] == UInt8(ascii: "}")
        var field = "\"\(timestampKey)\":\"\(formatTimestamp(date))\""
        if !isEmptyPayload { field += "," }
        var stamped = bytes
        stamped.insert(contentsOf: Array(field.utf8), at: insertion)
        return Data(stamped)
    }
}
