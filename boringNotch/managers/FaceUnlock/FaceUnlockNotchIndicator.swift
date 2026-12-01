//
//  FaceUnlockNotchIndicator.swift
//  boringNotch
//
//  Face Unlock: a Face ID–style animation that grows out of the notch on the lock screen,
//  like the iPhone's Dynamic Island. The face "looks around" while scanning, turns into a
//  checkmark when recognized, and shakes when not.
//

import AppKit
import Combine
import Defaults
import os
import SwiftUI

private let logger = Logger(subsystem: "theboringteam.boringnotch", category: "FaceUnlock")

/// The island's window. Never let AppKit push it down off the top edge (it does that to keep
/// windows clear of the menu bar), or a gap opens between the notch and the island.
final class FaceUnlockIslandWindow: BoringNotchSkyLightWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
final class FaceUnlockNotchIndicator {
    static let shared = FaceUnlockNotchIndicator()

    private let model = FaceUnlockNotchModel()
    private var window: FaceUnlockIslandWindow?
    private var cancellable: AnyCancellable?
    private var screenObservers: [NSObjectProtocol] = []
    private var hideWork: DispatchWorkItem?

    private init() {}

    func start() {
        guard cancellable == nil else { return }
        let manager = FaceUnlockManager.shared
        cancellable = manager.$state.combineLatest(manager.$faceInView)
            .map { state, faceInView in Update(state: state, faceInView: faceInView) }
            .removeDuplicates()
            .sink { [weak self] update in self?.update(for: update.state, faceInView: update.faceInView) }

        // Opening the lid wakes the display while the screen is still being reconfigured; the
        // geometry at that moment can be stale. Re-place the island whenever the screen changes.
        let repositionIfVisible: (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.repositionIfVisible() }
        }
        screenObservers = [
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                   object: nil, queue: .main, using: repositionIfVisible),
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                                              object: nil, queue: .main, using: repositionIfVisible),
        ]
    }

    private func repositionIfVisible() {
        guard let window, window.isVisible else { return }
        position(window)
        correctServerPlacement(of: window)
    }

    /// AppKit can believe the window is at the top of the screen while the window server shows it
    /// lower (seen after the Mac sleeps for a while and the lid is opened). Ask the window server
    /// where the window really is and put it back if it was moved.
    private func correctServerPlacement(of window: NSWindow) {
        guard let actual = Self.serverBounds(of: window),
              let primary = NSScreen.screens.first else { return }
        // Window-server coordinates are top-left based, measured from the primary screen's top.
        let expected = CGRect(x: window.frame.minX,
                              y: primary.frame.maxY - window.frame.maxY,
                              width: window.frame.width, height: window.frame.height)
        // The window server reports the bounds a few points inset from the frame; only a real
        // displacement (the island dropping below the notch) needs fixing.
        guard abs(actual.midX - expected.midX) > 4 || abs(actual.minY - expected.minY) > 4 else { return }
        logger.notice("Island was at \(NSStringFromRect(actual), privacy: .public) instead of \(NSStringFromRect(expected), privacy: .public); moving it back")
        let frame = window.frame
        window.setFrame(frame.offsetBy(dx: 0, dy: -1), display: false)
        window.setFrame(frame, display: true)
    }

    private static func serverBounds(of window: NSWindow) -> CGRect? {
        guard window.windowNumber > 0,
              let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber))
                as? [[String: Any]],
              let bounds = info.first?[kCGWindowBounds as String] as? NSDictionary
        else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }

    private struct Update: Equatable {
        let state: FaceUnlockManager.State
        let faceInView: Bool
    }

    private func update(for state: FaceUnlockManager.State, faceInView: Bool) {
        guard Defaults[.faceUnlockShowInNotch] || state == .idle else { return }
        switch state {
        case .scanning:
            show(faceInView ? .analyzing : .searching)
        case .recognized:
            show(.recognized)
        case .notRecognized:
            show(.notRecognized)
            scheduleHide(after: 1.4)
        case .idle:
            // Let a checkmark be seen before the island closes.
            scheduleHide(after: model.phase == .recognized ? 0.7 : 0)
        }
    }

    private func show(_ phase: FaceUnlockNotchModel.Phase) {
        hideWork?.cancel()
        let window = self.window ?? makeWindow()
        position(window)
        if !window.isVisible {
            window.orderFrontRegardless()
            window.enableSkyLight() // above the lock screen
            correctServerPlacement(of: window)
            // The screen may still be settling after a wake; check the placement again shortly.
            for delay in [0.1, 0.3, 0.8, 1.6, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.repositionIfVisible() }
            }
        }
        // Open the island a beat after the window appears, so the growth animates.
        DispatchQueue.main.async { [model] in
            withAnimation(.spring(response: 0.45, dampingFraction: 0.78)) {
                model.phase = phase
            }
        }
    }

    private func scheduleHide(after delay: TimeInterval) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                self.model.phase = .hidden
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.model.phase == .hidden, let window = self.window else { return }
                window.disableSkyLight()
                window.orderOut(nil)
                // Start from a fresh window next time: one kept across sleep can come back misplaced.
                window.close()
                self.window = nil
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func makeWindow() -> FaceUnlockIslandWindow {
        let window = FaceUnlockIslandWindow(
            contentRect: NSRect(origin: .zero, size: FaceUnlockNotchView.windowSize),
            styleMask: [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow],
            backing: .buffered,
            defer: false
        )
        window.ignoresMouseEvents = true
        let hostingView = NSHostingView(rootView: FaceUnlockNotchView(model: model))
        // The window overlaps the notch, so macOS gives it a top safe-area inset. If SwiftUI honored
        // it, the island would be pushed down by the notch height, leaving a gap (it happened on
        // some lid opens, when the inset was computed while the display was waking).
        hostingView.safeAreaRegions = []
        window.contentView = hostingView
        self.window = window
        return window
    }

    /// Centers the window under the notch of the built-in display (or the top of the main screen).
    private func position(_ window: NSWindow) {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
        var notch = CGSize(width: 185, height: NSStatusBar.system.thickness)
        if let left = screen.auxiliaryTopLeftArea?.width, let right = screen.auxiliaryTopRightArea?.width {
            notch.width = screen.frame.width - left - right
        }
        if screen.safeAreaInsets.top > 0 { notch.height = screen.safeAreaInsets.top }
        model.notchSize = notch

        let size = FaceUnlockNotchView.windowSize
        let frame = NSRect(x: screen.frame.midX - size.width / 2,
                           y: screen.frame.maxY - size.height,
                           width: size.width, height: size.height)
        guard window.frame != frame else { return }
        window.setFrame(frame, display: true)
        logger.notice("Island placed at \(NSStringFromRect(window.frame), privacy: .public) on screen \(NSStringFromRect(screen.frame), privacy: .public), notch \(NSStringFromSize(notch), privacy: .public)")
    }
}

