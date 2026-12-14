import Darwin
import Foundation

public enum ColmapModelReader {
    public enum ReadError: Swift.Error, LocalizedError, Equatable {
        case missingModelFile(String)
        case fileTooLarge(String)
        case malformedText(file: String, line: Int)
        case malformedBinary(String)
        case unsupportedCameraModel(String)
        case unknownBinaryCameraModel(Int)
        case invalidImagePath(String)
        case duplicateImagePath(String)

        public var errorDescription: String? {
            switch self {
            case .missingModelFile(let name):
                return "The COLMAP model is missing \(name)."
            case .fileTooLarge(let name):
                return "The COLMAP model file \(name) is larger than EasySplat can import."
            case .malformedText(let file, let line):
                return "The COLMAP model file \(file) is malformed at line \(line)."
            case .malformedBinary(let name):
                return "The COLMAP model file \(name) is not a valid binary model."
            case .unsupportedCameraModel(let model):
                return "This dataset uses the camera model \(model), which EasySplat can't read. Re-export with a perspective (pinhole) or fisheye camera."
            case .unknownBinaryCameraModel(let id):
                return "The COLMAP model uses an unknown camera model ID \(id)."
            case .invalidImagePath(let path):
                return "The COLMAP model contains an unsafe image path: \(path)."
            case .duplicateImagePath(let path):
                return "The COLMAP model lists a colliding image path: \(path)."
            }
        }
    }

    static let cameraModels: [(id: Int, name: String, parameterCount: Int)] = [
        (0, "SIMPLE_PINHOLE", 3),
        (1, "PINHOLE", 4),
        (2, "SIMPLE_RADIAL", 4),
        (3, "RADIAL", 5),
        (4, "OPENCV", 8),
        (5, "OPENCV_FISHEYE", 8),
        (6, "FULL_OPENCV", 12),
        (7, "FOV", 5),
        (8, "SIMPLE_RADIAL_FISHEYE", 4),
        (9, "RADIAL_FISHEYE", 5),
        (10, "THIN_PRISM_FISHEYE", 12),
    ]

    static let maximumFileBytes = 2 << 30

    // colmap uses UInt64.max for -1 points and Swift crashes on overflow if not mapped first
    private static let invalidPoint3DID = UInt64.max

    public enum Format: String, Sendable, Equatable {
        case binary
        case text
    }

    package static func modelFormat(has: (String) throws -> Bool) rethrows -> Format? {
        if try has("cameras.bin") && has("images.bin") { return .binary }
        if try has("cameras.txt") && has("images.txt") { return .text }
        return nil
    }

