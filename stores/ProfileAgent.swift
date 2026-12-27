import Foundation

/// One stdio process per host-authorized subject, field set and episode.
/// Scope is loaded at startup, never decoded from model tool arguments.
@main
struct ProfileAgent {
    typealias Object = [String: Any]

    struct Scope: Decodable {
        let agentID: String
        let subject: String
        let fields: [String]
        let episode: ProfileEpisode?
        let observedAt: String?
        let evidenceIDs: [String]?
    }

    struct Arguments: Decodable {
        let fieldID: String
        let operation: String?
        let targetID: Int64?
        let values: [String]?
        let kind: String?
        let messageID: String?
        let quote: String?
        let reason: String?
    }

    let scope: Scope
    let store: ProfileStore
    let subject: String

    init(scope: Scope) throws {
        guard ProfileStore.nonBlank(scope.agentID), !scope.fields.isEmpty,
              let identity = ProfileSubject.normalize(scope.subject) else {
            throw ProfileStoreError.invalidInput("missing profile scope")
        }
        self.scope = scope
        if identity.hasPrefix("role:") {
            guard let uuid = UUID(uuidString: String(identity.dropFirst(5))) else {
                throw ProfileStoreError.invalidInput("invalid role identity")
            }
            subject = "role:" + uuid.uuidString.lowercased()
            store = try ProfileRegistry.roleStore(for: uuid)
        } else {
            subject = identity
            store = try ProfileRegistry.userStore(for: identity)
        }
        for key in scope.fields {
            guard ProfileStore.nonBlank(key), try store.field(id: key) != nil else {
                throw ProfileStoreError.invalidInput("unknown field in profile scope")
            }
        }
    }

    // A conversation may include other participants. The host can authorize
    // explicit evidence IDs when the transcript uses aliases for the speaker.
    var evidenceIDs: [String] {
        (scope.episode?.messages ?? []).compactMap { message in
            guard message.count == 3 else { return nil }
            let allowed = scope.evidenceIDs?.contains(message[0]) ?? (message[1] == subject)
            return allowed ? message[0] : nil
        }
    }

    var canEdit: Bool { !evidenceIDs.isEmpty && scope.observedAt != nil }

    var tools: [Object] {
        let string = ["type": "string"]
        var properties: Object = ["fieldID": ["type": "string", "enum": scope.fields]]
        func tool(_ name: String, _ description: String, _ required: [String]) -> Object {
            ["name": name, "description": description, "inputSchema": [
                "type": "object", "properties": properties, "required": required,
                "additionalProperties": false] as Object]
        }
        let lookup = tool("profile_lookup", "查当前画像字段，返回所有有效项、记录 ID 和来源。", ["fieldID"])
        guard canEdit else { return [lookup] }
        properties["operation"] = ["type": "string", "enum": ["add", "replace", "remove"]] as Object
        properties["values"] = ["type": "array", "items": string] as Object
        properties["kind"] = ["type": "string", "enum": ["literal", "entity"]] as Object
        properties["targetID"] = ["type": "integer", "minimum": 1] as Object
        properties["messageID"] = ["type": "string", "enum": evidenceIDs] as Object
        for key in ["quote", "reason"] { properties[key] = string }
        return [lookup, tool("profile_edit",
            "按已核实的原话直接修改画像。add 一次提交同一消息的所有值。纠错先查 ID，replace 指定 targetID 和一个新值，remove 只指定 targetID。填写来源消息 ID、原句和理由。",
            ["fieldID", "operation", "messageID", "quote", "reason"])]
    }