final class FaceUnlockNotchModel: ObservableObject {
    enum Phase { case hidden, searching, analyzing, recognized, notRecognized }

    @Published var phase: Phase = .hidden
    @Published var notchSize = CGSize(width: 185, height: 32)
}

// MARK: - Views

struct FaceUnlockNotchView: View {
    static let windowSize = CGSize(width: 320, height: 160)
    @ObservedObject var model: FaceUnlockNotchModel

    /// NotchShape curves its top corners inward ("ears"), so its body is `2 * topCornerRadius` narrower
    /// than its frame. Adding that back makes the black island exactly as wide as the real notch.
    private static let earRadius: CGFloat = 6

    private var isOpen: Bool { model.phase != .hidden }
    private var islandWidth: CGFloat { model.notchSize.width + 2 * Self.earRadius }
    private var islandHeight: CGFloat { isOpen ? model.notchSize.height + 74 : model.notchSize.height }

    var body: some View {
        ZStack(alignment: .bottom) {
            NotchShape(topCornerRadius: Self.earRadius, bottomCornerRadius: isOpen ? 28 : 12)
                .fill(.black)
            FaceIDGlyph(phase: model.phase)
                .frame(width: 46, height: 46)
                .padding(.bottom, 16)
                .opacity(isOpen ? 1 : 0)
                .scaleEffect(isOpen ? 1 : 0.4, anchor: .top)
        }
        .frame(width: islandWidth, height: islandHeight)
        .opacity(isOpen ? 1 : 0)
        .frame(width: Self.windowSize.width, height: Self.windowSize.height, alignment: .top)
        .ignoresSafeArea()
    }
}

/// Face ID–style glyph. Searching: a green face that blinks. Face found: the corners close into a
/// spinning circle. Recognized: a checkmark inside the circle. Not recognized: red, with a shake.
struct FaceIDGlyph: View {
    let phase: FaceUnlockNotchModel.Phase
    @State private var shake: CGFloat = 0
    @State private var ring: CGFloat = 0          // 0 = corner brackets, 1 = closed circle
    @State private var checkProgress: CGFloat = 0

