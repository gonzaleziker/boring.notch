//
//  FaceUnlockSettingsView.swift
//  boringNotch
//
//  Settings for Face Unlock: unlock the Mac by looking at the webcam.
//

import AVFoundation
import Defaults
import SwiftUI

struct FaceUnlockSettingsView: View {
    @Default(.faceUnlockEnabled) private var enabled
    @Default(.faceUnlockCameraID) private var cameraID
    @Default(.faceUnlockRequireBlink) private var requireBlink
    @Default(.faceUnlockScanDuration) private var scanDuration
    @Default(.faceUnlockShowInNotch) private var showInNotch

    @State private var enrolledScans: Int?
    @State private var learnedScans = 0
    @State private var hasPassword = false
    @State private var accessibilityGranted = false
    @State private var cameras: [AVCaptureDevice] = []
    @State private var cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)

    private var isSetUp: Bool { enrolledScans != nil && hasPassword }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "faceid")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(isSetUp ? Color.effectiveAccent : .secondary)
                        .frame(width: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(isSetUp ? "Face Unlock is set up" : "Face Unlock is not set up")
                            .font(.headline)
                        Text(statusDetail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if enrolledScans != nil && !hasPassword {
                        Button("Enter Password…") {
                            FaceUnlockSetupWindowController.shared.show(passwordOnly: true)
                        }
                    }
                    Button(isSetUp ? "Scan Again…" : "Set Up…") {
                        FaceUnlockSetupWindowController.shared.show()
                    }
                }
                .padding(.vertical, 4)

                Toggle("Unlock with Face Unlock", isOn: $enabled)
                    .disabled(!isSetUp)

                if isSetUp {
                    HStack {
                        Button("Test Recognition…") {
                            FaceUnlockSetupWindowController.shared.show(test: true)
                        }
                        Spacer()
                        Button("Reset Face Unlock", role: .destructive) { reset() }
                    }
                }
            } header: {
                Text("Face Unlock")
            } footer: {
                Text("When your Mac locks or its screen wakes, the camera looks for your face. Once it recognizes you and you blink, Boring Notch types your login password for you. Your face scans stay on this Mac, and your password is kept in your Keychain.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                requirementRow(
                    title: "Camera",
                    granted: cameraAccess == .authorized,
                    detail: cameraAccess == .authorized ? "Allowed" : "Needed to see your face",
                    action: cameraAccess == .notDetermined ? ("Allow", requestCamera) : ("Open Settings", openCameraSettings)
                )
                requirementRow(
                    title: "Accessibility",
                    granted: accessibilityGranted,
                    detail: accessibilityGranted ? "Allowed" : "Needed to type your password on the lock screen",
                    action: ("Allow", requestAccessibility)
                )
            } header: {
                Text("Permissions")
            }

            Section {
                Picker("Camera", selection: $cameraID) {
                    Text("Automatic").tag(String?.none)
                    ForEach(cameras, id: \.uniqueID) { device in
                        Text(device.localizedName).tag(Optional(device.uniqueID))
                    }
                }
                Toggle("Require a blink", isOn: $requireBlink)
                Toggle("Show animation in the notch", isOn: $showInNotch)
                Picker("Keep looking for", selection: $scanDuration) {
                    Text("10 seconds").tag(10.0)
                    Text("20 seconds").tag(20.0)
                    Text("30 seconds").tag(30.0)
                    Text("1 minute").tag(60.0)
                }
            } header: {
                Text("Options")
            } footer: {
                Text("A blink shows it's really you and not a photo. Face Unlock is a convenience, not a security feature: a video of you could fool it, and your password always works.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
        .navigationTitle("Face Unlock")
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .faceUnlockEnrollmentChanged)) { _ in
            Task { await refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
    }

    private var statusDetail: String {
        guard let enrolledScans else { return String(localized: "Look at your camera to unlock your Mac") }
        if !hasPassword { return String(localized: "Enter your Mac password again to finish.") }
        if learnedScans > 0 {
            return String(localized: "\(enrolledScans) scans, plus \(learnedScans) learned from the lock screen")
        }
        return String(localized: "\(enrolledScans) scans of your face")
    }

    private func requirementRow(title: LocalizedStringKey, granted: Bool, detail: LocalizedStringKey,
                                action: (LocalizedStringKey, () -> Void)) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted {
                Button(action.0, action: action.1)
            }
        }
    }

    @MainActor
    private func refresh() async {
        cameras = FaceUnlockCamera.devices()
        cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)
        if let enrollment = try? FaceUnlockStore.load() {
            enrolledScans = enrollment.prints.count
            learnedScans = enrollment.learned.count
        } else {
            enrolledScans = nil
            learnedScans = 0
        }
        hasPassword = FaceUnlockPasswordStore.exists && FaceUnlockPasswordStore.isReadableWithoutPrompt
        accessibilityGranted = await XPCHelperClient.shared.isAccessibilityAuthorized()
        if !isSetUp && enabled { enabled = false }
    }

    private func reset() {
        FaceUnlockStore.delete()
        FaceUnlockPasswordStore.delete()
        FaceUnlockManager.shared.passwordChanged(nil)
        enabled = false
        Task { await refresh() }
    }

    private func requestCamera() {
        AVCaptureDevice.requestAccess(for: .video) { _ in
            Task { @MainActor in await refresh() }
        }
    }

    private func openCameraSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
    }

    private func requestAccessibility() {
        Task {
            accessibilityGranted = await XPCHelperClient.shared.ensureAccessibilityAuthorization(promptIfNeeded: true)
        }
    }
}
