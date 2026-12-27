import Foundation
import CryptoKit

struct ProfileCatalog {
    let fields: [ProfileField]
    let sourceSlotSHA256: String
    let outputSHA256: String

    private static let columns = ["id", "label", "domain", "aid", "oid", "qualifier"]

    private struct Manifest: Decodable {
        let format: Int
        let kind: String
        let columns: [String]
        let count: Int
        let source_sha256: String
        let output_sha256: String
    }

    static func load(directory: URL) throws -> ProfileCatalog {
        try load(
            fieldsURL: directory.appendingPathComponent("profile_fields_v1.tsv"),
            manifestURL: directory.appendingPathComponent("profile_fields_v1.manifest.json"),
            sourceSlotsURL: directory.appendingPathComponent("slots_closed_set.tsv")
        )
    }

    static func loadFromBundle() throws -> ProfileCatalog {
        guard let fieldsURL = Bundle.main.url(forResource: "profile_fields_v1", withExtension: "tsv"),
              let manifestURL = Bundle.main.url(forResource: "profile_fields_v1.manifest", withExtension: "json"),
              let sourceSlotsURL = Bundle.main.url(forResource: "slots_closed_set", withExtension: "tsv") else {
            throw ProfileStoreError.invalidCatalog("profile catalog resource missing")
        }
        return try load(fieldsURL: fieldsURL, manifestURL: manifestURL, sourceSlotsURL: sourceSlotsURL)
    }

    private static func load(fieldsURL: URL, manifestURL: URL, sourceSlotsURL: URL) throws -> ProfileCatalog {
        let fieldData: Data
        let manifestData: Data
        let sourceSlotData: Data
        do {
            fieldData = try Data(contentsOf: fieldsURL)
            manifestData = try Data(contentsOf: manifestURL)
            sourceSlotData = try Data(contentsOf: sourceSlotsURL)
        } catch {
            throw ProfileStoreError.invalidCatalog("profile catalog or source slots cannot be read")
        }
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        } catch {
            throw ProfileStoreError.invalidCatalog("profile catalog manifest malformed")
        }
        guard manifest.format == 2, manifest.kind == "profile_catalog",
              manifest.columns == columns,
              digest(fieldData) == manifest.output_sha256,
              digest(sourceSlotData) == manifest.source_sha256 else {
            throw ProfileStoreError.invalidCatalog("profile catalog manifest does not bind source and output")
        }
        guard let text = String(data: fieldData, encoding: .utf8) else {
            throw ProfileStoreError.invalidCatalog("profile catalog is not UTF-8")
        }
        var fields: [ProfileField] = []
        var identifiers = Set<String>()
        var labels = Set<String>()
        for (lineNumber, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if line.isEmpty { continue }
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == columns.count, !parts.contains(where: { $0.isEmpty }),
                  identifiers.insert(parts[0]).inserted, labels.insert(parts[1]).inserted,
                  let parsed = parseID(parts[0]),
                  parsed.aid == parts[3], parsed.oid == parts[4], parsed.qualifier == parts[5] else {
                throw ProfileStoreError.invalidCatalog("profile catalog malformed at line \(lineNumber + 1)")
            }
            fields.append(ProfileField(id: parts[0], label: parts[1], domain: parts[2],
                                       aid: parts[3], oid: parts[4], qualifier: parts[5]))
        }
        guard fields.count == manifest.count else {
            throw ProfileStoreError.invalidCatalog("profile catalog count mismatch")
        }
        return ProfileCatalog(fields: fields, sourceSlotSHA256: manifest.source_sha256,
                              outputSHA256: manifest.output_sha256)
    }

    private static func parseID(_ id: String) -> (aid: String, oid: String, qualifier: String)? {
        guard let at = id.lastIndex(of: "@"), let dot = id[..<at].firstIndex(of: ".") else { return nil }
        let aid = String(id[..<dot])
        let oid = String(id[id.index(after: dot)..<at])
        let qualifier = String(id[id.index(after: at)...])
        guard !aid.isEmpty, !oid.isEmpty, !qualifier.isEmpty else { return nil }
        return (aid, oid, qualifier)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
