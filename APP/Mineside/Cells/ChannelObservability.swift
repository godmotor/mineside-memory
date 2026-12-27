import Foundation

/// 交互 Agent 的分渠道埋点。
///
/// 只记三类事实，不做推断：**这一轮发生在哪个渠道、调了哪个工具、结果如何**。
/// 落在 `Application Support/Mineside/agent/channel-<日期>.jsonl`，一行一条，
/// 崩溃也不会丢已经写进去的行。
///
/// QQ 这一块要有账：消息从哪来、回没回去、被拒了几次 —— 现在 QQ 只读，
/// 所以数字会是 0，等发送通道接上立刻有值，不需要改这里。
enum ChannelObservability {

    struct Event: Codable {
        var at: Date
        var channel: String
        var kind: String          // turn / tool / deny / error
        var detail: String
        var millis: Int?
        var ok: Bool
    }

    private static let queue = DispatchQueue(label: "mineside.channel-trace")

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Mineside/agent", isDirectory: true)
    }

    static func record(_ channel: InteractionChannel,
                       kind: String,
                       detail: String,
                       millis: Int? = nil,
                       ok: Bool = true) {
        let event = Event(at: Date(), channel: channel.rawValue, kind: kind,
                          detail: detail, millis: millis, ok: ok)
        queue.async {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                                      formatOptions: [.withYear, .withMonth, .withDay])
                let url = directory.appendingPathComponent("channel-\(day).jsonl")
                let data = try JSONEncoder().encode(event)
                if FileManager.default.fileExists(atPath: url.path),
                   let handle = try? FileHandle(forWritingTo: url) {
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data + Data("\n".utf8))
                } else {
                    try data.write(to: url)
                }
            } catch {
                NSLog("[channel-trace] 写盘失败: %@", error.localizedDescription)
            }
        }
    }

    /// 今天各渠道的汇总：轮数 / 工具调用 / 拒绝
    struct Summary: Sendable {
        var turns = 0
        var toolCalls = 0
        var denies = 0
        var failures = 0
    }

    static func today() -> [InteractionChannel: Summary] {
        var out: [InteractionChannel: Summary] = [:]
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                              formatOptions: [.withYear, .withMonth, .withDay])
        let url = directory.appendingPathComponent("channel-\(day).jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return out }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let e = try? decoder.decode(Event.self, from: data),
                  let ch = InteractionChannel(rawValue: e.channel) else { continue }
            var s = out[ch] ?? Summary()
            switch e.kind {
            case "turn": s.turns += 1
            case "tool": s.toolCalls += 1
            case "deny": s.denies += 1
            default: break
            }
            if !e.ok { s.failures += 1 }
            out[ch] = s
        }
        return out
    }
}