    func call(name: String, raw: Object) throws -> Object {
        let allowed: Set<String> = name == "profile_lookup" ? ["fieldID"] :
            ["fieldID","operation","targetID","values","kind","messageID","quote","reason"]
        guard Set(raw.keys).isSubset(of: allowed),
              let args = try? JSONDecoder().decode(Arguments.self, from: JSONSerialization.data(withJSONObject: raw)),
              scope.fields.contains(args.fieldID), let field = try store.field(id: args.fieldID) else {
            throw ProfileStoreError.invalidInput("invalid arguments or field outside scope")
        }
        if name == "profile_edit" {
            guard let episode = scope.episode, let time = scope.observedAt,
                  let operation = ProfileOperation(rawValue: args.operation ?? ""), operation != .set,
                  let message = args.messageID, evidenceIDs.contains(message),
                  let quote = args.quote, let reason = args.reason,
                  ["literal","entity"].contains(args.kind ?? "literal") else {
                throw ProfileStoreError.invalidInput("read-only scope or invalid edit arguments")
            }
            let values = (args.values ?? []).map { args.kind == "entity" ? ProfileValue.entity($0) : .literal($0) }
            try store.edit(subject: subject, fieldID: field.id, values: values,
                           change: .init(operation: operation, targetID: args.targetID,
                                         agentID: scope.agentID, reason: reason),
                           episode: episode, messageID: message, quote: quote, observedAt: time)
        } else if name != "profile_lookup" {
            throw ProfileStoreError.invalidInput("unknown tool")
        }
        let rows = try store.lookupAll(subject: subject, fieldID: field.id)
        let items = rows.map { row -> Object in
            ["id": row.id, "value": row.value.text, "kind": row.value.kind,
             "keywords": [row.subject, field.label, row.value.text], "quote": row.sourceQuote,
             "sourceID": row.sourceID, "observedAt": row.observedAt]
        }
        var output: Object = ["fieldID": field.id, "isList": field.isList, "items": items]
        // Only return context the host supplied and that actually supports a retrieved row.
        if let episode = scope.episode, rows.contains(where: { row in
            guard let message = row.sourceID.split(separator: "#").last else { return false }
            return (try? episode.source(messageID: String(message), quote: row.sourceQuote)) == row.sourceID
        }) {
            output["episode"] = ["id": episode.id, "messages": episode.messages] as Object
        }
        return output
    }

    func reply(_ request: Object) throws -> Object? {
        guard let id = request["id"] else { return nil }
        var response: Object = ["jsonrpc": "2.0", "id": id]
        switch request["method"] as? String {
        case "initialize":
            response["result"] = ["protocolVersion": "2024-11-05", "capabilities": ["tools": Object()],
                                  "serverInfo": ["name":"mineside-profile","version":"1.0"]] as Object
        case "tools/list": response["result"] = ["tools": tools]
        case "ping": response["result"] = Object()
        case "tools/call":
            let text: String
            let failed: Bool
            do {
                guard let params = request["params"] as? Object, let name = params["name"] as? String,
                      let args = params["arguments"] as? Object else {
                    throw ProfileStoreError.invalidInput("missing tool arguments")
                }
                let data = try JSONSerialization.data(withJSONObject: call(name: name, raw: args))
                text = String(decoding: data, as: UTF8.self)
                failed = false
            } catch {
                text = String(describing: error)
                failed = true
            }
            response["result"] = ["content": [["type":"text","text":text]], "isError": failed] as Object
        default:
            response["error"] = ["code": -32601, "message": "unknown method"] as Object
        }
        return response
    }

    static func main() {
        do {
            let args = CommandLine.arguments
            guard args.count == 4 else {
                throw ProfileStoreError.invalidInput("usage: profile-mcp <scope.json> <profile-root> <catalog-dir>")
            }
            ProfileRegistry.rootOverride = URL(fileURLWithPath: args[2], isDirectory: true)
            ProfileRegistry.catalogDirectory = URL(fileURLWithPath: args[3], isDirectory: true)
            let data = try Data(contentsOf: URL(fileURLWithPath: args[1]))
            let server = try ProfileAgent(scope: JSONDecoder().decode(Scope.self, from: data))
            while let line = readLine() {
                let response: Object
                if let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object {
                    guard let result = try server.reply(request) else { continue }
                    response = result
                } else {
                    response = ["jsonrpc":"2.0","id":NSNull(),"error":["code":-32700,"message":"invalid JSON"] as Object]
                }
                var output = try JSONSerialization.data(withJSONObject: response)
                output.append(10)
                FileHandle.standardOutput.write(output)
            }
        } catch {
            fputs("profile-mcp: \(error)\n", stderr)
            exit(1)
        }
    }
}
