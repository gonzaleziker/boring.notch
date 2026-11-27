//
//  FaceUnlockSetupView.swift
//  boringNotch
//
//  Face Unlock setup, modelled on the iPhone's Face ID setup:
//  intro → first scan → "first scan complete" → second scan → Mac password → done (→ test recognition).
//

import AppKit
import AVFoundation
import Defaults
import SwiftUI
import Vision

/// Shows the setup flow in its own window.
@MainActor
final class FaceUnlockSetupWindowController {
    static let shared = FaceUnlockSetupWindowController()
    private var window: NSWindow?
    private var model: FaceUnlockSetupModel?

    func show(test: Bool = false, passwordOnly: Bool = false) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let model = FaceUnlockSetupModel()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: FaceUnlockSetupView.size.width, height: FaceUnlockSetupView.size.height),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = String(localized: "Face Unlock")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = .black
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: FaceUnlockSetupView(model: model))
        window.center()
        model.onClose = { [weak self] in self?.close() }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak model] _ in
            model?.stopCamera()
        }
        self.window = window
        self.model = model
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if test { model.startTest() }
        if passwordOnly { model.enterPasswordOnly() }
    }

    func close() {
        window?.close()
        window = nil
        model = nil
    }
}

/// iOS dark-mode system colours.
private enum IOSColor {
    static let blue = Color(red: 10 / 255, green: 132 / 255, blue: 255 / 255)
    static let green = Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255)
    static let red = Color(red: 255 / 255, green: 69 / 255, blue: 58 / 255)
    static let secondaryText = Color(white: 0.92).opacity(0.6)
    static let field = Color(white: 0.11)
}

// MARK: - Model

final class FaceUnlockSetupModel: ObservableObject, @unchecked Sendable {
    enum Step { case welcome, scanning, firstScanComplete, password, done, testing }

    @Published var step: Step = .welcome
    @Published var hint = ""
    @Published var error: String?
    @Published var password = ""
    @Published var verifying = false
    @Published var isEnrolled = false
    @Published var enrolledCount = 0
    @Published var threshold: Float = 0

    // Scan
    @Published var scanPass = 1
    @Published var faceInFrame = false
    @Published var filledSegments: Set<Int> = []
    /// Unit vector of where the head points (screen space, y up), nil when roughly straight.
    @Published var headPointer: CGPoint?
    /// 0 when looking straight, 1 when turned far enough to fill a zone.
    @Published var headStrength: CGFloat = 0
    @Published var canFinishEarly = false

    // Live recognition test
    @Published var testFaces = 0
    @Published var testDistance: Float?
    @Published var testMatched = false
    @Published var testBlinked = false

    let camera = FaceUnlockCamera()
    private let analyzer = FaceAnalyzer()
    private let cameraControl = DispatchQueue(label: "theboringteam.boringnotch.faceunlock.setup")

    // Scanned prints waiting for the password step.
    private var firstPassPrints: [VNFeaturePrintObservation] = []
    private var pendingPrints: [VNFeaturePrintObservation] = []
    private var pendingThreshold: Float = 0

    init() { refreshEnrollment() }

    private func refreshEnrollment() {
        if let enrollment = try? FaceUnlockStore.load() {
            isEnrolled = true
            enrolledCount = enrollment.prints.count
            threshold = enrollment.threshold
        } else {
            isEnrolled = false
        }
    }

    // MARK: Scan
    //
    // First a few frontal captures, which also calibrate the person's "straight ahead" pose. Then the ring
    // is split into `segmentCount` zones: a zone is captured, and turns green, only when the head actually
    // points that way. Nothing advances while the head stays still. Like iOS, this runs twice.

    static let segmentCount = 16
    private let centerSamplesNeeded = 5
    /// Head offset (in eye-distance units) that counts as "turned" in each axis.
    private let yawNeeded: CGFloat = 0.10
    private let pitchNeeded: CGFloat = 0.08

