import Foundation
import CryptoKit

/// Directory layout is intentionally independent from the legacy fact/event
/// database: one fixed role image DB per character, one fixed user image DB
/// per normalized opaque identity. This registry does not resolve cross-channel
/// aliases; callers must supply the already-resolved primary identity.
enum ProfileRegistry {
    static var rootOverride: URL?
    static var catalogDirectory: URL?

    static var rootDirectory: URL {
        if let rootOverride { return rootOverride }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return base.appendingPathComponent("Mineside/Profiles", isDirectory: true)
    }

    static func resetOverrides() {
        rootOverride = nil
        catalogDirectory = nil
    }

    static func roleStore(for characterID: UUID) throws -> ProfileStore {
        let catalog = try loadCatalog()
        let directory = rootDirectory.appendingPathComponent("role_profile", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("\(characterID.uuidString.lowercased()).sqlite3").path
        return try ProfileStore(path: path, kind: .role, fields: catalog.fields,
                                owner: "role:" + characterID.uuidString.lowercased())
    }

    static func userStore(for subject: String) throws -> ProfileStore {
        guard let normalized = ProfileSubject.normalize(subject), !normalized.hasPrefix("role:") else {
            throw ProfileStoreError.invalidInput("unresolved user identity")
        }
        let catalog = try loadCatalog()
        let directory = rootDirectory.appendingPathComponent("user_profile", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let opaque = digest(normalized).prefix(32)
        let path = directory.appendingPathComponent("\(opaque).sqlite3").path
        return try ProfileStore(path: path, kind: .user, fields: catalog.fields, owner: normalized)
    }

    private static func loadCatalog() throws -> ProfileCatalog {
        if let catalogDirectory { return try ProfileCatalog.load(directory: catalogDirectory) }
        return try ProfileCatalog.loadFromBundle()
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
