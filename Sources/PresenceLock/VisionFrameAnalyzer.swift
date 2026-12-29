import CoreGraphics
import CoreVideo
import Foundation
import Vision

public struct VisionFrameAnalyzer: Sendable {
    public let evaluator: PresenceDetectionEvaluator

    public init(evaluator: PresenceDetectionEvaluator = PresenceDetectionEvaluator()) {
        self.evaluator = evaluator
    }

    public func analyze(pixelBuffer: CVPixelBuffer) throws -> PresenceCheckOutcome {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        return try performRequests(on: handler)
    }

    public func analyze(cgImage: CGImage) throws -> PresenceCheckOutcome {
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        return try performRequests(on: handler)
    }

    private func performRequests(on handler: VNImageRequestHandler) throws -> PresenceCheckOutcome {
        let faceRequest = VNDetectFaceRectanglesRequest()
        let humanRequest = VNDetectHumanRectanglesRequest()
        humanRequest.upperBodyOnly = true
        try handler.perform([faceRequest, humanRequest])

        let faces = (faceRequest.results ?? []).map { observation in
            FaceDetectionCandidate(
                confidence: observation.confidence,
                boundingBoxArea: Double(observation.boundingBox.width * observation.boundingBox.height),
                centerX: Double(observation.boundingBox.midX),
                yawRadians: observation.yaw?.doubleValue
            )
        }

        let upperBodies = (humanRequest.results ?? []).map { observation in
            UpperBodyDetectionCandidate(
                confidence: observation.confidence,
                boundingBoxArea: Double(observation.boundingBox.width * observation.boundingBox.height),
                centerX: Double(observation.boundingBox.midX)
            )
        }

        return evaluator.evaluate(FrameDetections(faces: faces, upperBodies: upperBodies))
    }
}
