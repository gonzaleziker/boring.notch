//
//  FaceUnlockPassword.swift
//  BoringNotchXPCHelper
//
//  Face Unlock: the login password lives only in this (non-sandboxed) helper.
//  The app sends it once during setup; afterwards it can only ask the helper to
//  "unlock now", and the helper types it only while the screen is locked.
//

import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import OpenDirectory
import Security

enum FaceUnlockPassword {
    private static let service = "theboringteam.boringnotch.faceunlock"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: NSUserName(),
        ]
    }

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

    static func save(_ password: String) -> Bool {
        SecItemDelete(baseQuery as CFDictionary)
        var item = baseQuery
        item[kSecValueData as String] = Data(password.utf8)
        item[kSecAttrLabel as String] = "Boring Notch Face Unlock"
        item[kSecAttrDescription as String] = "Typed on the lock screen when Face Unlock recognizes you"
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            NSLog("[boringNotch] Face Unlock: Keychain save failed (%d)", status)
        }
        return status == errSecSuccess
    }

    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            NSLog("[boringNotch] Face Unlock: no password available (%d)", status)
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func exists() -> Bool {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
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
