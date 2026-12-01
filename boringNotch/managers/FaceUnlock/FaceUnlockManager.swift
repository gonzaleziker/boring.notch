//
//  FaceUnlockManager.swift
//  boringNotch
//
//  Face Unlock: while the screen is locked, look for the enrolled face and, once it's
//  recognized and has blinked, ask the XPC helper to type the login password.
//
//  macOS has no API for third-party lock-screen authentication, so this is a convenience
//  feature, not a security one: the password always works, and a video of the owner
//  could fool it. Everything runs on this Mac.
//

import AppKit
import Defaults
import IOKit.pwr_mgt
import os
import Vision

private let logger = Logger(subsystem: "theboringteam.boringnotch", category: "FaceUnlock")

extension Notification.Name {
    /// Posted when the enrollment is created, changed or removed.
    static let faceUnlockEnrollmentChanged = Notification.Name("faceUnlockEnrollmentChanged")
}

@MainActor
final class FaceUnlockManager: ObservableObject {
    static let shared = FaceUnlockManager()

    enum State: Equatable {
        case idle
        case scanning
        case recognized
        case notRecognized
    }

    @Published private(set) var state: State = .idle
    /// True while scanning and exactly one face is in front of the camera (drives the notch animation).
    @Published private(set) var faceInView = false

    private let camera = FaceUnlockCamera()
    /// Starting and stopping a capture session blocks, so it never runs on the main thread.
    private let cameraControl = DispatchQueue(label: "theboringteam.boringnotch.faceunlock.control")
    private var session: FaceScanSession?
    private var isLocked = false
    private var scanGeneration = 0
    private var displayAssertion: IOPMAssertionID = 0
    private var wakeObservers: [NSObjectProtocol] = []
    /// Prints that almost matched during the last scan; kept until we know who unlocked.
    private var pendingNearMisses: [VNFeaturePrintObservation] = []
    private var lastScanEndedAt: Date?
    /// Read once while the user is at the desktop (where a Keychain prompt can be answered) and kept
    /// in memory, so unlocking never waits on the Keychain from the lock screen.
    private var cachedPassword: String?

    private init() {}

    /// Loads the password into memory. May show a Keychain prompt, so call it while unlocked.
    func preloadPassword() {
        guard FaceUnlockPasswordStore.exists else {
            cachedPassword = nil
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let password = FaceUnlockPasswordStore.load(allowUI: true)
            Task { @MainActor in
                self.cachedPassword = password
                if password == nil { logger.error("Could not read the Face Unlock password from the Keychain") }
            }
        }
    }

    /// Called after setup saves a new password, or with nil after a reset.
    func passwordChanged(_ password: String?) {
        cachedPassword = password
    }

