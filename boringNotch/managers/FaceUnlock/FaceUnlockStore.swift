//
//  FaceUnlockStore.swift
//  boringNotch
//
//  Face Unlock: the enrolled face prints and match threshold, kept in the app's
//  Application Support folder with owner-only permissions. Nothing leaves this Mac.
//

import Foundation
import Vision

struct FaceEnrollment {
    /// Prints captured during setup.
    var prints: [VNFeaturePrintObservation]
    /// Prints added later from the lock screen (other lighting), oldest first.
    var learned: [VNFeaturePrintObservation]
    var threshold: Float

    var all: [VNFeaturePrintObservation] { prints + learned }
}

enum FaceUnlockStore {
    private struct Config: Codable {
        var threshold: Float
        var version: Int
    }

    /// Learned prints are capped so old lighting conditions eventually age out.
    static let maxLearned = 60

    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FaceUnlock", isDirectory: true)
    }
    private static var printsURL: URL { directory.appendingPathComponent("faceprints.data") }
    private static var learnedURL: URL { directory.appendingPathComponent("learned.data") }
    private static var configURL: URL { directory.appendingPathComponent("config.json") }

    static var isEnrolled: Bool { (try? load()) != nil }

    static func save(_ enrollment: FaceEnrollment) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try write(enrollment.prints, to: printsURL)
        try write(enrollment.learned, to: learnedURL)
        try write(JSONEncoder().encode(Config(threshold: enrollment.threshold, version: FaceAnalyzer.pipelineVersion)), to: configURL)
    }

    static func load() throws -> FaceEnrollment {
        guard let data = try? Data(contentsOf: printsURL),
              let prints = try unarchive(data), !prints.isEmpty,
              let configData = try? Data(contentsOf: configURL) else {
            throw FaceUnlockError.notEnrolled
        }
        let config = try JSONDecoder().decode(Config.self, from: configData)
        guard config.version == FaceAnalyzer.pipelineVersion else { throw FaceUnlockError.outdatedEnrollment }
        let learned = (try? Data(contentsOf: learnedURL)).flatMap { try? unarchive($0) } ?? []
        return FaceEnrollment(prints: prints, learned: learned, threshold: config.threshold)
    }

    /// Adds lock-screen prints, keeping at most `maxLearned`.
    static func learn(_ newPrints: [VNFeaturePrintObservation]) {
        guard !newPrints.isEmpty, var enrollment = try? load() else { return }
        enrollment.learned = Array((enrollment.learned + newPrints).suffix(maxLearned))
        try? write(enrollment.learned, to: learnedURL)
    }

    static func delete() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Threshold from how spread out the owner's own prints are: the 90th percentile of each print's
    /// nearest-neighbour distance, plus 25% margin.
    static func suggestedThreshold(for prints: [VNFeaturePrintObservation]) -> Float {
        var nearest: [Float] = []
        for (i, print) in prints.enumerated() {
            var others = prints
            others.remove(at: i)
            nearest.append(FaceAnalyzer.bestDistance(print, to: others))
        }
        nearest.sort()
        guard !nearest.isEmpty else { return 0.4 }
        return nearest[min(nearest.count - 1, Int(Double(nearest.count - 1) * 0.9))] * 1.25
    }

    private static func write(_ prints: [VNFeaturePrintObservation], to url: URL) throws {
        try write(NSKeyedArchiver.archivedData(withRootObject: prints, requiringSecureCoding: true), to: url)
    }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func unarchive(_ data: Data) throws -> [VNFeaturePrintObservation]? {
        // Vision observations archive extra metadata (e.g. a time range stored as nested dictionaries).
        let allowed: [AnyClass] = [NSArray.self, NSDictionary.self, NSString.self, NSNumber.self,
                                   NSValue.self, NSData.self, NSUUID.self, VNFeaturePrintObservation.self]
        return try NSKeyedUnarchiver.unarchivedObject(ofClasses: allowed, from: data) as? [VNFeaturePrintObservation]
    }
}
