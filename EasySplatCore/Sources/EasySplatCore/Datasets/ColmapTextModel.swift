import Foundation

public struct ColmapTextModel: Sendable, Equatable {
    public var cameras: [ColmapTextCamera]
    public var images: [ColmapTextImage]
    public var points: [ColmapTextPoint3D]

    public init(cameras: [ColmapTextCamera], images: [ColmapTextImage], points: [ColmapTextPoint3D] = []) {
        self.cameras = cameras
        self.images = images
        self.points = points
    }
}

public struct ColmapTextCamera: Sendable, Equatable {
    public var id: Int
    public var model: String
    public var width: Int
    public var height: Int
    public var parameters: [Double]

    public init(id: Int, model: String, width: Int, height: Int, parameters: [Double]) {
        self.id = id
        self.model = model
        self.width = width
        self.height = height
        self.parameters = parameters
    }
}

public struct ColmapTextImage: Sendable, Equatable {
    public var id: Int
    public var pose: DatasetPoseConvention.ColmapPose
    public var cameraID: Int
    public var name: String
    public var observations: [ColmapTextObservation]

    public init(
        id: Int,
        pose: DatasetPoseConvention.ColmapPose,
        cameraID: Int,
        name: String,
        observations: [ColmapTextObservation] = []
    ) {
        self.id = id
        self.pose = pose
        self.cameraID = cameraID
        self.name = name
        self.observations = observations
    }
}

public struct ColmapTextObservation: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var point3DID: Int

    public init(x: Double, y: Double, point3DID: Int) {
        self.x = x
        self.y = y
        self.point3DID = point3DID
    }
}

public struct ColmapTextPoint3D: Sendable, Equatable {
    var hasMultipleViews: Bool {
        guard let first = track.first else { return false }
        return track.dropFirst().contains { $0.imageID != first.imageID }
    }

    public var id: Int
    public var x: Double
    public var y: Double
    public var z: Double
    public var red: Int
    public var green: Int
    public var blue: Int
    public var error: Double
    public var track: [ColmapTextTrackElement]

    public init(
        id: Int,
        x: Double,
        y: Double,
        z: Double,
        red: Int,
        green: Int,
        blue: Int,
        error: Double,
        track: [ColmapTextTrackElement]
    ) {
        self.id = id
        self.x = x
        self.y = y
        self.z = z
        self.red = red
        self.green = green
        self.blue = blue
        self.error = error
        self.track = track
    }
}

public struct ColmapTextTrackElement: Sendable, Equatable {
    public var imageID: Int
    public var point2DIndex: Int

    public init(imageID: Int, point2DIndex: Int) {
        self.imageID = imageID
        self.point2DIndex = point2DIndex
    }
}

public enum ColmapTextModelEmitter {
    public enum EmitError: Swift.Error, LocalizedError, Equatable {
        case noCameras
        case noImages
        case duplicateCameraID(Int)
        case duplicateImageID(Int)
        case duplicateImageName(String)
        case invalidImageName(String)
        case unknownCameraReference(imageID: Int, cameraID: Int)
        case duplicatePointID(Int)
        case unknownTrackImage(pointID: Int, imageID: Int)
        case invalidColorComponent(pointID: Int)
        case invalidID
        case nonFiniteValue

        public var errorDescription: String? {
            switch self {
            case .noCameras:
                return "The dataset defines no cameras."
            case .noImages:
                return "The dataset defines no posed images."
            case .duplicateCameraID(let id):
                return "The dataset defines camera ID \(id) more than once."
            case .duplicateImageID(let id):
                return "The dataset defines image ID \(id) more than once."
            case .duplicateImageName(let name):
                return "The dataset lists the image \(name) more than once."
            case .invalidImageName(let name):
                return "The image name \(name) cannot be represented in a COLMAP model."
            case .unknownCameraReference(let imageID, let cameraID):
                return "Image \(imageID) references camera \(cameraID), which the dataset does not define."
            case .duplicatePointID(let id):
                return "The dataset defines point ID \(id) more than once."
            case .unknownTrackImage(let pointID, let imageID):
                return "Point \(pointID) references image \(imageID), which the dataset does not define."
            case .invalidColorComponent(let pointID):
                return "Point \(pointID) has a color component outside 0-255."
            case .invalidID:
                return "The dataset contains an invalid camera, image, or point ID."
            case .nonFiniteValue:
                return "The dataset contains a numeric value that is not finite."
            }
        }
    }

