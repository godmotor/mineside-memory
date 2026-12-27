import Foundation

/// Exercise the App's actual stdio MCP client against a separate profile process.
@main struct ProfileAgentHarness {
    static func main() async throws {
        let args = CommandLine.arguments
        precondition(args.count == 3, "expected profile-mcp executable and catalog directory")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("scope.json")
        let fruit = "like.fruit@base"
        let messages = [["a","qq:42","喜欢苹果和梨"], ["b","qq:42","梨记错了，是桃子"],
                        ["c","qq:42","苹果也记错了"], ["d","assistant","喜欢葡萄"]]
        let scope: [String:Any] = ["subject":"qq:42","agentID":"selen","fields":[fruit],
                                   "observedAt":"2026-12-23T12:00:00Z",
                                   "episode":["id":"session/1","messages":messages] as [String:Any]]
        try JSONSerialization.data(withJSONObject: scope).write(to: file)
        let config = StdioMCPClient.Config(command: args[1], arguments: [file.path,root.path,args[2]],
                                           timeout: 5, handshakeTimeout: 5)
        let client = StdioMCPClient(config: config)
        try await client.connect()
        let names = try await client.listTools().map(\.name)
        precondition(names == ["profile_lookup","profile_edit"])
        let field: [String:JSONValue] = ["fieldID":.string(fruit)]
        var add = field
        add["operation"] = .string("add")
        add["values"] = .array([.string("苹果"),.string("梨")])
        add["quote"] = .string(messages[0][2])
        add["messageID"] = .string("a")
        add["reason"] = .string("本人说明")
        func call(_ client: StdioMCPClient, _ tool: String, _ args: [String:JSONValue],
                  reject: Bool = false) async throws -> [[String:JSONValue]] {
            let reply = try await client.callTool(name:tool,arguments:.object(args))
            precondition(reply.isError == reject, reply.text)
            if reject { return [] }
            let result = try JSONDecoder().decode(JSONValue.self, from: Data(reply.text.utf8))
            let rows = result.objectValue?["items"]?.arrayValue?.compactMap(\.objectValue)
            guard let rows else { fatalError("missing items") }
            return rows
        }
        let added = try await call(client,"profile_edit",add)
        precondition(added.count == 2)
        let before = try await call(client,"profile_lookup",field)
        precondition(added == before)
        for (key, value) in ["subject":"qq:777","fieldID":"plain.birth_date@base","quote":"假证据","messageID":"missing"] {
            var invalid = add
            invalid[key] = .string(value)
            _ = try await call(client,"profile_edit",invalid,reject:true)
        }
        var invalid = add
        invalid["messageID"] = .string("d")
        invalid["quote"] = .string(messages[3][2])
        _ = try await call(client,"profile_edit",invalid,reject:true)
        var change = add
        change["operation"] = .string("replace")
        change["targetID"] = before[1]["id"]
        change["messageID"] = .string("b")
        change["quote"] = .string(messages[1][2])
        change["values"] = .array([.string("桃子")])
        let changed = try await call(client,"profile_edit",change)
        precondition(changed[0] == before[0] && changed[1]["value"] == .string("桃子"))
        var remove = change
        remove["operation"] = .string("remove")
        remove["values"] = nil
        remove["messageID"] = .string("c")
        remove["quote"] = .string(messages[2][2])
        _ = try await call(client,"profile_edit",remove,reject:true)
        remove["targetID"] = before[0]["id"]
        let final = try await call(client,"profile_edit",remove)
        precondition(final == [changed[1]])
        await client.close()

        // A new process with a read-only grant must still see the committed change.
        try JSONSerialization.data(withJSONObject: scope.filter { $0.key != "episode" }).write(to:file)
        let reader = StdioMCPClient(config: config)
        try await reader.connect()
        let readTools = try await reader.listTools().map(\.name)
        precondition(readTools == ["profile_lookup"])
        _ = try await call(reader,"profile_edit",add,reject:true)
        let reopened = try await call(reader,"profile_lookup",field)
        precondition(reopened == final && reopened[0]["sourceID"] == .string("session/1#b"))
        await reader.close()
        print("PROFILE_MCP_PASS lookup, batch add, replace, remove, scope, evidence, replay after restart")
    }
}
