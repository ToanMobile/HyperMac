@preconcurrency import AVFoundation
import CoreMedia
import Foundation

public final class VisionCameraPresenceChecker: PresenceChecking, @unchecked Sendable {
    private let analyzer: VisionFrameAnalyzer
    private let warmupDuration: TimeInterval
    private let minSampleInterval: TimeInterval
    private let maxSamples: Int
    private let captureTimeout: TimeInterval

    public init(
        analyzer: VisionFrameAnalyzer = VisionFrameAnalyzer(),
        warmupDuration: TimeInterval = 0.7,
        minSampleInterval: TimeInterval = 0.25,
        maxSamples: Int = 3,
        captureTimeout: TimeInterval = 3.5
    ) {
        self.analyzer = analyzer
        self.warmupDuration = warmupDuration
        self.minSampleInterval = minSampleInterval
        self.maxSamples = maxSamples
        self.captureTimeout = captureTimeout
    }

    public func currentPermissionStatus() -> CameraPermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return .authorized
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .denied
        }
    }

    public func requestPermission() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .video)
    }

    public func checkPresence() async -> PresenceCheckOutcome {
        let status = currentPermissionStatus()
        guard status == .authorized else {
            return .permissionDenied
        }

        guard let device = selectAvailableVideoDevice() else {
            return .error("Không tìm thấy camera khả dụng.")
        }

        let policy = FrameSamplingPolicy(
            warmupDuration: warmupDuration,
            minSampleInterval: minSampleInterval,
            maxSamples: maxSamples
        )

        let controller = SingleCheckCaptureController(
            device: device,
            analyzer: analyzer,
            policy: policy,
            timeout: captureTimeout
        )

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                controller.start(continuation: continuation)
            }
        } onCancel: {
            controller.cancel()
        }
    }

    private func selectAvailableVideoDevice() -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )

        let candidates = discovery.devices.map { device in
            CameraCandidate(
                id: device.uniqueID,
                localizedName: device.localizedName,
                kind: mapDeviceKind(device.deviceType),
                isConnected: device.isConnected,
                isSuspended: device.isSuspended
            )
        }

        guard let selected = CameraSelector.selectBest(from: candidates) else {
            return nil
        }

        return discovery.devices.first { $0.uniqueID == selected.id }
    }

    private func mapDeviceKind(_ deviceType: AVCaptureDevice.DeviceType) -> CameraDeviceKind {
        switch deviceType {
        case .builtInWideAngleCamera:
            return .builtInWideAngle
        case .external:
            return .external
        case .continuityCamera:
            return .continuityCamera
        default:
            return .other
        }
    }
}

private final class SingleCheckCaptureController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let device: AVCaptureDevice
    private let analyzer: VisionFrameAnalyzer
    private let timeout: TimeInterval
    private let sessionQueue = DispatchQueue(label: "com.local.PresenceLock.camera", qos: .userInitiated)

    private let lock = NSLock()
    private var policy: FrameSamplingPolicy
    private var continuation: CheckedContinuation<PresenceCheckOutcome, Never>?
    private var finished = false
    private var session: AVCaptureSession?
    private var timeoutWorkItem: DispatchWorkItem?

    init(
        device: AVCaptureDevice,
        analyzer: VisionFrameAnalyzer,
        policy: FrameSamplingPolicy,
        timeout: TimeInterval
    ) {
        self.device = device
        self.analyzer = analyzer
        self.policy = policy
        self.timeout = timeout
    }

    func start(continuation: CheckedContinuation<PresenceCheckOutcome, Never>) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(returning: .error("Đã hủy kiểm tra camera."))
            return
        }
        self.continuation = continuation
        lock.unlock()

        sessionQueue.async { [self] in
            if isFinished { return }

            let captureSession = AVCaptureSession()
            captureSession.beginConfiguration()

            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard captureSession.canAddInput(input) else {
                    captureSession.commitConfiguration()
                    finish(with: .error("Không thể gắn nguồn camera."))
                    return
                }
                captureSession.addInput(input)
            } catch {
                captureSession.commitConfiguration()
                finish(with: .error("Không mở được camera: \(error.localizedDescription)"))
                return
            }

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ]
            output.setSampleBufferDelegate(self, queue: sessionQueue)

            guard captureSession.canAddOutput(output) else {
                captureSession.commitConfiguration()
                finish(with: .error("Không thể cấu hình luồng video."))
                return
            }
            captureSession.addOutput(output)
            if captureSession.canSetSessionPreset(.medium) {
                captureSession.sessionPreset = .medium
            }
            captureSession.commitConfiguration()

            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            self.session = captureSession
            let workItem = DispatchWorkItem { [weak self] in
                self?.finish(with: .error("Hết thời gian chờ khung hình từ camera."))
            }
            self.timeoutWorkItem = workItem
            lock.unlock()

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: workItem)
            // Never hold `lock` across blocking `startRunning()`, or cancellation/timeout would block
            // the main thread and defeat the capture timeout (#168, #175).
            guard !isFinished else { return }
            captureSession.startRunning()
            if isFinished && captureSession.isRunning {
                captureSession.stopRunning()
            }
        }
    }

    func cancel() {
        finish(with: .error("Đã hủy kiểm tra camera."))
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard !isFinished else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let rawSeconds = pts.isNumeric ? CMTimeGetSeconds(pts) : .nan
        let timestamp = rawSeconds.isFinite ? rawSeconds : ProcessInfo.processInfo.systemUptime

        lock.lock()
        let action = policy.nextAction(at: timestamp)
        let completedAfterThis = policy.isComplete
        lock.unlock()

        guard action == .evaluate else { return }

        do {
            let outcome = try analyzer.analyze(pixelBuffer: pixelBuffer)
            switch outcome {
            case .present:
                finish(with: outcome)
            case .absent:
                if completedAfterThis {
                    finish(with: .absent)
                }
            case .permissionDenied, .error:
                finish(with: outcome)
            }
        } catch {
            finish(with: .error("Lỗi phân tích Vision: \(error.localizedDescription)"))
        }
    }

    private var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    private func finish(with outcome: PresenceCheckOutcome) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let workItem = timeoutWorkItem
        timeoutWorkItem = nil
        let activeSession = session
        session = nil
        lock.unlock()

        workItem?.cancel()

        if let activeSession {
            sessionQueue.async {
                if activeSession.isRunning {
                    activeSession.stopRunning()
                }
            }
        }

        cont?.resume(returning: outcome)
    }
}
