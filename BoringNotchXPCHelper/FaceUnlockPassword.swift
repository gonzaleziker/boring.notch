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

    static func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    static func wakeDisplay() {
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("Boring Notch Face Unlock" as CFString, kIOPMUserActiveLocal, &id)
    }

    /// Types `text` followed by Return. Needs Accessibility.
    static func type(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        for unit in text.utf16 {
            var character = unit
            for keyDown in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
                event?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &character)
                event?.post(tap: .cghidEventTap)
                usleep(12_000)
            }
        }
        for keyDown in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: keyDown)?.post(tap: .cghidEventTap)
            usleep(12_000)
        }
    }
}