    // Camera-queue scan state.
    private var centerPrints: [VNFeaturePrintObservation] = []
    private var centerPoses: [CGPoint] = []
    private var centerDone = false
    private var segmentPrints: [Int: VNFeaturePrintObservation] = [:]
    private var baseline = CGPoint.zero
    private var lastAnalysis = Date.distantPast
    private var lastCenterCapture = Date.distantPast
    private var scanFinished = false

    func startScan() {
        error = nil
        firstPassPrints = []
        beginPass(1, resetCalibration: true)
    }

    func startSecondScan() {
        beginPass(2, resetCalibration: false)
    }

    private func beginPass(_ pass: Int, resetCalibration: Bool) {
        withCameraAccess { [self] in
            cameraControl.async { [self] in
                if resetCalibration {
                    centerPrints = []
                    centerPoses = []
                    centerDone = false
                    baseline = .zero
                } else {
                    centerPrints = [] // already stored with the first pass
                }
                segmentPrints = [:]
                lastAnalysis = .distantPast
                lastCenterCapture = .distantPast
                scanFinished = false
            }
            scanPass = pass
            faceInFrame = false
            filledSegments = []
            headPointer = nil
            headStrength = 0
            canFinishEarly = false
            hint = "Position your face within the frame."
            step = .scanning
            startCamera { [weak self] pixelBuffer in self?.handleScanFrame(pixelBuffer) }
        }
    }

    private func handleScanFrame(_ pixelBuffer: CVPixelBuffer) {
        guard !scanFinished, Date().timeIntervalSince(lastAnalysis) > 0.08 else { return }
        lastAnalysis = Date()

        let circleHint = scanPass == 1
            ? "Move your head slowly to complete the circle."
            : "Move your head slowly to complete the circle a second time."
        var newHint = "Position your face within the frame."
        var inFrame = false
        var pointer: CGPoint?
        var strength: CGFloat = 0

        switch analyzer.analyze(pixelBuffer, wantPrint: true) {
        case .none:
            break
        case .multiple:
            newHint = "Make sure only your face is in the frame."
        case .face(let face):
            guard let pose = face.pose, let print = face.featurePrint else {
                newHint = "Move closer."
                break
            }
            inFrame = true
            let goodQuality = (face.quality ?? 1) >= 0.25

            if !centerDone {
                // Frontal: the nose is centred between the eyes horizontally.
                if abs(pose.x) < 0.06, goodQuality, Date().timeIntervalSince(lastCenterCapture) > 0.15 {
                    centerPrints.append(print)
                    centerPoses.append(pose)
                    lastCenterCapture = Date()
                    if centerPrints.count >= centerSamplesNeeded {
                        let n = CGFloat(centerPoses.count)
                        baseline = CGPoint(x: centerPoses.map(\.x).reduce(0, +) / n,
                                           y: centerPoses.map(\.y).reduce(0, +) / n)
                        centerDone = true
                    }
                }
                newHint = centerDone ? circleHint : "Position your face within the frame."
            } else {
                newHint = circleHint
                let v = CGPoint(x: (pose.x - baseline.x) / yawNeeded, y: (pose.y - baseline.y) / pitchNeeded)
                let magnitude = hypot(v.x, v.y)
                strength = min(magnitude, 1.4)
                if magnitude >= 0.2 { pointer = CGPoint(x: v.x / magnitude, y: v.y / magnitude) }
                if magnitude >= 1, magnitude <= 4, goodQuality {
                    var angle = atan2(v.y, v.x)
                    if angle < 0 { angle += 2 * .pi }
                    let segment = Int(angle / (2 * .pi / CGFloat(Self.segmentCount))) % Self.segmentCount
                    if segmentPrints[segment] == nil { segmentPrints[segment] = print }
                }
            }
        }

        let calibrated = centerDone
        let filled = Set(segmentPrints.keys)
        let finished = calibrated && filled.count >= Self.segmentCount
        if finished { scanFinished = true }
        let captured = finished ? centerPrints + Array(segmentPrints.values) : []

        DispatchQueue.main.async { [self] in
            guard step == .scanning else { return }
            faceInFrame = inFrame && calibrated
            filledSegments = filled
            headPointer = pointer
            headStrength = strength
            canFinishEarly = calibrated && filled.count >= Self.segmentCount * 3 / 4
            hint = newHint
            if finished { completePass(captured) }
        }
    }

