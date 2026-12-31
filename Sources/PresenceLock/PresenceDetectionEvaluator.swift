import Foundation

public struct HumanDetectionCandidate: Equatable, Sendable {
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
    public let humans: [HumanDetectionCandidate]
    public let faces: [HumanDetectionCandidate]

    public init(
        humans: [HumanDetectionCandidate] = [],
        faces: [HumanDetectionCandidate] = []
    ) {
        self.humans = humans
        self.faces = faces
    }
}

public struct PresenceDetectionEvaluator: Sendable {
    public static let defaultMinHumanConfidence: Float = 0.5
    public static let defaultMinHumanArea: Double = 0.02
    public static let defaultMinFaceConfidence: Float = 0.5
    public static let defaultMinFaceArea: Double = 0.005
    public static let defaultHorizontalCenterRange: ClosedRange<Double> = 0.0...1.0

    public let minHumanConfidence: Float
    public let minHumanArea: Double
    public let minFaceConfidence: Float
    public let minFaceArea: Double
    public let horizontalCenterRange: ClosedRange<Double>

    public init(
        minHumanConfidence: Float = PresenceDetectionEvaluator.defaultMinHumanConfidence,
        minHumanArea: Double = PresenceDetectionEvaluator.defaultMinHumanArea,
        minFaceConfidence: Float = PresenceDetectionEvaluator.defaultMinFaceConfidence,
        minFaceArea: Double = PresenceDetectionEvaluator.defaultMinFaceArea,
        horizontalCenterRange: ClosedRange<Double> = PresenceDetectionEvaluator.defaultHorizontalCenterRange
    ) {
        self.minHumanConfidence = minHumanConfidence
        self.minHumanArea = minHumanArea
        self.minFaceConfidence = minFaceConfidence
        self.minFaceArea = minFaceArea
        self.horizontalCenterRange = horizontalCenterRange
    }

    public func evaluate(_ detections: FrameDetections) -> PresenceCheckOutcome {
        let validHumans = detections.humans.filter { human in
            isValidCandidate(human, minConfidence: minHumanConfidence, minArea: minHumanArea)
        }
        let validFaces = detections.faces.filter { face in
            isValidCandidate(face, minConfidence: minFaceConfidence, minArea: minFaceArea)
        }

        let detectedCount = max(validHumans.count, validFaces.count)
        if detectedCount > 0 {
            return .present(humanCount: detectedCount)
        }
        return .absent
    }

    private func isValidCandidate(
        _ candidate: HumanDetectionCandidate,
        minConfidence: Float,
        minArea: Double
    ) -> Bool {
        guard candidate.confidence.isFinite, candidate.confidence >= minConfidence else {
            return false
        }
        guard candidate.boundingBoxArea.isFinite, candidate.boundingBoxArea >= minArea else {
            return false
        }
        guard candidate.centerX.isFinite, horizontalCenterRange.contains(candidate.centerX) else {
            return false
        }
        return true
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
