import Foundation
import XCTest
@testable import EasySplatCore

final class ColmapModelTests: XCTestCase {
    private let identityPose = DatasetPoseConvention.ColmapPose(
        qw: 1, qx: 0, qy: 0, qz: 0, tx: 0, ty: 0, tz: 0
    )

    func testEmitterProducesDeterministicSortedTextAndRoundTripsViaReader() throws {
        let model = ColmapTextModel(
            cameras: [
                ColmapTextCamera(id: 2, model: "PINHOLE", width: 640, height: 480, parameters: [100, 100, 320, 240]),
                ColmapTextCamera(id: 1, model: "SIMPLE_PINHOLE", width: 640, height: 480, parameters: [100, 320, 240]),
            ],
            images: [
                ColmapTextImage(id: 2, pose: identityPose, cameraID: 2, name: "sub/IMG 0002.jpg"),
                ColmapTextImage(
                    id: 1,
                    pose: identityPose,
                    cameraID: 1,
                    name: "frame_000001.jpg",
                    observations: [
                        ColmapTextObservation(x: 320, y: 240, point3DID: 1),
                        ColmapTextObservation(x: 331, y: 240, point3DID: 2),
                    ]
                ),
            ],
            points: [
                ColmapTextPoint3D(
                    id: 1, x: 0, y: 0, z: 1, red: 200, green: 10, blue: 10, error: 0,
                    track: [ColmapTextTrackElement(imageID: 1, point2DIndex: 0)]
                ),
                ColmapTextPoint3D(
                    id: 2, x: 0.11, y: 0, z: 1, red: 10, green: 200, blue: 10, error: 0,
                    track: [ColmapTextTrackElement(imageID: 1, point2DIndex: 1)]
                ),
            ]
        )

        var reversed = model
        reversed.cameras.reverse()
        reversed.images.reverse()
        reversed.points.reverse()
        let first = try ColmapTextModelEmitter.emit(model)
        let second = try ColmapTextModelEmitter.emit(reversed)
        XCTAssertEqual(first.camerasTxt, second.camerasTxt)
        XCTAssertEqual(first.imagesTxt, second.imagesTxt)
        XCTAssertEqual(first.points3DTxt, second.points3DTxt)

        let dir = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try first.camerasTxt.write(to: dir.appendingPathComponent("cameras.txt"), atomically: true, encoding: .utf8)
        try first.imagesTxt.write(to: dir.appendingPathComponent("images.txt"), atomically: true, encoding: .utf8)
        try first.points3DTxt.write(to: dir.appendingPathComponent("points3D.txt"), atomically: true, encoding: .utf8)

        let (parsed, format) = try ColmapModelReader.read(modelDirectory: dir)
        XCTAssertEqual(format, .text)
        XCTAssertEqual(parsed.cameras.map(\.id), [1, 2])
        XCTAssertEqual(parsed.images.map(\.name), ["frame_000001.jpg", "sub/IMG 0002.jpg"])
        XCTAssertEqual(parsed.images[0].observations.count, 2)
        XCTAssertTrue(parsed.images[1].observations.isEmpty)
        XCTAssertEqual(parsed.points.count, 2)

        let analysis = try ColmapResidualAnalyzer.analyze(modelDirectory: dir)
        XCTAssertEqual(analysis.registeredViewCount, 2)
        XCTAssertEqual(analysis.pointCount, 2)
        XCTAssertEqual(analysis.observationCount, 2)
    }

    func testEmitterRejectsStructuralErrors() {
        let cam = ColmapTextCamera(id: 1, model: "PINHOLE", width: 10, height: 10, parameters: [1, 1, 5, 5])
        func expect(_ model: ColmapTextModel, _ expected: ColmapTextModelEmitter.EmitError, line: UInt = #line) {
            XCTAssertThrowsError(try ColmapTextModelEmitter.emit(model), line: line) { error in
                XCTAssertEqual(error as? ColmapTextModelEmitter.EmitError, expected, line: line)
            }
        }

        expect(ColmapTextModel(cameras: [], images: []), .noCameras)
        expect(ColmapTextModel(cameras: [cam], images: []), .noImages)
        expect(
            ColmapTextModel(cameras: [cam, cam], images: [ColmapTextImage(id: 1, pose: identityPose, cameraID: 1, name: "a.jpg")]),
            .duplicateCameraID(1)
        )
        expect(
            ColmapTextModel(
                cameras: [cam],
                images: [
                    ColmapTextImage(id: 1, pose: identityPose, cameraID: 1, name: "a.jpg"),
                    ColmapTextImage(id: 2, pose: identityPose, cameraID: 1, name: "a.jpg"),
                ]
            ),
            .duplicateImageName("a.jpg")
        )
        expect(
            ColmapTextModel(cameras: [cam], images: [ColmapTextImage(id: 1, pose: identityPose, cameraID: 9, name: "a.jpg")]),
            .unknownCameraReference(imageID: 1, cameraID: 9)
        )
        expect(
            ColmapTextModel(cameras: [cam], images: [ColmapTextImage(id: 1, pose: identityPose, cameraID: 1, name: "bad\n.jpg")]),
            .invalidImageName("bad\n.jpg")
        )
        expect(
            ColmapTextModel(
                cameras: [cam],
                images: [ColmapTextImage(id: 1, pose: identityPose, cameraID: 1, name: "a.jpg")],
                points: [ColmapTextPoint3D(id: 1, x: 0, y: 0, z: 1, red: 300, green: 0, blue: 0, error: 0, track: [])]
            ),
            .invalidColorComponent(pointID: 1)
        )
        expect(
            ColmapTextModel(
                cameras: [ColmapTextCamera(id: 1, model: "PINHOLE", width: 10, height: 10, parameters: [.nan])],
                images: [ColmapTextImage(id: 1, pose: identityPose, cameraID: 1, name: "a.jpg")]
            ),
            .nonFiniteValue
        )
    }