    /// Ends the current pass with the zones captured so far (offered once 75% of the ring is filled).
    func finishScanEarly() {
        camera.queue.async { [self] in
            guard !scanFinished else { return }
            scanFinished = true
            let captured = centerPrints + Array(segmentPrints.values)
            DispatchQueue.main.async { [self] in
                filledSegments = Set(0..<Self.segmentCount)
                completePass(captured)
            }
        }
    }

    /// Like iOS: hold the full green ring for a moment, then move on.
    private func completePass(_ captured: [VNFeaturePrintObservation]) {
        headPointer = nil
        headStrength = 0
        hint = ""
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            guard step == .scanning else { return }
            stopCamera()
            if scanPass == 1 {
                firstPassPrints = captured
                step = .firstScanComplete
            } else {
                let all = firstPassPrints + captured
                pendingPrints = all
                pendingThreshold = FaceUnlockStore.suggestedThreshold(for: all)
                password = ""
                error = nil
                step = .password
            }
        }
    }

    func cancelScan() {
        stopCamera()
        firstPassPrints = []
        passwordOnly = false
        step = .welcome
    }

    /// Keeps the face scans and only (re)saves the password, e.g. when the Keychain item is missing.
    private var passwordOnly = false

    func enterPasswordOnly() {
        guard isEnrolled else { return }
        passwordOnly = true
        password = ""
        error = nil
        step = .password
    }

    // MARK: Password

    func savePassword() {
        let candidate = password
        guard !candidate.isEmpty, !verifying else { return }
        verifying = true
        error = nil
        let prints = pendingPrints
        let threshold = pendingThreshold
        Task { @MainActor [self] in
            // The helper checks the password against this account; the app keeps it in its Keychain.
            let valid = await XPCHelperClient.shared.verifyLoginPassword(candidate)
            var saveError: String?
            if valid {
                do {
                    let status = FaceUnlockPasswordStore.save(candidate)
                    guard status == errSecSuccess else {
                        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                    }
                    FaceUnlockManager.shared.passwordChanged(candidate)
                    if !passwordOnly {
                        try FaceUnlockStore.save(FaceEnrollment(prints: prints, learned: [], threshold: threshold))
                    }
                    Defaults[.faceUnlockEnabled] = true
                    NotificationCenter.default.post(name: .faceUnlockEnrollmentChanged, object: nil)
                } catch {
                    saveError = "Could not save: \(error.localizedDescription)"
                }
            }
            verifying = false
            if !valid {
                error = "Incorrect password. Try again."
                password = ""
            } else if let saveError {
                error = saveError
            } else {
                password = ""
                pendingPrints = []
                firstPassPrints = []
                refreshEnrollment()
                step = .done
            }
        }
    }

    // MARK: Test

    // Touched only on the camera queue while testing.
    private var testPrints: [VNFeaturePrintObservation] = []
    private var testThreshold: Float = 0
    private var blinks = BlinkDetector()
    private var testStart = Date()
    private var frame = 0

    func startTest() {
        error = nil
        guard let enrollment = try? FaceUnlockStore.load() else {
            error = "Face Unlock is not set up yet."
            return
        }
        withCameraAccess { [self] in
            cameraControl.async { [self] in
                testPrints = enrollment.all
                testThreshold = enrollment.threshold
                blinks = BlinkDetector()
                testStart = Date()
                frame = 0
            }
            testFaces = 0
            testDistance = nil
            testMatched = false
            testBlinked = false
            step = .testing
            startCamera { [weak self] pixelBuffer in self?.handleTestFrame(pixelBuffer) }
        }
    }

    private func handleTestFrame(_ pixelBuffer: CVPixelBuffer) {
        frame += 1
        let now = Date().timeIntervalSince(testStart)
        var faces = 0
        var distance: Float?
        switch analyzer.analyze(pixelBuffer, wantPrint: frame % 3 == 0) {
        case .none:
            faces = 0
        case .multiple(let count):
            faces = count
        case .face(let face):
            faces = 1
            if let value = face.eyeOpenness {
                blinks.add(value, at: now, center: face.center, faceWidth: face.width)
            }
            if let print = face.featurePrint {
                distance = FaceAnalyzer.bestDistance(print, to: testPrints)
            }
        }
        let blinked = blinks.blinked(within: 5, now: now)
        let threshold = testThreshold
        DispatchQueue.main.async { [self] in
            guard step == .testing else { return }
            testFaces = faces
            testBlinked = blinked
            if faces != 1 {
                testDistance = nil
                testMatched = false
            } else if let distance {
                testDistance = distance
                testMatched = distance <= threshold
            }
        }
    }

    func stopTest() {
        stopCamera()
        step = isEnrolled ? .done : .welcome
    }

    // MARK: Remove

    func remove() {
        FaceUnlockStore.delete()
        FaceUnlockPasswordStore.delete()
        Task { @MainActor in FaceUnlockManager.shared.passwordChanged(nil) }
        Defaults[.faceUnlockEnabled] = false
        NotificationCenter.default.post(name: .faceUnlockEnrollmentChanged, object: nil)
        refreshEnrollment()
        step = .welcome
    }

    /// Set by the window controller: closes the setup window.
    var onClose: (() -> Void)?

    func quit() {
        stopCamera()
        onClose?()
    }

    // MARK: Camera plumbing

    private func withCameraAccess(_ then: @escaping () -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            then()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { [self] in
                    if granted { then() } else { showCameraDenied() }
                }
            }
        default:
            showCameraDenied()
        }
    }

    private func showCameraDenied() {
        error = "Camera access is off. Turn it on in System Settings → Privacy & Security → Camera."
    }

    private func startCamera(onFrame: @escaping (CVPixelBuffer) -> Void) {
        cameraControl.async { [self] in
            camera.onFrame = onFrame
            do {
                try camera.start(uniqueID: Defaults[.faceUnlockCameraID])
            } catch {
                DispatchQueue.main.async { [self] in
                    self.error = "\(error)"
                    step = isEnrolled ? .done : .welcome
                }
            }
        }
    }

    func stopCamera() {
        cameraControl.async { [self] in
            camera.onFrame = nil
            camera.stop()
        }
    }

    func openCameraSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
    }
}