    private struct PreparedModel {
        let cameras: [ColmapTextCamera]
        let images: [ColmapTextImage]
        let points: [ColmapTextPoint3D]
        let cameraOffset: Int
        let imageOffset: Int
        let pointOffset: Int
    }

    private static func prepare(_ model: ColmapTextModel) throws -> PreparedModel {
        guard !model.cameras.isEmpty else { throw EmitError.noCameras }
        guard !model.images.isEmpty else { throw EmitError.noImages }

        var cameraIDs = Set<Int>()
        for camera in model.cameras {
            guard cameraIDs.insert(camera.id).inserted else {
                throw EmitError.duplicateCameraID(camera.id)
            }
            guard camera.parameters.allSatisfy({ $0.isFinite }) else {
                throw EmitError.nonFiniteValue
            }
        }

        var imageIDs = Set<Int>()
        var imageNames = Set<String>()
        for image in model.images {
            guard imageIDs.insert(image.id).inserted else {
                throw EmitError.duplicateImageID(image.id)
            }
            guard !image.name.isEmpty,
                  !image.name.contains("\n"),
                  !image.name.contains("\r"),
                  image.name == image.name.trimmingCharacters(in: .whitespaces) else {
                throw EmitError.invalidImageName(image.name)
            }
            guard imageNames.insert(image.name).inserted else {
                throw EmitError.duplicateImageName(image.name)
            }
            guard cameraIDs.contains(image.cameraID) else {
                throw EmitError.unknownCameraReference(imageID: image.id, cameraID: image.cameraID)
            }
            let pose = image.pose
            let poseValues = [pose.qw, pose.qx, pose.qy, pose.qz, pose.tx, pose.ty, pose.tz]
            guard poseValues.allSatisfy({ $0.isFinite }) else {
                throw EmitError.nonFiniteValue
            }
            guard image.observations.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
                throw EmitError.nonFiniteValue
            }
        }

        var pointIDs = Set<Int>()
        for point in model.points {
            guard pointIDs.insert(point.id).inserted else {
                throw EmitError.duplicatePointID(point.id)
            }
            for component in [point.red, point.green, point.blue] where !(0...255).contains(component) {
                throw EmitError.invalidColorComponent(pointID: point.id)
            }
            guard point.x.isFinite, point.y.isFinite, point.z.isFinite, point.error.isFinite else {
                throw EmitError.nonFiniteValue
            }
            for element in point.track where !imageIDs.contains(element.imageID) {
                throw EmitError.unknownTrackImage(pointID: point.id, imageID: element.imageID)
            }
        }