    func testReaderReadsBinaryModelAndMapsInvalidPointID() throws {
        let dir = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var cameras = Data()
        appendLE(UInt64(1), to: &cameras)
        appendLE(UInt32(1), to: &cameras)
        appendLE(Int32(1), to: &cameras)
        appendLE(UInt64(640), to: &cameras)
        appendLE(UInt64(480), to: &cameras)
        for p in [500.0, 500.0, 320.0, 240.0] { appendLE(p.bitPattern, to: &cameras) }

        var images = Data()
        appendLE(UInt64(1), to: &images)
        appendLE(UInt32(1), to: &images)
        for v in [1.0, 0.0, 0.0, 0.0, 0.1, -0.2, 0.3] { appendLE(v.bitPattern, to: &images) }
        appendLE(UInt32(1), to: &images)
        images.append(contentsOf: "cam0/frame 1.jpg".utf8)
        images.append(0)
        appendLE(UInt64(1), to: &images)
        appendLE(120.5.bitPattern, to: &images)
        appendLE(240.25.bitPattern, to: &images)
        appendLE(UInt64.max, to: &images)

        var points = Data()
        appendLE(UInt64(1), to: &points)
        appendLE(UInt64(7), to: &points)
        for v in [1.0, 2.0, 3.0] { appendLE(v.bitPattern, to: &points) }
        points.append(contentsOf: [10, 20, 30])
        appendLE(0.25.bitPattern, to: &points)
        appendLE(UInt64(1), to: &points)
        appendLE(UInt32(1), to: &points)
        appendLE(UInt32(0), to: &points)

        try cameras.write(to: dir.appendingPathComponent("cameras.bin"))
        try images.write(to: dir.appendingPathComponent("images.bin"))
        try points.write(to: dir.appendingPathComponent("points3D.bin"))

        let (model, format) = try ColmapModelReader.read(modelDirectory: dir)
        XCTAssertEqual(format, .binary)
        XCTAssertEqual(model.cameras, [ColmapTextCamera(id: 1, model: "PINHOLE", width: 640, height: 480, parameters: [500, 500, 320, 240])])
        XCTAssertEqual(model.images.first?.observations.first?.point3DID, -1)
        XCTAssertEqual(model.points.first?.id, 7)

        var badCameras = cameras
        badCameras.replaceSubrange(12..<16, with: withUnsafeBytes(of: Int32(999).littleEndian) { Data($0) })
        try badCameras.write(to: dir.appendingPathComponent("cameras.bin"))
        XCTAssertThrowsError(try ColmapModelReader.read(modelDirectory: dir)) { error in
            XCTAssertEqual(error as? ColmapModelReader.ReadError, .unknownBinaryCameraModel(999))
        }
    }

    func testReaderRejectsMissingMalformedUnsupportedAndEscapingImagePaths() throws {
        let dir = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertThrowsError(try ColmapModelReader.read(modelDirectory: dir)) { error in
            XCTAssertEqual(error as? ColmapModelReader.ReadError, .missingModelFile("cameras.txt"))
        }

        try "1 PANORAMIC 640 480 100\n".write(to: dir.appendingPathComponent("cameras.txt"), atomically: true, encoding: .utf8)
        try "1 1 0 0 0 0 0 0 1 a.jpg\n".write(to: dir.appendingPathComponent("images.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ColmapModelReader.read(modelDirectory: dir)) { error in
            XCTAssertEqual(error as? ColmapModelReader.ReadError, .unsupportedCameraModel("PANORAMIC"))
        }

        try "1 SIMPLE_PINHOLE 640 480 100 320 240\n".write(to: dir.appendingPathComponent("cameras.txt"), atomically: true, encoding: .utf8)
        try "1 1 0 0 0 0 0 0 1 ../escape.jpg\n".write(to: dir.appendingPathComponent("images.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ColmapModelReader.read(modelDirectory: dir)) { error in
            XCTAssertEqual(error as? ColmapModelReader.ReadError, .invalidImagePath("../escape.jpg"))
        }

        try "1 1 0 0 0 0 0 0 1 Frame.jpg\n2 1 0 0 0 0 0 0 1 frame.jpg\n"
            .write(to: dir.appendingPathComponent("images.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ColmapModelReader.read(modelDirectory: dir)) { error in
            XCTAssertEqual(error as? ColmapModelReader.ReadError, .duplicateImagePath("frame.jpg"))
        }
    }

    private func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
