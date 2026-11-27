//
//  FaceUnlockPassword.swift
//  BoringNotchXPCHelper
//
//  Face Unlock: password checks and typing, done here because the app is sandboxed.
//  The helper types only while the screen is locked.
//

import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import OpenDirectory

enum FaceUnlockPassword {
    /// Checks the password against the current macOS account, so a wrong one is never typed.
    static func verify(_ password: String) -> Bool {
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
            try record.verifyPassword(password)
            return true
        } catch {
            return false
        }
    }

    /// How the lock screen was detected, or nil if the screen doesn't look locked.
    static func lockScreenEvidence() -> String? {
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           (session["CGSSessionScreenIsLocked"] as? Bool) == true || (session["CGSSessionScreenIsLocked"] as? Int) == 1 {
            return "session"
        }
        // Fallback: the lock screen UI is a set of loginwindow windows above the normal levels
        // (layers 2001 and 2004 on macOS 26). loginwindow has no such windows while unlocked.
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        if windows.contains(where: { ($0[kCGWindowOwnerName as String] as? String) == "loginwindow"
            && ($0[kCGWindowLayer as String] as? Int ?? 0) >= 2000 }) {
            return "loginwindow"
        }
        return nil
    }

    /// What the helper can see, for the log when lock detection fails.
    static func lockDiagnostics() -> String {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let owners = Set(windows.compactMap { window -> String? in
            guard let layer = window[kCGWindowLayer as String] as? Int, layer > 25 else { return nil }
            return "\(window[kCGWindowOwnerName as String] as? String ?? "?")@\(layer)"
        })
        return "session keys: \(session?.keys.sorted().joined(separator: ",") ?? "nil"); windows: \(windows.count); high: \(owners.sorted())"
    }

    static func isScreenLocked() -> Bool { lockScreenEvidence() != nil }

    static func wakeDisplay() {
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("Boring Notch Face Unlock" as CFString, kIOPMUserActiveLocal, &id)
    }

    /// Types `text` followed by Return. Needs Accessibility.
    /// `burst`: up to 20 characters per key event, so the whole password lands in one frame and the
    /// dots never visibly fill in. Otherwise one character per key event, like a person typing.
    static func type(_ text: String, burst: Bool) {
        let source = CGEventSource(stateID: .hidSystemState)
        let units = Array(text.utf16)
        let chunkSize = burst ? 20 : 1
        for start in stride(from: 0, to: units.count, by: chunkSize) {
            var chunk = Array(units[start..<min(start + chunkSize, units.count)])
            for keyDown in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
                event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                event?.post(tap: .cghidEventTap)
                usleep(burst ? 2_000 : 12_000)
            }
        }
        for keyDown in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: keyDown)?.post(tap: .cghidEventTap)
            usleep(burst ? 2_000 : 12_000)
        }
    }
}