    public static func read(modelDirectory: URL) throws -> (model: ColmapTextModel, format: Format) {
        let format = modelFormat { name in
            FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent(name).path)
        }
        if format == .binary {
            return (try readBinary(modelDirectory: modelDirectory), .binary)
        }
        return (try readText(modelDirectory: modelDirectory), .text)
    }

    package static func readImageNames(modelDirectory: URL) throws -> [String] {
        let format = modelFormat { name in
            FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent(name).path)
        }
        if format == .binary {
            return try readBinaryImageNames(from: modelDirectory.appendingPathComponent("images.bin"))
        }
        return try readTextImageNames(modelDirectory: modelDirectory)
    }

    private static func readTextImageNames(modelDirectory: URL) throws -> [String] {
        var names: [String] = []
        var seenImagePaths = Set<String>()
        var expectingObservations = false
        try readLines(of: "images.txt", in: modelDirectory) { number, line in
            if expectingObservations, isObservationsLine(line) {
                expectingObservations = false
                return
            }
            let image = try parsePoseLine(line, line: number)
            names.append(try canonicalImagePath(image.name, seen: &seenImagePaths))
            expectingObservations = true
        }
        return names
    }

    private static func readBinaryImageNames(from url: URL) throws -> [String] {
        let name = "images.bin"
        let fd = try openRegularModelFile(at: url, name: name)
        defer { Darwin.close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
            throw ReadError.malformedBinary(name)
        }
        let fileSize = Int64(status.st_size)
        guard fileSize >= 0, fileSize <= Int64(maximumFileBytes) else {
            throw ReadError.fileTooLarge(name)
        }

        var cursor = BinaryFileCursor(fd: fd, fileSize: fileSize, name: name)
        let imageCount = try cursor.readCount(minimumElementBytes: 4 + 7 * 8 + 4 + 1 + 8)
        var names: [String] = []
        names.reserveCapacity(min(imageCount, 4_096))
        var seenImagePaths = Set<String>()
        for _ in 0..<imageCount {
            // image_id (4) + qw, qx, qy, qz, tx, ty, tz (56) + camera_id (4)
            try cursor.skip(4 + 7 * 8 + 4)
            let rawName = try cursor.readNullTerminatedString()
            names.append(try canonicalImagePath(rawName, seen: &seenImagePaths))
            let observationCount = try cursor.readCount(minimumElementBytes: 8 + 8 + 8)
            try cursor.skip(UInt64(observationCount) * 24)
        }
        try cursor.requireEnd()
        return names
    }

    static func readText(modelDirectory: URL) throws -> ColmapTextModel {
        var cameras: [ColmapTextCamera] = []
        try readLines(of: "cameras.txt", in: modelDirectory) { number, line in
            var tokens = line.split(whereSeparator: \.isWhitespace)[...]
            guard tokens.count >= 5,
                  let id = Int(tokens.popFirst()!),
                  let model = tokens.popFirst().map(String.init),
                  let width = Int(tokens.popFirst()!), width > 0,
                  let height = Int(tokens.popFirst()!), height > 0 else {
                throw ReadError.malformedText(file: "cameras.txt", line: number)
            }
            guard let expected = cameraModels.first(where: { $0.name == model }) else {
                throw ReadError.unsupportedCameraModel(model)
            }
            let parameters = tokens.compactMap { Double($0) }
            guard parameters.count == tokens.count, parameters.count == expected.parameterCount else {
                throw ReadError.malformedText(file: "cameras.txt", line: number)
            }
            cameras.append(
                ColmapTextCamera(id: id, model: model, width: width, height: height, parameters: parameters)
            )
        }

        var images: [ColmapTextImage] = []
        var seenImagePaths = Set<String>()
        var expectingObservations = false
        try readLines(of: "images.txt", in: modelDirectory) { number, line in
            // A pose can have an empty observation line.
            if expectingObservations, let observations = parseObservationsLine(line) {
                images[images.count - 1].observations = observations
                expectingObservations = false
                return
            }
            let image = try parsePoseLine(line, line: number)
            images.append(
                ColmapTextImage(
                    id: image.id,
                    pose: image.pose,
                    cameraID: image.cameraID,
                    name: try canonicalImagePath(image.name, seen: &seenImagePaths),
                    observations: []
                )
            )
            expectingObservations = true
        }

        var points: [ColmapTextPoint3D] = []
        try readLines(of: "points3D.txt", in: modelDirectory, required: false) { number, line in
            var tokens = line.split(whereSeparator: \.isWhitespace)[...]
            guard tokens.count >= 8, (tokens.count - 8).isMultiple(of: 2),
                  let id = Int(tokens.popFirst()!),
                  let x = Double(tokens.popFirst()!),
                  let y = Double(tokens.popFirst()!),
                  let z = Double(tokens.popFirst()!),
                  let red = Int(tokens.popFirst()!),
                  let green = Int(tokens.popFirst()!),
                  let blue = Int(tokens.popFirst()!),
                  let error = Double(tokens.popFirst()!) else {
                throw ReadError.malformedText(file: "points3D.txt", line: number)
            }
            var track: [ColmapTextTrackElement] = []
            while !tokens.isEmpty {
                guard let imageID = Int(tokens.popFirst()!),
                      let pointIndex = Int(tokens.popFirst()!) else {
                    throw ReadError.malformedText(file: "points3D.txt", line: number)
                }
                track.append(ColmapTextTrackElement(imageID: imageID, point2DIndex: pointIndex))
            }
            points.append(
                ColmapTextPoint3D(
                    id: id, x: x, y: y, z: z,
                    red: red, green: green, blue: blue,
                    error: error, track: track
                )
            )
        }

        return ColmapTextModel(cameras: cameras, images: images, points: points)
    }

    private struct ParsedPose {
        let id: Int
        let pose: DatasetPoseConvention.ColmapPose
        let cameraID: Int
        let name: String
    }

    private static func parsePoseLine(_ line: String, line number: Int) throws -> ParsedPose {
        guard let (tokens, name) = poseFieldsAndName(line),
              let id = Int(tokens[0]),
              let qw = Double(tokens[1]),
              let qx = Double(tokens[2]),
              let qy = Double(tokens[3]),
              let qz = Double(tokens[4]),
              let tx = Double(tokens[5]),
              let ty = Double(tokens[6]),
              let tz = Double(tokens[7]),
              let cameraID = Int(tokens[8]) else {
            throw ReadError.malformedText(file: "images.txt", line: number)
        }
        guard !name.isEmpty else {
            throw ReadError.malformedText(file: "images.txt", line: number)
        }
        return ParsedPose(
            id: id,
            pose: DatasetPoseConvention.ColmapPose(qw: qw, qx: qx, qy: qy, qz: qz, tx: tx, ty: ty, tz: tz),
            cameraID: cameraID,
            name: String(name)
        )
    }

    private static func poseFieldsAndName(
        _ line: String
    ) -> (fields: [Substring], name: Substring)? {
        var fields: [Substring] = []
        fields.reserveCapacity(9)
        var cursor = line.startIndex

        for _ in 0..<9 {
            while cursor < line.endIndex, line[cursor].isWhitespace {
                cursor = line.index(after: cursor)
            }
            guard cursor < line.endIndex else { return nil }
            let start = cursor
            while cursor < line.endIndex, !line[cursor].isWhitespace {
                cursor = line.index(after: cursor)
            }
            fields.append(line[start..<cursor])
        }
        while cursor < line.endIndex, line[cursor].isWhitespace {
            cursor = line.index(after: cursor)
        }
        guard cursor < line.endIndex else { return nil }
        return (fields, line[cursor...])
    }

    private static func isObservationsLine(_ line: String) -> Bool {
        let tokens = line.split(whereSeparator: \.isWhitespace)
        guard tokens.count.isMultiple(of: 3), !tokens.isEmpty else { return false }
        var cursor = 0
        while cursor < tokens.count {
            guard Double(tokens[cursor]) != nil,
                  Double(tokens[cursor + 1]) != nil,
                  Int(tokens[cursor + 2]) != nil else {
                return false
            }
            cursor += 3
        }
        return true
    }

    private static func parseObservationsLine(_ line: String) -> [ColmapTextObservation]? {
        let tokens = line.split(whereSeparator: \.isWhitespace)
        guard tokens.count.isMultiple(of: 3), !tokens.isEmpty else { return nil }
        var observations: [ColmapTextObservation] = []
        observations.reserveCapacity(tokens.count / 3)
        var cursor = 0
        while cursor < tokens.count {
            guard let x = Double(tokens[cursor]),
                  let y = Double(tokens[cursor + 1]),
                  let pointID = Int(tokens[cursor + 2]) else {
                return nil
            }
            observations.append(ColmapTextObservation(x: x, y: y, point3DID: pointID))
            cursor += 3
        }
        return observations
    }

    private static func readLines(
        of name: String,
        in directory: URL,
        required: Bool = true,
        consume: (Int, String) throws -> Void
    ) throws {
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            if required { throw ReadError.missingModelFile(name) }
            return
        }
        let reader = try BoundedUTF8LineReader(at: url, maximumBytes: maximumFileBytes)
        while let record = try reader.next(checkCancellation: { try Task.checkCancellation() }) {
            var line = record.text
            if record.number == 1, line.first == "\u{FEFF}" { line.removeFirst() }
            guard let first = line.first(where: { !$0.isWhitespace }), first != "#" else { continue }
            try consume(record.number, line)
        }
    }

    static func readBinary(modelDirectory: URL) throws -> ColmapTextModel {
        let camerasData = try boundedContents(
            of: modelDirectory.appendingPathComponent("cameras.bin"), name: "cameras.bin"
        )
        let imagesData = try boundedContents(
            of: modelDirectory.appendingPathComponent("images.bin"), name: "images.bin"
        )
        let pointsURL = modelDirectory.appendingPathComponent("points3D.bin")
        let pointsData: Data
        do {
            pointsData = try boundedContents(of: pointsURL, name: "points3D.bin")
        } catch ReadError.missingModelFile {
            pointsData = Data()
        }

        var cameras: [ColmapTextCamera] = []
        var reader = BinaryReader(data: camerasData, name: "cameras.bin")
        let cameraCount = try reader.readCount(minimumElementBytes: 4 + 4 + 8 + 8)
        for _ in 0..<cameraCount {
            let id = try reader.readUInt32()
            let modelID = try reader.readInt32()
            let rawWidth = try reader.readUInt64()
            let rawHeight = try reader.readUInt64()
            guard let width = Int(exactly: rawWidth), width > 0,
                  let height = Int(exactly: rawHeight), height > 0 else {
                throw ReadError.malformedBinary("cameras.bin")
            }
            guard let model = cameraModels.first(where: { $0.id == Int(modelID) }) else {
                throw ReadError.unknownBinaryCameraModel(Int(modelID))
            }
            var parameters: [Double] = []
            for _ in 0..<model.parameterCount {
                parameters.append(try reader.readDouble())
            }
            cameras.append(
                ColmapTextCamera(
                    id: Int(id), model: model.name,
                    width: width, height: height,
                    parameters: parameters
                )
            )
        }
        try reader.requireEnd()

        var images: [ColmapTextImage] = []
        var seenImagePaths = Set<String>()
        reader = BinaryReader(data: imagesData, name: "images.bin")
        let imageCount = try reader.readCount(minimumElementBytes: 4 + 7 * 8 + 4 + 1 + 8)
        for _ in 0..<imageCount {
            let id = try reader.readUInt32()
            let qw = try reader.readDouble()
            let qx = try reader.readDouble()
            let qy = try reader.readDouble()
            let qz = try reader.readDouble()
            let tx = try reader.readDouble()
            let ty = try reader.readDouble()
            let tz = try reader.readDouble()
            let cameraID = try reader.readUInt32()
            let rawName = try reader.readNullTerminatedString()
            let name = try canonicalImagePath(rawName, seen: &seenImagePaths)
            let observationCount = try reader.readCount(minimumElementBytes: 8 + 8 + 8)
            var observations: [ColmapTextObservation] = []
            observations.reserveCapacity(observationCount)
            for _ in 0..<observationCount {
                let x = try reader.readDouble()
                let y = try reader.readDouble()
                let rawID = try reader.readUInt64()
                guard let pointID = rawID == invalidPoint3DID ? -1 : Int(exactly: rawID) else {
                    throw ReadError.malformedBinary("images.bin")
                }
                observations.append(
                    ColmapTextObservation(
                        x: x, y: y,
                        point3DID: pointID
                    )
                )
            }
            images.append(
                ColmapTextImage(
                    id: Int(id),
                    pose: DatasetPoseConvention.ColmapPose(
                        qw: qw, qx: qx, qy: qy, qz: qz, tx: tx, ty: ty, tz: tz
                    ),
                    cameraID: Int(cameraID),
                    name: name,
                    observations: observations
                )
            )
        }
        try reader.requireEnd()

        var points: [ColmapTextPoint3D] = []
        if !pointsData.isEmpty {
            reader = BinaryReader(data: pointsData, name: "points3D.bin")
            let pointCount = try reader.readCount(minimumElementBytes: 8 + 3 * 8 + 3 + 8 + 8)
            points.reserveCapacity(pointCount)
            for _ in 0..<pointCount {
                guard let id = Int(exactly: try reader.readUInt64()) else {
                    throw ReadError.malformedBinary("points3D.bin")
                }
                let x = try reader.readDouble()
                let y = try reader.readDouble()
                let z = try reader.readDouble()
                let red = try reader.readUInt8()
                let green = try reader.readUInt8()
                let blue = try reader.readUInt8()
                let error = try reader.readDouble()
                let trackLength = try reader.readCount(minimumElementBytes: 4 + 4)
                var track: [ColmapTextTrackElement] = []
                track.reserveCapacity(trackLength)
                for _ in 0..<trackLength {
                    let imageID = try reader.readUInt32()
                    let pointIndex = try reader.readUInt32()
                    track.append(
                        ColmapTextTrackElement(imageID: Int(imageID), point2DIndex: Int(pointIndex))
                    )
                }
                points.append(
                    ColmapTextPoint3D(
                        id: id, x: x, y: y, z: z,
                        red: Int(red), green: Int(green), blue: Int(blue),
                        error: error, track: track
                    )
                )
            }
            try reader.requireEnd()
        }

        return ColmapTextModel(cameras: cameras, images: images, points: points)
    }

    private static func canonicalImagePath(
        _ rawPath: String,
        seen: inout Set<String>
    ) throws -> String {
        guard let path = DatasetDeclaredPath.normalized(rawPath) else {
            throw ReadError.invalidImagePath(rawPath)
        }
        let collisionKey = DatasetDeclaredPath.collisionKey(path)
        guard seen.insert(collisionKey).inserted else {
            throw ReadError.duplicateImagePath(path)
        }
        return path
    }

    private static func openRegularModelFile(at url: URL, name: String) throws -> Int32 {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { throw ReadError.missingModelFile(name) }
            if errno == ELOOP || errno == EISDIR || errno == ENOTDIR {
                throw ReadError.malformedBinary(name)
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return fd
    }

    private static func boundedContents(of url: URL, name: String) throws -> Data {
        let fd = try openRegularModelFile(at: url, name: name)
        defer { Darwin.close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
            throw ReadError.malformedBinary(name)
        }
        guard status.st_size >= 0, Int64(status.st_size) <= Int64(maximumFileBytes) else {
            throw ReadError.fileTooLarge(name)
        }
        let expectedSize = Int(status.st_size)
        var data = Data()
        data.reserveCapacity(expectedSize)
        var buffer = [UInt8](repeating: 0, count: min(max(expectedSize, 1), 1_024 * 1_024))
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            if count < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if count == 0 { break }
            guard data.count + count <= maximumFileBytes else {
                throw ReadError.fileTooLarge(name)
            }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }

    private struct BinaryFileCursor {
        let fd: Int32
        let fileSize: Int64
        let name: String
        private var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        private var pos = 0
        private var filled = 0
        private var offset: Int64 = 0

        init(fd: Int32, fileSize: Int64, name: String) {
            self.fd = fd
            self.fileSize = fileSize
            self.name = name
        }

        private mutating func refill() throws {
            pos = 0
            filled = 0
            while true {
                let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                filled = n
                return
            }
        }

        private mutating func readByte() throws -> UInt8 {
            if pos == filled {
                try refill()
                guard filled > 0 else { throw ReadError.malformedBinary(name) }
            }
            let byte = buffer[pos]
            pos += 1
            offset += 1
            return byte
        }

        mutating func readUInt64() throws -> UInt64 {
            var value: UInt64 = 0
            try withUnsafeMutableBytes(of: &value) { dest in
                var written = 0
                while written < 8 {
                    if pos == filled {
                        try refill()
                        guard filled > 0 else { throw ReadError.malformedBinary(name) }
                    }
                    let take = min(8 - written, filled - pos)
                    buffer.withUnsafeBytes { src in
                        dest.baseAddress!.advanced(by: written)
                            .copyMemory(from: src.baseAddress!.advanced(by: pos), byteCount: take)
                    }
                    pos += take
                    offset += Int64(take)
                    written += take
                }
            }
            return UInt64(littleEndian: value)
        }

        mutating func readNullTerminatedString() throws -> String {
            var bytes: [UInt8] = []
            while true {
                let byte = try readByte()
                if byte == 0 { break }
                bytes.append(byte)
                if bytes.count > 4096 { throw ReadError.malformedBinary(name) }
            }
            guard let string = String(bytes: bytes, encoding: .utf8), !string.isEmpty else {
                throw ReadError.malformedBinary(name)
            }
            return string
        }

        mutating func readCount(minimumElementBytes: Int) throws -> Int {
            let declared = try readUInt64()
            let remaining = UInt64(max(0, fileSize - offset))
            guard declared <= remaining / UInt64(minimumElementBytes) else {
                throw ReadError.malformedBinary(name)
            }
            return Int(declared)
        }

        mutating func skip(_ count: UInt64) throws {
            let remaining = UInt64(max(0, fileSize - offset))
            guard count <= remaining else { throw ReadError.malformedBinary(name) }
            let buffered = UInt64(filled - pos)
            if count <= buffered {
                pos += Int(count)
                offset += Int64(count)
                return
            }
            let seekDelta = count - buffered
            let target = offset + Int64(count)
            guard lseek(fd, off_t(seekDelta), SEEK_CUR) >= 0 else {
                throw ReadError.malformedBinary(name)
            }
            pos = 0
            filled = 0
            offset = target
        }

        mutating func requireEnd() throws {
            guard offset == fileSize else { throw ReadError.malformedBinary(name) }
            if pos != filled { throw ReadError.malformedBinary(name) }
            try refill()
            guard filled == 0 else { throw ReadError.malformedBinary(name) }
        }
    }

    private struct BinaryReader {
        let data: Data
        let name: String
        var offset = 0

        init(data: Data, name: String) {
            self.data = data
            self.name = name
        }

        mutating func readUInt8() throws -> UInt8 {
            guard offset + 1 <= data.count else { throw ReadError.malformedBinary(name) }
            defer { offset += 1 }
            return data[data.startIndex + offset]
        }

        mutating func readUInt32() throws -> UInt32 {
            try UInt32(littleEndian: readFixedWidth())
        }

        mutating func readInt32() throws -> Int32 {
            try Int32(littleEndian: readFixedWidth())
        }

        mutating func readUInt64() throws -> UInt64 {
            try UInt64(littleEndian: readFixedWidth())
        }

        mutating func readDouble() throws -> Double {
            let value = Double(bitPattern: try readUInt64())
            guard value.isFinite else { throw ReadError.malformedBinary(name) }
            return value
        }

        mutating func readNullTerminatedString() throws -> String {
            var bytes: [UInt8] = []
            while true {
                let byte = try readUInt8()
                if byte == 0 { break }
                bytes.append(byte)
                if bytes.count > 4096 { throw ReadError.malformedBinary(name) }
            }
            guard let string = String(bytes: bytes, encoding: .utf8), !string.isEmpty else {
                throw ReadError.malformedBinary(name)
            }
            return string
        }

        mutating func readCount(minimumElementBytes: Int) throws -> Int {
            let declared = try readUInt64()
            let remaining = UInt64(data.count - offset)
            guard declared <= remaining / UInt64(minimumElementBytes) else {
                throw ReadError.malformedBinary(name)
            }
            return Int(declared)
        }

        func requireEnd() throws {
            guard offset == data.count else { throw ReadError.malformedBinary(name) }
        }

        private mutating func readFixedWidth<T: FixedWidthInteger>() throws -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= data.count else { throw ReadError.malformedBinary(name) }
            var value = T.zero
            withUnsafeMutableBytes(of: &value) { destination in
                data.withUnsafeBytes { source in
                    destination.copyBytes(from: source[offset..<(offset + size)])
                }
            }
            offset += size
            return value
        }
    }
}
