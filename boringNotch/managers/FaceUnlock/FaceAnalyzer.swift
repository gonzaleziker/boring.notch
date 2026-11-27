//
//  FaceAnalyzer.swift
//  boringNotch
//
//  Face Unlock: on-device face analysis with Apple's Vision framework.
//

import CoreImage
import Vision

struct DetectedFace {
    /// Average eye height/width ratio. Drops sharply during a blink.
    let eyeOpenness: Double?
    /// Vision's 0...1 capture quality score (relative, higher is better).
    let quality: Float?
    /// Embedding of the aligned, lighting-normalized face crop. Only computed when requested.
    let featurePrint: VNFeaturePrintObservation?
    /// Face centre and width in pixels, used to tell real blinks from head/phone movement.
    let center: CGPoint
    let width: CGFloat
    /// Where the head points, from the nose's offset to the eye midpoint, in eye-distance units.
    /// x is mirrored to match a mirrored preview (positive = toward screen right), y positive = up.
    /// Roughly 0.1 corresponds to a 15-20 degree turn; the frontal value differs per person.
    let pose: CGPoint?
}

enum FaceAnalysis {
    case none
    case multiple(Int)
    case face(DetectedFace)
}

/// All analysis runs on-device with Apple's Vision framework.
///
/// Vision has no "who is this person" API, so matching uses a generic image feature print of the face.
/// To make that print depend on the face rather than on pose and lighting, every crop is:
///   1. rotated so the eyes are level,
///   2. cropped to a fixed box measured from the eye distance (same framing at any distance from the camera),
///   3. converted to grayscale and brightness-normalized (lock-screen wallpaper light vs. normal screen light).
final class FaceAnalyzer: @unchecked Sendable {
    /// Bump when the crop/print pipeline changes: old enrollments become incomparable.
    static let pipelineVersion = 2

    private let ciContext = CIContext(options: [.workingColorSpace: NSNull()])

    func analyze(_ pixelBuffer: CVPixelBuffer, wantPrint: Bool) -> FaceAnalysis {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        let landmarksRequest = VNDetectFaceLandmarksRequest()
        do {
            try handler.perform([landmarksRequest])
        } catch {
            return .none
        }
        let faces = landmarksRequest.results ?? []
        if faces.isEmpty { return .none }
        if faces.count > 1 { return .multiple(faces.count) }
        let face = faces[0]

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let imageSize = CGSize(width: width, height: height)
        let box = VNImageRectForNormalizedRect(face.boundingBox, width, height)

        let qualityRequest = VNDetectFaceCaptureQualityRequest()
        qualityRequest.inputFaceObservations = [face]
        try? handler.perform([qualityRequest])
        let quality = qualityRequest.results?.first?.faceCaptureQuality

        var featurePrint: VNFeaturePrintObservation?
        if wantPrint, let crop = Self.alignedCrop(of: CIImage(cvPixelBuffer: pixelBuffer), face: face, imageSize: imageSize) {
            let normalized = normalizeLighting(crop)
            let printRequest = VNGenerateImageFeaturePrintRequest()
            printRequest.imageCropAndScaleOption = .scaleFill // crop is already square
            try? VNImageRequestHandler(ciImage: normalized, options: [:]).perform([printRequest])
            featurePrint = printRequest.results?.first
        }

        return .face(DetectedFace(
            eyeOpenness: Self.eyeOpenness(face, imageWidth: width, imageHeight: height),
            quality: quality,
            featurePrint: featurePrint,
            center: CGPoint(x: box.midX, y: box.midY),
            width: box.width,
            pose: Self.headPose(face, imageSize: imageSize)
        ))
    }


