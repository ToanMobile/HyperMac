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
        let humanRequest = VNDetectHumanRectanglesRequest()
        humanRequest.upperBodyOnly = true
        let faceRequest = VNDetectFaceRectanglesRequest()
        try handler.perform([humanRequest, faceRequest])

        let humans = (humanRequest.results ?? []).map { observation in
            HumanDetectionCandidate(
                confidence: observation.confidence,
                boundingBoxArea: Double(observation.boundingBox.width * observation.boundingBox.height),
                centerX: Double(observation.boundingBox.midX)
            )
        }

        let faces = (faceRequest.results ?? []).map { observation in
            HumanDetectionCandidate(
                confidence: observation.confidence,
                boundingBoxArea: Double(observation.boundingBox.width * observation.boundingBox.height),
                centerX: Double(observation.boundingBox.midX)
            )
        }

        return evaluator.evaluate(FrameDetections(humans: humans, faces: faces))
    }
}