    /// Call once at launch.
    func start() {
        guard wakeObservers.isEmpty else { return }
        FaceUnlockNotchIndicator.shared.start()
        if Defaults[.faceUnlockEnabled] { preloadPassword() }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            wakeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.displayWoke() }
            })
        }
    }

    // MARK: Lock state

    func screenLocked() {
        isLocked = true
        pendingNearMisses = []
        scheduleScan(after: 1, reason: "locked")
    }

    func screenUnlocked() {
        isLocked = false
        let unlockedByUs = state == .recognized
        let wasScanning = state == .scanning
        stopScan(newState: .idle)

        // The owner typed the password right after a scan that almost recognized them:
        // remember those frames so this lighting works next time (like Face ID does).
        let recentScan = wasScanning || (lastScanEndedAt.map { Date().timeIntervalSince($0) < 20 } ?? false)
        if !unlockedByUs, recentScan, !pendingNearMisses.isEmpty {
            logger.info("Learning \(self.pendingNearMisses.count) near-miss prints after a manual unlock")
            FaceUnlockStore.learn(pendingNearMisses)
        }
        pendingNearMisses = []
    }

    private func displayWoke() {
        guard isLocked, state != .scanning, state != .recognized else { return }
        // Waking within the "require password after…" grace period unlocks on its own; give macOS
        // a moment to say so before turning the camera on.
        scheduleScan(after: 1, reason: "display woke")
    }

    /// macOS posts "screen is locked" as soon as the display sleeps, even when the password is only
    /// required after a delay. Only scan when the display is on and the session really is locked.
    private var shouldScanNow: Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            logger.notice("Not scanning: the display is asleep")
            return false
        }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        let flag = session["CGSSessionScreenIsLocked"]
        let locked = (flag as? Bool) == true || (flag as? Int) == 1
        if !locked { logger.notice("Not scanning: no password is required yet") }
        return locked
    }

    // MARK: Scanning

    private var isAvailable: Bool {
        Defaults[.faceUnlockEnabled] && FaceUnlockStore.isEnrolled
    }

    private func scheduleScan(after delay: TimeInterval, reason: String) {
        guard isAvailable else { return }
        scanGeneration += 1
        let generation = scanGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isLocked, self.scanGeneration == generation, self.shouldScanNow else { return }
            self.startScan(reason: reason)
        }
    }

    private func startScan(reason: String) {
        guard state != .scanning, let enrollment = try? FaceUnlockStore.load() else { return }
        let session = FaceScanSession(enrollment: enrollment, requireBlink: Defaults[.faceUnlockRequireBlink])
        self.session = session
        state = .scanning
        scanGeneration += 1
        let generation = scanGeneration
        logger.info("Scanning (\(reason, privacy: .public)), threshold \(enrollment.threshold)")

        IOPMAssertionCreateWithName("PreventUserIdleDisplaySleep" as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "Face Unlock is looking for you" as CFString, &displayAssertion)

        let cameraID = Defaults[.faceUnlockCameraID]
        cameraControl.async { [camera] in
            session.onFaceInView = { inView in
                Task { @MainActor [weak self] in
                    guard let self, self.scanGeneration == generation else { return }
                    self.faceInView = inView
                }
            }
            camera.onFrame = { pixelBuffer in
                guard let match = session.process(pixelBuffer) else { return }
                Task { @MainActor [weak self] in self?.recognized(match, generation: generation) }
            }
            do {
                try camera.start(uniqueID: cameraID)
            } catch {
                logger.error("Camera failed: \(error.localizedDescription, privacy: .public)")
                Task { @MainActor [weak self] in self?.stopScan(newState: .idle) }
            }
        }

        let duration = max(5, Defaults[.faceUnlockScanDuration])
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.scanGeneration == generation, self.state == .scanning else { return }
            logger.info("No match within \(Int(duration))s")
            self.stopScan(newState: .notRecognized)
            self.resetToIdle(after: 2, generation: self.scanGeneration)
        }
    }

    private func recognized(_ match: FaceScanSession.Match, generation: Int) {
        guard scanGeneration == generation, state == .scanning, isLocked else { return }
        logger.info("Recognized (distance \(match.distance)); unlocking")
        let threshold = session?.enrollment.threshold ?? 0
        stopScan(newState: .recognized)
        // Unusual-but-accepted frames teach the most about new conditions.
        if match.distance > threshold * 0.6 {
            FaceUnlockStore.learn([match.print])
        }
        pendingNearMisses = []
        let current = scanGeneration
        let password = cachedPassword ?? FaceUnlockPasswordStore.load()
        if password == nil { logger.error("No Face Unlock password in the Keychain") }
        Task {
            guard let password else {
                self.typingFailed(generation: current)
                return
            }
            // Burst first: the whole password lands at once, so it looks like Face Unlock alone opened the Mac.
            guard await XPCHelperClient.shared.typeLockScreenPassword(password, burst: true) else {
                self.typingFailed(generation: current)
                return
            }
            try? await Task.sleep(for: .seconds(2.5))
            guard self.scanGeneration == current, self.isLocked, self.state == .recognized else { return }
            // Still locked: the field may not take multi-character key events. Type it key by key.
            logger.info("Still locked after burst typing; typing key by key")
            _ = await XPCHelperClient.shared.typeLockScreenPassword(password, burst: false)
            try? await Task.sleep(for: .seconds(5))
            guard self.scanGeneration == current, self.isLocked, self.state == .recognized else { return }
            logger.error("Still locked after typing the password")
            self.state = .idle
        }
    }

    private func typingFailed(generation: Int) {
        guard scanGeneration == generation, isLocked else { return }
        logger.error("The password was not typed (Accessibility off, no password saved, or not locked)")
        state = .notRecognized
        resetToIdle(after: 2, generation: generation)
    }

    private func stopScan(newState: State) {
        scanGeneration += 1
        if let session {
            pendingNearMisses = session.nearMisses
            lastScanEndedAt = Date()
        }
        session = nil
        faceInView = false
        state = newState
        if displayAssertion != 0 {
            IOPMAssertionRelease(displayAssertion)
            displayAssertion = 0
        }
        cameraControl.async { [camera] in
            camera.onFrame = nil
            if camera.isRunning { camera.stop() }
        }
    }

    private func resetToIdle(after delay: TimeInterval, generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.scanGeneration == generation, self.state == .notRecognized else { return }
            self.state = .idle
        }
    }
}

