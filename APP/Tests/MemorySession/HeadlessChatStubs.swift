import Foundation

// Headless MemorySession 只编 State/记忆/情绪层，不编观测台、SelenCore 或领域装配。
// 这里补最小同名壳，保留 ChatViewModel / ChatAgent / Identity 的编译口径，不复制任何被验逻辑。

struct EventFactory: Sendable {
    func make(type: String, payload: JSONValue) -> CognitiveEvent {
        CognitiveEvent(type: type, worldId: "", characterId: "", instanceId: "",
                       source: EventSource(domain: "test"), payload: payload)
    }
}

struct HeadlessSelenReply: Sendable {
    let text: String
}

actor SelenCore {
    func handle(_ text: String, from owner: PersonID) async -> HeadlessSelenReply {
        HeadlessSelenReply(text: "")
    }
}

@MainActor
final class HeadlessChatRuntime {
    let selen: SelenCore? = nil
}

@MainActor
final class ObservatoryStore {
    static weak var shared: ObservatoryStore?
    var runtime: HeadlessChatRuntime?
}