// MARK: - Views

struct FaceUnlockSetupView: View {
    static let size = CGSize(width: 420, height: 740)
    @ObservedObject var model: FaceUnlockSetupModel

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Group {
                switch model.step {
                case .welcome: WelcomeStep(model: model)
                case .scanning: ScanStep(model: model)
                case .firstScanComplete: FirstScanCompleteStep(model: model)
                case .password: PasswordStep(model: model)
                case .done: DoneStep(model: model)
                case .testing: TestStep(model: model)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 40) // room for the transparent title bar
            .padding(.bottom, 28)
            .transition(.opacity)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.3), value: model.step)
    }
}

/// iOS-style full-width blue pill button.
private struct PillButton: View {
    let title: String
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(IOSColor.blue.opacity(enabled ? 1 : 0.4), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// iOS-style plain blue text button.
private struct TextButton: View {
    let title: String
    var color: Color = IOSColor.blue
    var weight: Font.Weight = .regular
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: weight))
                .foregroundStyle(color)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ErrorText: View {
    let text: String?
    var body: some View {
        if let text {
            Text(text)
                .font(.system(size: 15))
                .foregroundStyle(IOSColor.red)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Top bar with a leading "Cancel", like the iOS setup sheets.
private struct TopBar: View {
    var cancel: (() -> Void)?
    var body: some View {
        HStack {
            if let cancel { TextButton(title: "Cancel", action: cancel) }
            Spacer()
        }
        .frame(height: 24)
    }
}

private struct WelcomeStep: View {
    @ObservedObject var model: FaceUnlockSetupModel

    var body: some View {
        VStack(spacing: 0) {
            TopBar(cancel: model.isEnrolled ? nil : { model.quit() })
            Spacer()
            Image(systemName: "faceid")
                .font(.system(size: 96, weight: .ultraLight))
                .foregroundStyle(.white)
                .padding(.bottom, 36)
            Text(model.isEnrolled ? "Face Unlock" : "How to Set Up\nFace Unlock")
                .font(.system(size: 28, weight: .bold))
                .multilineTextAlignment(.center)
                .padding(.bottom, 16)
            Text(model.isEnrolled
                 ? "Face Unlock is set up with \(model.enrolledCount) scans of your face."
                 : "First, position your face in the camera frame. Then move your head in a circle to show all the angles of your face.")
                .font(.system(size: 17))
                .foregroundStyle(IOSColor.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            ErrorText(text: model.error).padding(.top, 16)
            if model.error?.contains("Camera access") == true {
                TextButton(title: "Open Camera Settings") { model.openCameraSettings() }.padding(.top, 8)
            }
            Spacer()
            Text("Face Unlock is a convenience feature, not a security feature. Your face is stored only on this Mac. A blink check rejects photos, but a video could still unlock it, and your password always works.")
                .font(.system(size: 12))
                .foregroundStyle(IOSColor.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 20)
            if model.isEnrolled {
                PillButton(title: "Test Recognition") { model.startTest() }
                    .padding(.bottom, 14)
                HStack {
                    TextButton(title: "Reset Face Unlock", color: IOSColor.red) { model.remove() }
                    Spacer()
                    TextButton(title: "Scan Again") { model.startScan() }
                }
            } else {
                PillButton(title: "Get Started") { model.startScan() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct ScanStep: View {
    @ObservedObject var model: FaceUnlockSetupModel

    var body: some View {
        VStack(spacing: 0) {
            TopBar(cancel: { model.cancelScan() })
            Spacer().frame(height: 36)
            Text(model.hint)
                .font(.system(size: 17))
                .multilineTextAlignment(.center)
                .frame(height: 48, alignment: .top)
                .animation(.easeInOut(duration: 0.2), value: model.hint)
            Spacer()
            ZStack {
                FaceUnlockCameraPreview(session: model.camera.captureSession)
                    .frame(width: 262, height: 262)
                    .background(Color(white: 0.08))
                    .clipShape(Circle())
                TickRing(segmentCount: FaceUnlockSetupModel.segmentCount,
                         filled: model.filledSegments,
                         pointer: model.headPointer,
                         strength: model.headStrength,
                         visible: model.faceInFrame || !model.filledSegments.isEmpty)
                    .frame(width: 350, height: 350)
            }
            .frame(height: 350)
            Spacer()
            Group {
                if model.canFinishEarly && model.filledSegments.count < FaceUnlockSetupModel.segmentCount {
                    TextButton(title: "Finish Now") { model.finishScanEarly() }
                } else {
                    Color.clear
                }
            }
            .frame(height: 50)
        }
    }
}

/// The iOS-style ring: many thin ticks hugging the circle. Ticks reach outward toward where the head
/// points; a direction's ticks turn green once it has been scanned. Angles run counter-clockwise from
/// screen-right, matching the mirrored preview.
private struct TickRing: View {
    let segmentCount: Int
    let filled: Set<Int>
    let pointer: CGPoint?
    let strength: CGFloat
    let visible: Bool

    private let tickCount = 112

    var body: some View {
        Canvas { context, size in
            guard visible else { return }
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let inner: CGFloat = 140 // just outside the 262-pt preview
            let pointerAngle = pointer.map { atan2($0.y, $0.x) }

            for tick in 0..<tickCount {
                let angle = (Double(tick) + 0.5) / Double(tickCount) * 2 * .pi
                let segment = Int(angle / (2 * .pi) * Double(segmentCount)) % segmentCount
                let isFilled = filled.contains(segment)

                // Reach toward the head direction with a smooth falloff to the neighbours.
                var reach: CGFloat = 0
                if let pointerAngle {
                    var delta = abs(angle - pointerAngle).truncatingRemainder(dividingBy: 2 * .pi)
                    if delta > .pi { delta = 2 * .pi - delta }
                    reach = strength * CGFloat(exp(-pow(delta / 0.45, 2)))
                }
                let length = 12 + reach * 18
                let direction = CGPoint(x: cos(angle), y: -sin(angle)) // canvas y points down
                var path = Path()
                path.move(to: CGPoint(x: center.x + direction.x * inner, y: center.y + direction.y * inner))
                path.addLine(to: CGPoint(x: center.x + direction.x * (inner + length),
                                         y: center.y + direction.y * (inner + length)))
                let color: Color = isFilled ? IOSColor.green : Color.white.opacity(0.28 + 0.5 * Double(reach))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            }
        }
        .animation(.easeOut(duration: 0.15), value: filled)
    }
}

private struct FirstScanCompleteStep: View {
    @ObservedObject var model: FaceUnlockSetupModel

    var body: some View {
        VStack(spacing: 0) {
            TopBar(cancel: { model.cancelScan() })
            Spacer().frame(height: 36)
            Text("First Face Unlock scan complete.")
                .font(.system(size: 17))
                .multilineTextAlignment(.center)
                .frame(height: 48, alignment: .top)
            Spacer()
            ZStack {
                Circle()
                    .fill(Color(white: 0.08))
                    .frame(width: 262, height: 262)
                Image(systemName: "faceid")
                    .font(.system(size: 110, weight: .ultraLight))
                    .foregroundStyle(.white)
                TickRing(segmentCount: FaceUnlockSetupModel.segmentCount, filled: Set(0..<FaceUnlockSetupModel.segmentCount),
                         pointer: nil, strength: 0, visible: true)
                    .frame(width: 350, height: 350)
            }
            .frame(height: 350)
            Spacer()
            PillButton(title: "Continue") { model.startSecondScan() }
                .keyboardShortcut(.defaultAction)
        }
    }
}

private struct PasswordStep: View {
    @ObservedObject var model: FaceUnlockSetupModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            TopBar(cancel: { model.cancelScan() })
            Spacer()
            Image(systemName: "lock.fill")
                .font(.system(size: 56))
                .padding(.bottom, 28)
            Text("Enter Mac Password")
                .font(.system(size: 28, weight: .bold))
                .padding(.bottom, 14)
            Text("Face Unlock types this password on the lock screen when it recognizes you. It's checked against “\(NSUserName())” and stored in your Keychain.")
                .font(.system(size: 17))
                .foregroundStyle(IOSColor.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 28)

            SecureField("Password", text: $model.password)
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .padding(.horizontal, 16)
                .frame(height: 50)
                .background(IOSColor.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .focused($focused)
                .onSubmit { model.savePassword() }
                .disabled(model.verifying)

            ErrorText(text: model.error).padding(.top, 12)
            Spacer()
            ZStack {
                PillButton(title: model.verifying ? "" : "Continue",
                           enabled: !model.password.isEmpty && !model.verifying) { model.savePassword() }
                    .keyboardShortcut(.defaultAction)
                if model.verifying { ProgressView().controlSize(.small).tint(.white) }
            }
        }
        .onAppear { focused = true }
    }
}

private struct DoneStep: View {
    @ObservedObject var model: FaceUnlockSetupModel

    var body: some View {
        VStack(spacing: 0) {
            TopBar()
            Spacer()
            ZStack {
                Image(systemName: "faceid")
                    .font(.system(size: 96, weight: .ultraLight))
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.white, IOSColor.green)
                    .background(Circle().fill(.black).padding(-3))
                    .offset(x: 46, y: 46)
            }
            .padding(.bottom, 36)
            Text("Face Unlock is now set up.")
                .font(.system(size: 28, weight: .bold))
                .multilineTextAlignment(.center)
                .padding(.bottom, 14)
            Text("\(model.enrolledCount) scans of your face are saved on this Mac.")
                .font(.system(size: 17))
                .foregroundStyle(IOSColor.secondaryText)
                .multilineTextAlignment(.center)
            ErrorText(text: model.error).padding(.top, 12)
            Spacer()
            PillButton(title: "Done") { model.quit() }
                .keyboardShortcut(.defaultAction)
                .padding(.bottom, 14)
            TextButton(title: "Test Recognition") { model.startTest() }
        }
    }
}

private struct TestStep: View {
    @ObservedObject var model: FaceUnlockSetupModel

    private var recognized: Bool { model.testFaces == 1 && model.testMatched }

    private var title: String {
        switch model.testFaces {
        case 0: return "Position your face within the frame."
        case 1: return model.testDistance == nil ? "Checking…" : (model.testMatched ? "Recognized" : "Not Recognized")
        default: return "More than one face"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TopBar(cancel: { model.stopTest() })
            Spacer().frame(height: 36)
            Text(title)
                .font(.system(size: 17, weight: model.testFaces == 1 ? .semibold : .regular))
                .foregroundStyle(recognized ? IOSColor.green : .white)
                .frame(height: 48, alignment: .top)
            Spacer()
            ZStack {
                FaceUnlockCameraPreview(session: model.camera.captureSession)
                    .frame(width: 262, height: 262)
                    .background(Color(white: 0.08))
                    .clipShape(Circle())
                Circle()
                    .stroke(recognized ? IOSColor.green : Color.white.opacity(0.25), lineWidth: 4)
                    .frame(width: 284, height: 284)
                    .animation(.easeInOut(duration: 0.2), value: recognized)
            }
            .frame(height: 350)
            Spacer()
            VStack(spacing: 6) {
                Text("Distance \(model.testDistance.map { String(format: "%.3f", $0) } ?? "–")  ·  needs ≤ \(String(format: "%.3f", model.threshold))")
                Label(model.testBlinked ? "Blink seen" : "Blink to prove you're live",
                      systemImage: model.testBlinked ? "eye.fill" : "eye")
            }
            .font(.system(size: 13).monospacedDigit())
            .foregroundStyle(IOSColor.secondaryText)
            .frame(height: 50)
        }
    }
}

/// Mirrored live camera preview.
private struct FaceUnlockCameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> PreviewView {
        PreviewView(session: session)
    }

    func updateNSView(_ nsView: PreviewView, context: Context) {}

    final class PreviewView: NSView {
        private let previewLayer: AVCaptureVideoPreviewLayer

        init(session: AVCaptureSession) {
            previewLayer = AVCaptureVideoPreviewLayer(session: session)
            previewLayer.videoGravity = .resizeAspectFill
            super.init(frame: .zero)
            layer = previewLayer
            wantsLayer = true
            // The preview connection only exists once the session runs; mirror it then, like FaceTime.
            NotificationCenter.default.addObserver(self, selector: #selector(sessionStarted),
                                                   name: AVCaptureSession.didStartRunningNotification, object: session)
            sessionStarted()
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        @objc private func sessionStarted() {
            DispatchQueue.main.async { [previewLayer] in
                if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = true
                }
            }
        }
    }
}

