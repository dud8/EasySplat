import Foundation

enum TextTails {
    static func tailLines(_ text: String, limit: Int, byteLimit: Int = 64 * 1024) -> String {
        guard limit > 0, byteLimit > 0 else { return "" }
        let utf8 = text.utf8
        var slices: [Range<String.UTF8View.Index>] = []
        slices.reserveCapacity(min(limit, 256))
        var lineEnd = utf8.endIndex
        var cursor = utf8.endIndex
        var exceededLimit = false

        while cursor > utf8.startIndex {
            utf8.formIndex(before: &cursor)
            let byte = utf8[cursor]
            if byte == 0x0A || byte == 0x0D {
                let lineStart = utf8.index(after: cursor)
                slices.append(lineStart..<lineEnd)
                if byte == 0x0A, cursor > utf8.startIndex {
                    let prev = utf8.index(before: cursor)
                    if utf8[prev] == 0x0D {
                        cursor = prev
                    }
                }
                lineEnd = cursor
                if slices.count == limit {
                    exceededLimit = true
                    break
                }
            }
        }

        let tailed: String
        if exceededLimit {
            var bytes: [UInt8] = []
            var totalBytes = slices.count - 1
            for slice in slices {
                totalBytes += utf8.distance(from: slice.lowerBound, to: slice.upperBound)
            }
            bytes.reserveCapacity(totalBytes)
            for (offset, slice) in slices.reversed().enumerated() {
                if offset > 0 { bytes.append(0x0A) }
                bytes.append(contentsOf: utf8[slice])
            }
            tailed = String(decoding: bytes, as: UTF8.self)
        } else {
            tailed = text
        }
        return TextByteLimiter.validUTF8Suffix(tailed, byteLimit: byteLimit)
    }
}

enum TextByteLimiter {
    static func validUTF8Suffix(_ text: String, byteLimit: Int) -> String {
        guard byteLimit > 0 else { return "" }
        let utf8 = text.utf8
        guard utf8.count > byteLimit else { return text }

        var start = utf8.index(utf8.endIndex, offsetBy: -byteLimit)
        while start < utf8.endIndex, (utf8[start] & 0xC0) == 0x80 {
            utf8.formIndex(after: &start)
        }
        return String(decoding: utf8[start...], as: UTF8.self)
    }
}
