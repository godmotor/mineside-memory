// Compile alongside ProfileStore, ProfileCatalog and ProfileRegistry.
// Arguments: write|read, fresh scratch directory, catalog directory, profile_episode_results.json
import Foundation

struct Fixture: Decodable {
    struct Item: Decodable { let id: String; let recall: [Hit] }
    struct Episode: Codable { let id: String; let messages: [[String]] }
    struct Hit: Decodable {
        let 原句: String
        let 关键词: [String]
        let 来源消息: String
        let episode_id: String
        let episode: Episode
    }
    let cases: [Item]
}

@main struct RoundTrip {
    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 5 && ["write","read"].contains(args[1]))
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        ProfileRegistry.rootOverride = root
        ProfileRegistry.catalogDirectory = URL(fileURLWithPath: args[3])
        let date = "2026-12-23T00:00:00Z" // synthetic fixture clock
        let education = "plain.education@base"
        func file(_ source: String) -> URL {
            root.appendingPathComponent(source.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)
        }
        if args[1] == "write" {
            let data = try Data(contentsOf: URL(fileURLWithPath: args[4]))
            for item in try JSONDecoder().decode(Fixture.self, from: data).cases {
                for hit in item.recall {
                    let subject = "bench:" + item.id + "/" + hit.关键词[0]
                    let db = try ProfileRegistry.userStore(for: subject)
                    let key = hit.关键词[1]
                    let field = ["学位","交换学校","本科学校"].contains(key) ? education : "probe."+key
                    let source = hit.episode_id + "#" + hit.来源消息
                    try JSONEncoder().encode(hit.episode).write(to: file(source))
                    do {
                        try db.write(subject: subject, fieldID: field, value: .literal(key+"="+hit.关键词[2]),
                                     sourceID: source, sourceQuote: hit.原句, observedAt: date)
                        print("stored",subject,key)
                    } catch ProfileStoreError.invalidInput("field is outside closed catalog") {
                        print("no mapped field",subject,key)
                    }
                }
            }
            let probe = try ProfileRegistry.userStore(for:"bench:negative")
            try probe.write(subject:"bench:negative",fieldID:education,value:.literal("test"),
                            sourceID:"missing#42",sourceQuote:"unverified",observedAt:date)
            return
        }
        // Read only by subject and field. No fixture, question, answer or extraction results.
        for id in ["e47becba","3b6f954b","25e5aa4f"] {
            let subject = "bench:S/"+id+"/user"
            let db = try ProfileRegistry.userStore(for:subject)
            guard let row = try db.lookup(subject:subject,fieldID:education),
                  case .literal(let keywords) = row.value else { fatalError("missing profile") }
            let episode = try JSONDecoder().decode(Fixture.Episode.self, from: Data(contentsOf:file(row.sourceID)))
            precondition((1...10).contains(episode.messages.count) && episode.messages.contains {
                episode.id+"#"+$0[0] == row.sourceID && $0[1]=="user" && $0[2].contains(row.sourceQuote)
            })
            let output:[String:Any] = ["原句":row.sourceQuote,"关键词":[row.subject,keywords],
                "来源":row.sourceID,"episode":["id":episode.id,"messages":episode.messages]]
            print(String(decoding:try JSONSerialization.data(withJSONObject:output),as:UTF8.self))
        }
        let probe = try ProfileRegistry.userStore(for:"bench:negative")
        if let row = try probe.lookup(subject:"bench:negative",fieldID:education) {
            print("unverified source accepted:",row.sourceID)
        }
    }
}
