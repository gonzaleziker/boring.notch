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
import SwiftUI

@MainActor
final class FaceUnlockNotchIndicator {
    static let shared = FaceUnlockNotchIndicator()

    private let model = FaceUnlockNotchModel()
    private var window: BoringNotchSkyLightWindow?
    private var cancellable: AnyCancellable?
    private var hideWork: DispatchWorkItem?

    private init() {}

    func start() {
        guard cancellable == nil else { return }
        cancellable = FaceUnlockManager.shared.$state
            .removeDuplicates()
            .sink { [weak self] state in self?.update(for: state) }
    }

    private func update(for state: FaceUnlockManager.State) {
        guard Defaults[.faceUnlockShowInNotch] || state == .idle else { return }
        switch state {
        case .scanning:
            show(.scanning)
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
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func makeWindow() -> BoringNotchSkyLightWindow {
        let window = BoringNotchSkyLightWindow(
            contentRect: NSRect(origin: .zero, size: FaceUnlockNotchView.windowSize),
            styleMask: [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow],
            backing: .buffered,
            defer: false
        )
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: FaceUnlockNotchView(model: model))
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
        window.setFrame(NSRect(x: screen.frame.midX - size.width / 2,
                               y: screen.frame.maxY - size.height,
                               width: size.width, height: size.height), display: true)
    }
}

final class FaceUnlockNotchModel: ObservableObject {
    enum Phase { case hidden, scanning, recognized, notRecognized }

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
    }
}

/// Face ID–style glyph: four corner brackets around a simple face.
struct FaceIDGlyph: View {
    let phase: FaceUnlockNotchModel.Phase
    @State private var shake: CGFloat = 0
    @State private var checkProgress: CGFloat = 0

    private var tint: Color {
        switch phase {
        case .recognized: Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255)
        case .notRecognized: Color(red: 255 / 255, green: 69 / 255, blue: 58 / 255)
        default: .white
        }
    }

    var body: some View {
        TimelineView(.animation(paused: phase != .scanning)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            ZStack {
                FaceIDCorners()
                    .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    .scaleEffect(phase == .scanning ? 1 + 0.05 * sin(t * 4) : (phase == .recognized ? 0.9 : 1))

                if phase == .recognized {
                    CheckmarkShape()
                        .trim(from: 0, to: checkProgress)
                        .stroke(tint, style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                        .padding(13)
                } else {
                    FaceIDFace(lookX: phase == .scanning ? CGFloat(sin(t * 2.2)) : 0,
                               lookY: phase == .scanning ? CGFloat(sin(t * 1.4 + 1)) * 0.6 : 0,
                               frown: phase == .notRecognized)
                        .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                        .padding(9)
                        .transition(.opacity)
                }
            }
        }
        .offset(x: shake)
        .animation(.easeInOut(duration: 0.25), value: phase)
        .onAppear { if phase == .recognized { checkProgress = 1 } }
        .onChange(of: phase) { _, newPhase in
            switch newPhase {
            case .recognized:
                checkProgress = 0
                withAnimation(.easeOut(duration: 0.35).delay(0.1)) { checkProgress = 1 }
            case .notRecognized:
                shakeOnce()
            default:
                break
            }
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