        // Some exporters number from zero. The sparse model and database need
        // positive IDs. Shift each table together with its references, keeping
        // the -1 marker for observations without a point.
        func offset(_ ids: Set<Int>) throws -> Int {
            let shift = ids.contains(0) ? 1 : 0
            guard ids.allSatisfy({ $0 >= 0 && $0 <= Int.max - shift }) else { throw EmitError.invalidID }
            return shift
        }
        let cameraOffset = try offset(cameraIDs)
        let imageOffset = try offset(imageIDs)
        let pointOffset = try offset(pointIDs)
        for image in model.images {
            for observation in image.observations {
                let id = observation.point3DID
                guard id >= -1, id <= Int.max - pointOffset else { throw EmitError.invalidID }
            }
        }
        return PreparedModel(
            cameras: model.cameras.sorted { $0.id < $1.id },
            images: model.images.sorted { $0.id < $1.id },
            points: model.points.sorted { $0.id < $1.id },
            cameraOffset: cameraOffset,
            imageOffset: imageOffset,
            pointOffset: pointOffset
        )
    }

    package static func emit(_ model: ColmapTextModel, to directory: URL) throws {
        let prepared = try prepare(model)

        let camerasWriter = try BufferedUTF8LineWriter(at: directory.appendingPathComponent("cameras.txt"))
        try camerasWriter.write(fragment: """
        # Camera list with one line of data per camera:
        #   CAMERA_ID, MODEL, WIDTH, HEIGHT, PARAMS[]
        # Number of cameras: \(prepared.cameras.count)

        """)
        for camera in prepared.cameras {
            try camerasWriter.write(fragment: "\(camera.id + prepared.cameraOffset) \(camera.model) \(camera.width) \(camera.height)")
            for param in camera.parameters {
                try camerasWriter.write(fragment: " \(format(param))")
            }
            try camerasWriter.write(.lf)
        }
        try camerasWriter.finish()

        let imagesWriter = try BufferedUTF8LineWriter(at: directory.appendingPathComponent("images.txt"))
        try imagesWriter.write(fragment: """
        # Image list with two lines of data per image:
        #   IMAGE_ID, QW, QX, QY, QZ, TX, TY, TZ, CAMERA_ID, NAME
        #   POINTS2D[] as (X, Y, POINT3D_ID)
        # Number of images: \(prepared.images.count)

        """)
        for image in prepared.images {
            let p = image.pose
            try imagesWriter.write(fragment: "\(image.id + prepared.imageOffset) \(format(p.qw)) \(format(p.qx)) \(format(p.qy)) \(format(p.qz)) \(format(p.tx)) \(format(p.ty)) \(format(p.tz)) \(image.cameraID + prepared.cameraOffset) \(image.name)")
            try imagesWriter.write(.lf)
            for (index, observation) in image.observations.enumerated() {
                if index > 0 { try imagesWriter.write(fragment: " ") }
                let id = observation.point3DID == -1 ? -1 : observation.point3DID + prepared.pointOffset
                try imagesWriter.write(fragment: "\(format(observation.x)) \(format(observation.y)) \(id)")
            }
            try imagesWriter.write(.lf)
        }
        try imagesWriter.finish()

        let pointsWriter = try BufferedUTF8LineWriter(at: directory.appendingPathComponent("points3D.txt"))
        try pointsWriter.write(fragment: """
        # 3D point list with one line of data per point:
        #   POINT3D_ID, X, Y, Z, R, G, B, ERROR, TRACK[] as (IMAGE_ID, POINT2D_IDX)
        # Number of points: \(prepared.points.count)

        """)
        for point in prepared.points {
            try pointsWriter.write(fragment: "\(point.id + prepared.pointOffset) \(format(point.x)) \(format(point.y)) \(format(point.z)) \(point.red) \(point.green) \(point.blue) \(format(point.error))")
            for element in point.track {
                try pointsWriter.write(fragment: " \(element.imageID + prepared.imageOffset) \(element.point2DIndex)")
            }
            try pointsWriter.write(.lf)
        }
        try pointsWriter.finish()
    }

    public static func emit(_ model: ColmapTextModel) throws -> (camerasTxt: String, imagesTxt: String, points3DTxt: String) {
        let prepared = try prepare(model)

        var camerasTxt = """
        # Camera list with one line of data per camera:
        #   CAMERA_ID, MODEL, WIDTH, HEIGHT, PARAMS[]
        # Number of cameras: \(prepared.cameras.count)

        """
        for camera in prepared.cameras {
            camerasTxt += "\(camera.id + prepared.cameraOffset) \(camera.model) \(camera.width) \(camera.height)"
            for param in camera.parameters {
                camerasTxt += " \(format(param))"
            }
            camerasTxt += "\n"
        }

        var imagesTxt = """
        # Image list with two lines of data per image:
        #   IMAGE_ID, QW, QX, QY, QZ, TX, TY, TZ, CAMERA_ID, NAME
        #   POINTS2D[] as (X, Y, POINT3D_ID)
        # Number of images: \(prepared.images.count)

        """
        for image in prepared.images {
            let p = image.pose
            imagesTxt += "\(image.id + prepared.imageOffset) \(format(p.qw)) \(format(p.qx)) \(format(p.qy)) \(format(p.qz)) \(format(p.tx)) \(format(p.ty)) \(format(p.tz)) \(image.cameraID + prepared.cameraOffset) \(image.name)\n"
            for (index, observation) in image.observations.enumerated() {
                if index > 0 { imagesTxt += " " }
                let id = observation.point3DID == -1 ? -1 : observation.point3DID + prepared.pointOffset
                imagesTxt += "\(format(observation.x)) \(format(observation.y)) \(id)"
            }
            imagesTxt += "\n"
        }

        var points3DTxt = """
        # 3D point list with one line of data per point:
        #   POINT3D_ID, X, Y, Z, R, G, B, ERROR, TRACK[] as (IMAGE_ID, POINT2D_IDX)
        # Number of points: \(prepared.points.count)

        """
        for point in prepared.points {
            points3DTxt += "\(point.id + prepared.pointOffset) \(format(point.x)) \(format(point.y)) \(format(point.z)) \(point.red) \(point.green) \(point.blue) \(format(point.error))"
            for element in point.track {
                points3DTxt += " \(element.imageID + prepared.imageOffset) \(element.point2DIndex)"
            }
            points3DTxt += "\n"
        }

        return (camerasTxt, imagesTxt, points3DTxt)
    }

    private static func format(_ value: Double) -> String {
        "\(value)"
    }
}