    private static let green = Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255)
    private static let red = Color(red: 255 / 255, green: 69 / 255, blue: 58 / 255)
    private var tint: Color { phase == .notRecognized ? Self.red : Self.green }

    var body: some View {
        TimelineView(.animation(paused: phase != .searching && phase != .analyzing)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let stroke = StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
            ZStack {
                // Brackets and face: shown while searching or when not recognized.
                ZStack {
                    FaceIDCorners().stroke(tint, style: stroke)
                    FaceIDFace(lookX: 0, lookY: 0, frown: phase == .notRecognized)
                        .stroke(tint, style: stroke)
                        .padding(9)
                }
                .opacity(1 - ring)
                .scaleEffect(1 - 0.18 * ring)
                // Searching: blink like the iPhone glyph waiting for a face.
                .opacity(phase == .searching ? 0.45 + 0.55 * (0.5 + 0.5 * cos(t * 2 * .pi * 0.9)) : 1)

                // The corners close into a circle once a face is in view.
                Circle()
                    .trim(from: 0, to: ring)
                    .stroke(tint.opacity(phase == .analyzing ? 0.35 : 1), style: stroke)
                    .rotationEffect(.degrees(-90))
                    .padding(3)
                if phase == .analyzing {
                    // A bright arc spins around the circle while the face is being checked.
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(tint, style: stroke)
                        .rotationEffect(.radians(t * 2 * .pi * 1.1))
                        .padding(3)
                        .opacity(ring)
                }
                if phase == .recognized {
                    CheckmarkShape()
                        .trim(from: 0, to: checkProgress)
                        .stroke(tint, style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                        .padding(14)
                }
            }
        }
        .offset(x: shake)
        .onAppear { apply(phase, animated: false) }
        .onChange(of: phase) { _, newPhase in apply(newPhase, animated: true) }
    }

    private func apply(_ phase: FaceUnlockNotchModel.Phase, animated: Bool) {
        let target: CGFloat = (phase == .analyzing || phase == .recognized) ? 1 : 0
        if animated {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { ring = target }
        } else {
            ring = target
        }
        switch phase {
        case .recognized:
            if animated {
                checkProgress = 0
                withAnimation(.easeOut(duration: 0.3).delay(0.15)) { checkProgress = 1 }
            } else {
                checkProgress = 1
            }
        case .notRecognized:
            if animated { shakeOnce() }
        default:
            break
        }
    }

    /// The iPhone's "no" shake.
    private func shakeOnce() {
        let steps: [CGFloat] = [-9, 8, -6, 4, -2, 0]
        for (index, value) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06 * Double(index)) {
                withAnimation(.easeInOut(duration: 0.06)) { shake = value }
            }
        }
    }
}

/// Four rounded corner brackets.
struct FaceIDCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let arm = rect.width * 0.28
        let radius = rect.width * 0.16
        var path = Path()
        // Top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + radius, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))
        // Top-right
        path.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + arm))
        // Bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
        // Bottom-left
        path.move(to: CGPoint(x: rect.minX + arm, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - radius), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - arm))
        return path
    }
}

/// Eyes, nose and mouth. `lookX`/`lookY` (-1...1) shift the features as if the face looks around.
struct FaceIDFace: Shape {
    var lookX: CGFloat
    var lookY: CGFloat
    var frown: Bool

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let dx = lookX * w * 0.08, dy = -lookY * h * 0.06
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * w + dx, y: rect.minY + y * h + dy) }
        var path = Path()
        // Eyes
        path.move(to: p(0.22, 0.16)); path.addLine(to: p(0.22, 0.32))
        path.move(to: p(0.78, 0.16)); path.addLine(to: p(0.78, 0.32))
        // Nose
        path.move(to: p(0.5, 0.16)); path.addLine(to: p(0.5, 0.54))
        path.addQuadCurve(to: p(0.4, 0.6), control: p(0.5, 0.6))
        // Mouth
        if frown {
            path.move(to: p(0.26, 0.84)); path.addLine(to: p(0.74, 0.84))
        } else {
            path.move(to: p(0.2, 0.76))
            path.addQuadCurve(to: p(0.8, 0.76), control: p(0.5, 0.98))
        }
        return path
    }
}

struct CheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.minY + rect.height * 0.55))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.4, y: rect.minY + rect.height * 0.82))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.9, y: rect.minY + rect.height * 0.2))
        return path
    }
}
