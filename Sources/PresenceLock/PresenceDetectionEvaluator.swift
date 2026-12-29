import Foundation

public struct FaceDetectionCandidate: Equatable, Sendable {
    public let confidence: Float
    public let boundingBoxArea: Double
    public let centerX: Double
    public let yawRadians: Double?

    public init(
        confidence: Float,
        boundingBoxArea: Double,
        centerX: Double,
        yawRadians: Double?
    ) {
        self.confidence = confidence
        self.boundingBoxArea = boundingBoxArea
        self.centerX = centerX
        self.yawRadians = yawRadians
    }
}

public struct UpperBodyDetectionCandidate: Equatable, Sendable {
    public let confidence: Float
    public let boundingBoxArea: Double
    public let centerX: Double

    public init(
        confidence: Float,
        boundingBoxArea: Double,
        centerX: Double
    ) {
        self.confidence = confidence
        self.boundingBoxArea = boundingBoxArea
        self.centerX = centerX
    }
}

public struct FrameDetections: Equatable, Sendable {
    public let faces: [FaceDetectionCandidate]
    public let upperBodies: [UpperBodyDetectionCandidate]

    public init(
        faces: [FaceDetectionCandidate],
        upperBodies: [UpperBodyDetectionCandidate] = []
    ) {
        self.faces = faces
        self.upperBodies = upperBodies
    }
}

public struct PresenceDetectionEvaluator: Sendable {
    public static let defaultMinFaceConfidence: Float = 0.5
    public static let defaultMinFaceArea: Double = 0.010
    public static let defaultHorizontalCenterRange: ClosedRange<Double> = 0.10...0.90
    public static let defaultMaxYawRadians: Double? = nil
    public static let defaultMinUpperBodyConfidence: Float = 0.55
    public static let defaultMinUpperBodyArea: Double = 0.08

    public let minFaceConfidence: Float
    public let minFaceArea: Double
    public let horizontalCenterRange: ClosedRange<Double>
    public let maxYawRadians: Double?
    public let enableUpperBodyFallback: Bool
    public let minUpperBodyConfidence: Float
    public let minUpperBodyArea: Double

    public init(
        minFaceConfidence: Float = PresenceDetectionEvaluator.defaultMinFaceConfidence,
        minFaceArea: Double = PresenceDetectionEvaluator.defaultMinFaceArea,
        horizontalCenterRange: ClosedRange<Double> = PresenceDetectionEvaluator.defaultHorizontalCenterRange,
        maxYawRadians: Double? = PresenceDetectionEvaluator.defaultMaxYawRadians,
        enableUpperBodyFallback: Bool = true,
        minUpperBodyConfidence: Float = PresenceDetectionEvaluator.defaultMinUpperBodyConfidence,
        minUpperBodyArea: Double = PresenceDetectionEvaluator.defaultMinUpperBodyArea
    ) {
        self.minFaceConfidence = minFaceConfidence
        self.minFaceArea = minFaceArea
        self.horizontalCenterRange = horizontalCenterRange
        self.maxYawRadians = maxYawRadians.map { max(0, $0) }
        self.enableUpperBodyFallback = enableUpperBodyFallback
        self.minUpperBodyConfidence = minUpperBodyConfidence
        self.minUpperBodyArea = minUpperBodyArea
    }

    public func evaluate(_ detections: FrameDetections) -> PresenceCheckOutcome {
        let validFaces = detections.faces.filter { face in
            guard face.confidence.isFinite, face.confidence >= minFaceConfidence else {
                return false
            }
            guard face.boundingBoxArea.isFinite, face.boundingBoxArea >= minFaceArea else {
                return false
            }
            guard face.centerX.isFinite, horizontalCenterRange.contains(face.centerX) else {
                return false
            }
            if let maxYaw = maxYawRadians {
                guard let yaw = face.yawRadians, yaw.isFinite, abs(yaw) <= maxYaw else {
                    return false
                }
            }
            return true
        }

        let validBodies: [UpperBodyDetectionCandidate]
        if enableUpperBodyFallback {
            validBodies = detections.upperBodies.filter { body in
                guard body.confidence.isFinite, body.confidence >= minUpperBodyConfidence else {
                    return false
                }
                guard body.boundingBoxArea.isFinite, body.boundingBoxArea >= minUpperBodyArea else {
                    return false
                }
                guard body.centerX.isFinite, horizontalCenterRange.contains(body.centerX) else {
                    return false
                }
                return true
            }
        } else {
            validBodies = []
        }

        if !validFaces.isEmpty || !validBodies.isEmpty {
            return .present(faceCount: validFaces.count, humanCount: validBodies.count)
        }
        return .absent
    }
}

public enum FrameSamplingAction: Equatable, Sendable {
    case skip
    case evaluate
}

public struct FrameSamplingPolicy: Sendable {
    public let warmupDuration: TimeInterval
    public let minSampleInterval: TimeInterval
    public let maxSamples: Int

    public private(set) var firstFrameTimestamp: TimeInterval?
    public private(set) var lastSampleTimestamp: TimeInterval?
    public private(set) var samplesEvaluated: Int = 0

    public init(
        warmupDuration: TimeInterval = 0.7,
        minSampleInterval: TimeInterval = 0.25,
        maxSamples: Int = 3
    ) {
        self.warmupDuration = max(0, warmupDuration)
        self.minSampleInterval = max(0, minSampleInterval)
        self.maxSamples = max(1, maxSamples)
    }

    public var isComplete: Bool {
        samplesEvaluated >= maxSamples
    }

    public mutating func nextAction(at timestamp: TimeInterval) -> FrameSamplingAction {
        guard !isComplete, timestamp.isFinite else { return .skip }

        guard let first = firstFrameTimestamp else {
            firstFrameTimestamp = timestamp
            if warmupDuration == 0 {
                lastSampleTimestamp = timestamp
                samplesEvaluated += 1
                return .evaluate
            }
            return .skip
        }

        guard timestamp - first >= warmupDuration else {
            return .skip
        }

        if let last = lastSampleTimestamp, timestamp - last < minSampleInterval {
            return .skip
        }

        lastSampleTimestamp = timestamp
        samplesEvaluated += 1
        return .evaluate
    }
}

public enum CameraDeviceKind: Int, Comparable, Sendable {
    case builtInWideAngle = 0
    case external = 1
    case continuityCamera = 2
    case other = 3

    public static func < (lhs: CameraDeviceKind, rhs: CameraDeviceKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct CameraCandidate: Equatable, Sendable {
    public let id: String
    public let localizedName: String
    public let kind: CameraDeviceKind
    public let isConnected: Bool
    public let isSuspended: Bool

    public init(
        id: String,
        localizedName: String,
        kind: CameraDeviceKind,
        isConnected: Bool,
        isSuspended: Bool
    ) {
        self.id = id
        self.localizedName = localizedName
        self.kind = kind
        self.isConnected = isConnected
        self.isSuspended = isSuspended
    }
}

public enum CameraSelector {
    public static func selectBest(from candidates: [CameraCandidate]) -> CameraCandidate? {
        let usable = candidates.filter { $0.isConnected && !$0.isSuspended }
        return usable.enumerated().min { lhs, rhs in
            if lhs.element.kind != rhs.element.kind {
                return lhs.element.kind < rhs.element.kind
            }
            return lhs.offset < rhs.offset
        }?.element
    }
}