/// Per-scan recognition state. Touched only on the camera queue.
final class FaceScanSession: @unchecked Sendable {
    struct Match {
        let print: VNFeaturePrintObservation
        let distance: Float
    }

    let enrollment: FaceEnrollment
    private let prints: [VNFeaturePrintObservation]
    private let requireBlink: Bool
    private let analyzer = FaceAnalyzer()
    private let blinks = BlinkDetector()
    private let start = Date()
    private var frame = 0
    private var matchesInRow = 0
    private var done = false
    private let lock = NSLock()
    private var _nearMisses: [VNFeaturePrintObservation] = []

    /// Frames of a single, live face that came close to the threshold.
    var nearMisses: [VNFeaturePrintObservation] {
        lock.withLock { _nearMisses }
    }

    init(enrollment: FaceEnrollment, requireBlink: Bool) {
        self.enrollment = enrollment
        self.prints = enrollment.all
        self.requireBlink = requireBlink
    }

    /// Returns a match once one face has matched 3 prints in a row and (if required) blinked in the last 5 s.
    /// Called on the camera queue when a single face appears or has been gone for a moment.
    var onFaceInView: ((Bool) -> Void)?
    private var lastFaceAt: TimeInterval = -1
    private var reportedFaceInView = false

    private func updateFaceInView(_ faceNow: Bool, at now: TimeInterval) {
        if faceNow { lastFaceAt = now }
        // A short grace period so one missed detection doesn't flicker the animation.
        let inView = lastFaceAt >= 0 && now - lastFaceAt < 0.6
        if inView != reportedFaceInView {
            reportedFaceInView = inView
            onFaceInView?(inView)
        }
    }

    func process(_ pixelBuffer: CVPixelBuffer) -> Match? {
        guard !done else { return nil }
        frame += 1
        let now = Date().timeIntervalSince(start)
        var matched: Match?
        let analysis = analyzer.analyze(pixelBuffer, wantPrint: frame % 3 == 0)
        if case .face = analysis { updateFaceInView(true, at: now) } else { updateFaceInView(false, at: now) }
        switch analysis {
        case .none:
            matchesInRow = 0
        case .multiple:
            matchesInRow = 0 // never unlock with someone else in frame
        case .face(let face):
            if let value = face.eyeOpenness {
                blinks.add(value, at: now, center: face.center, faceWidth: face.width)
            }
            if let print = face.featurePrint {
                let distance = FaceAnalyzer.bestDistance(print, to: prints)
                if distance <= enrollment.threshold {
                    matchesInRow += 1
                    matched = Match(print: print, distance: distance)
                } else {
                    matchesInRow = 0
                    if distance <= enrollment.threshold * 1.35, blinks.blinked(within: 10, now: now) {
                        lock.withLock { _nearMisses = Array((_nearMisses + [print]).suffix(5)) }
                    }
                }
            }
        }
        let live = !requireBlink || blinks.blinked(within: 5, now: now)
        guard matchesInRow >= 3, live, let matched else { return nil }
        done = true
        return matched
    }
}