    /// Square crop around the face, rotated so the eyes are horizontal and scaled by eye distance.
    static func alignedCrop(of image: CIImage, face: VNFaceObservation, imageSize: CGSize) -> CIImage? {
        guard let landmarks = face.landmarks,
              let eyeA = landmarks.leftEye.flatMap({ centroid($0, imageSize: imageSize) }),
              let eyeB = landmarks.rightEye.flatMap({ centroid($0, imageSize: imageSize) }) else { return nil }
        let (left, right) = eyeA.x <= eyeB.x ? (eyeA, eyeB) : (eyeB, eyeA)
        let eyeDistance = hypot(right.x - left.x, right.y - left.y)
        guard eyeDistance > 12 else { return nil } // face too small / too far away

        let angle = atan2(right.y - left.y, right.x - left.x)
        let mid = CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
        // Move the eye midpoint to the origin and level the eyes.
        let level = CGAffineTransform(translationX: -mid.x, y: -mid.y)
            .concatenating(CGAffineTransform(rotationAngle: -angle))

        // Box from forehead to chin: the eyes sit above the centre (Core Image's y axis points up).
        let side = eyeDistance * 2.4
        let downShift = eyeDistance * 0.45
        let rect = CGRect(x: -side / 2, y: -side / 2 - downShift, width: side, height: side)

        return image
            .clampedToExtent()
            .transformed(by: level)
            .cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: side / 2, y: side / 2 + downShift))
    }

    /// Grayscale and scale brightness to a fixed average, so screen-light colour and intensity matter less.
    func normalizeLighting(_ image: CIImage) -> CIImage {
        let gray = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        let average = gray.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: gray.extent)])
        var pixel = [Float](repeating: 0, count: 4)
        ciContext.render(average, toBitmap: &pixel, rowBytes: 16,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        let gain = CGFloat(min(4, 0.5 / max(pixel[0], 0.02)))
        return gray.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
        ])
    }

    /// Head direction from 2D landmarks: when the head turns, the nose (in front of the eye plane)
    /// shifts relative to the eyes. Measured in an eyes-level frame so head roll doesn't count as a turn.
    static func headPose(_ face: VNFaceObservation, imageSize: CGSize) -> CGPoint? {
        guard let landmarks = face.landmarks,
              let eyeA = landmarks.leftEye.flatMap({ centroid($0, imageSize: imageSize) }),
              let eyeB = landmarks.rightEye.flatMap({ centroid($0, imageSize: imageSize) }),
              let nose = landmarks.nose.flatMap({ centroid($0, imageSize: imageSize) }) else { return nil }
        let (left, right) = eyeA.x <= eyeB.x ? (eyeA, eyeB) : (eyeB, eyeA)
        let eyeDistance = hypot(right.x - left.x, right.y - left.y)
        guard eyeDistance > 12 else { return nil }
        let angle = atan2(right.y - left.y, right.x - left.x)
        let mid = CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
        let offset = CGPoint(x: nose.x - mid.x, y: nose.y - mid.y)
            .applying(CGAffineTransform(rotationAngle: -angle))
        return CGPoint(x: -offset.x / eyeDistance, y: offset.y / eyeDistance)
    }

    private static func centroid(_ region: VNFaceLandmarkRegion2D, imageSize: CGSize) -> CGPoint? {
        let points = region.pointsInImage(imageSize: imageSize)
        guard !points.isEmpty else { return nil }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }

    static func eyeOpenness(_ face: VNFaceObservation, imageWidth: Int, imageHeight: Int) -> Double? {
        guard let landmarks = face.landmarks,
              let left = landmarks.leftEye,
              let right = landmarks.rightEye else { return nil }
        // Landmark points are normalized to the face box; scale to pixels so the ratio is meaningful.
        let boxWidth = face.boundingBox.width * CGFloat(imageWidth)
        let boxHeight = face.boundingBox.height * CGFloat(imageHeight)

        func ratio(_ region: VNFaceLandmarkRegion2D) -> Double? {
            let points = region.normalizedPoints.map { CGPoint(x: $0.x * boxWidth, y: $0.y * boxHeight) }
            guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
                  let minY = points.map(\.y).min(), let maxY = points.map(\.y).max(),
                  maxX - minX > 0 else { return nil }
            return Double((maxY - minY) / (maxX - minX))
        }
        guard let l = ratio(left), let r = ratio(right) else { return nil }
        return (l + r) / 2
    }

    /// Smallest distance from `print` to any enrolled print. Lower means more similar.
    static func bestDistance(_ print: VNFeaturePrintObservation, to enrolled: [VNFeaturePrintObservation]) -> Float {
        var best = Float.greatestFiniteMagnitude
        for candidate in enrolled {
            var distance: Float = 0
            if (try? print.computeDistance(&distance, to: candidate)) != nil {
                best = min(best, distance)
            }
        }
        return best
    }
}
