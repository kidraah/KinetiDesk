// KinetiServices — portable profile export / import.
//
// File format: { "format": "kinetidesk.profile", "version": 1, "profile": { … } } — pretty, sorted
// keys, home-directory prefixes written as `~` so a profile moves between machines/users.
import Foundation
import KinetiModels

public enum ProfileExportError: Error, LocalizedError, Sendable, Equatable {
    case notAProfile
    case unsupportedVersion(Int)
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .notAProfile: "This file is not a KinetiDesk profile export"
        case .unsupportedVersion(let v): "Unsupported profile format version \(v) (this build reads version 1)"
        case .malformed(let m): "The profile file is damaged: \(m)"
        }
    }
}

public struct ProfileExporter: ProfileExporting {
    public static let formatName = "kinetidesk.profile"
    public static let formatVersion = 1

    public init() {}

    private struct Envelope: Codable {
        var format: String
        var version: Int
        var profile: WorkspaceProfile
    }

    private struct Header: Decodable {
        var format: String?
        var version: Int?
    }

    public func export(_ profile: WorkspaceProfile) throws -> Data {
        let envelope = Envelope(format: Self.formatName, version: Self.formatVersion,
                                profile: Self.remap(profile, with: KinetiPaths.abbreviate))
        let encoder = JSONEncoder.kineti
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(envelope)
    }

    public func importProfile(from data: Data) throws -> WorkspaceProfile {
        let decoder = JSONDecoder.kineti
        guard let header = try? decoder.decode(Header.self, from: data), header.format == Self.formatName else {
            throw ProfileExportError.notAProfile
        }
        guard let version = header.version else { throw ProfileExportError.malformed("missing version") }
        guard version == Self.formatVersion else { throw ProfileExportError.unsupportedVersion(version) }
        let envelope: Envelope
        do { envelope = try decoder.decode(Envelope.self, from: data) }
        catch { throw ProfileExportError.malformed(String(describing: error)) }

        var profile = Self.remap(envelope.profile, with: KinetiPaths.expand)
        // Fresh identity: ids, and anything that referred to local history on the exporting machine.
        profile.id = UUID()
        profile.sourceSnapshotID = nil
        profile.lastRestoredAt = nil
        profile.apps = profile.apps.map { var a = $0; a.id = UUID(); return a }
        // Windows tie to apps through bundle id, so new window ids keep that relation intact.
        profile.windows = profile.windows.map { var w = $0; w.id = UUID(); return w }
        return profile
    }

    /// Apply `transform` to every path-valued field.
    private static func remap(_ profile: WorkspaceProfile, with transform: (String) -> String) -> WorkspaceProfile {
        var p = profile
        p.apps = p.apps.map { app in
            var a = app
            a.workspacePaths = a.workspacePaths.map(transform)
            a.terminalDirectories = a.terminalDirectories.map(transform)
            a.documentPaths = a.documentPaths.map(transform)
            return a
        }
        p.windows = p.windows.map { window in
            var w = window
            w.documentPath = w.documentPath.map(transform)
            return w
        }
        return p
    }
}
