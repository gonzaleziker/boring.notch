//
//  BlinkDetector.swift
//  boringNotch
//
//  Face Unlock: blink-based liveness check.
//

import Foundation

/// Detects a blink as a short dip in eye openness relative to the person's recent "eyes open" level.
/// This is the liveness check: it rejects a still photo, but NOT a replayed video.
///
/// Moving the head (or a phone held to the camera) also distorts the eye landmarks, which showed up
/// as bursts of false blinks in testing. So a dip only counts if the face stays put while the eyes close.
final class BlinkDetector {
    private var history: [(time: TimeInterval, value: Double)] = []
    private var closedAt: TimeInterval?
    private var lastCenter: CGPoint?
    private(set) var lastBlinkAt: TimeInterval?

    /// Max face movement between frames, as a fraction of face width, for a dip to count as a blink.
    private let maxMovement: CGFloat = 0.05

    /// Feed one sample. Returns true when a blink just completed.
    @discardableResult
    func add(_ value: Double, at time: TimeInterval, center: CGPoint, faceWidth: CGFloat) -> Bool {
        defer { lastCenter = center }
        if let lastCenter, faceWidth > 0,
           hypot(center.x - lastCenter.x, center.y - lastCenter.y) / faceWidth > maxMovement {
            closedAt = nil // the face moved: whatever the eyes did is not trustworthy
            return false
        }

        history.append((time, value))
        history.removeAll { time - $0.time > 3 }
        guard history.count >= 8 else { return false }

        // The 80th percentile approximates the "eyes open" level and adapts to the person and angle.
        let sorted = history.map(\.value).sorted()
        let baseline = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.8))]
        guard baseline > 0 else { return false }
        let ratio = value / baseline

        if let start = closedAt {
            if ratio > 0.8 {
                closedAt = nil
                // Real blinks last ~100-400 ms; also ignore anything faster than one or two frames' noise.
                if (0.05...0.5).contains(time - start) {
                    lastBlinkAt = time
                    return true
                }
            } else if time - start > 1.0 {
                closedAt = nil // closed too long: not a blink
            }
        } else if ratio < 0.6 {
            closedAt = time
        }
        return false
    }

    func blinked(within seconds: TimeInterval, now: TimeInterval) -> Bool {
        guard let lastBlinkAt else { return false }
        return now - lastBlinkAt <= seconds
    }
}
