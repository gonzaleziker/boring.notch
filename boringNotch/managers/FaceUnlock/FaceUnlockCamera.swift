//
//  FaceUnlockCamera.swift
//  boringNotch
//
//  Face Unlock: a minimal capture session that delivers BGRA frames on a private queue.
//

import AVFoundation

enum FaceUnlockError: LocalizedError {
    case noCamera
    case cameraUnavailable
    case notEnrolled
    case outdatedEnrollment

    var errorDescription: String? {
        switch self {
        case .noCamera: "No camera found."
        case .cameraUnavailable: "The camera could not be started."
        case .notEnrolled: "Face Unlock is not set up yet."
        case .outdatedEnrollment: "Your face scan was made by an older version. Set up Face Unlock again."
        }
    }
}

final class FaceUnlockCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    let queue = DispatchQueue(label: "theboringteam.boringnotch.faceunlock.camera")
    /// Called on `queue` for every frame.
    var onFrame: ((CVPixelBuffer) -> Void)?
    /// Frames from the first moments are dark/blurry while auto-exposure settles.
    private let warmUp: TimeInterval = 0.8
    private var startedAt = Date.distantFuture

    var captureSession: AVCaptureSession { session }
    var isRunning: Bool { session.isRunning }

    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        ).devices
    }

    /// Blocking; call off the main thread.
    func start(uniqueID: String?) throws {
        let all = Self.devices()
        let device = uniqueID.flatMap { id in all.first { $0.uniqueID == id } }
            ?? AVCaptureDevice.default(for: .video) ?? all.first
        guard let device else { throw FaceUnlockError.noCamera }

        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)

        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.sessionPreset = session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .high
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw FaceUnlockError.cameraUnavailable
        }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()
        startedAt = Date()
        session.startRunning()
    }

    /// Blocking; call off the main thread.
    func stop() {
        session.stopRunning()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard Date().timeIntervalSince(startedAt) > warmUp,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(pixelBuffer)
    }
}
