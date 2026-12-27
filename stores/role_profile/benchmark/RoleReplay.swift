import Foundation

/// Ingest knows only the speakers and verbatim episodes. Readback receives
/// only role IDs, never the dialogue, questions, answers or gold sources.
@main
struct RoleReplay {
    struct Input: Decodable {
        let roles: [String: UUID]
        let episodes: [ProfileEpisode]?
        let timestamps: [String: String]?
    }

    static func emit(_ fields: [String: String]) throws {
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }

    static func ingest(_ input: Input, taxonomy: MemoryTaxonomy) throws {
        let stores = try input.roles.mapValues { try ProfileRegistry.roleStore(for: $0) }
        let extractors = input.roles.mapValues { id in
            let names = input.roles.filter { $0.value != id }.keys.sorted().map { ($0, "peer", "person") }
            return FactExtractor(slots: [], names: names, taxonomy: taxonomy)
        }
        for episode in input.episodes! {
            for message in episode.messages {
                let (mid, speaker, quote) = (message[0], message[1], message[2])
                let store = stores[speaker]!, extractor = extractors[speaker]!
                let subject = "role:" + input.roles[speaker]!.uuidString.lowercased()
                let source = try episode.source(messageID: mid, quote: quote)
                var trace = ["source": source, "subject": subject]
                let candidates = extractor.extract(quote, speaker: .assistant)
                if candidates.isEmpty {
                    trace["status"] = extractor.shouldSkip(quote) ? "form" :
                        (SlotResolver.isNegated(quote) ? "negated" : "no_match")
                    try emit(trace)
                    continue
                }
                // The current extractor returns at most one candidate per message.
                precondition(candidates.count == 1)
                let hit = candidates[0]
                trace["field"] = hit.slot
                trace["value"] = hit.value
                if hit.entity != "selen" {
                    trace["status"] = "peer"
                } else if try store.field(id: hit.slot) == nil {
                    trace["status"] = "outside_catalog"
                } else {
                    do {
                        try store.write(subject: subject, fieldID: hit.slot, value: .literal(hit.value),
                                        sourceID: source, sourceQuote: quote, observedAt: input.timestamps![mid]!)
                        trace["status"] = "written"
                    } catch ProfileStoreError.invalidInput(let reason) {
                        trace["status"] = "rejected"
                        trace["reason"] = reason
                    }
                }
                try emit(trace)
            }
        }
    }

    static func main() throws {
        let args = CommandLine.arguments
        ProfileRegistry.rootOverride = URL(fileURLWithPath: args[2], isDirectory: true)
        ProfileRegistry.catalogDirectory = URL(fileURLWithPath: args[3], isDirectory: true)
        let inputs = try JSONDecoder().decode([Input].self, from: FileHandle.standardInput.readDataToEndOfFile())
        if args[1] == "ingest" {
            MemoryTaxonomy.resourceDirectory = URL(fileURLWithPath: args[4], isDirectory: true)
            guard let taxonomy = MemoryTaxonomy.shared else { fatalError(MemoryTaxonomy.loadFailure ?? "taxonomy") }
            for input in inputs { try ingest(input, taxonomy: taxonomy) }
        } else {
            precondition(args[1] == "read")
            let fields = try ProfileCatalog.load(directory: ProfileRegistry.catalogDirectory!).fields
            for input in inputs {
                for id in input.roles.values.sorted(by: { $0.uuidString < $1.uuidString }) {
                    let store = try ProfileRegistry.roleStore(for: id)
                    let subject = "role:" + id.uuidString.lowercased()
                    for field in fields {
                        for row in try store.lookupAll(subject: subject, fieldID: field.id) {
                            try emit(["subject": row.subject, "field": row.fieldID, "label": field.label,
                                      "value": row.value.text, "source": row.sourceID, "quote": row.sourceQuote,
                                      "id": String(row.id), "observedAt": row.observedAt])
                        }
                    }
                }
            }
        }
    }
}
