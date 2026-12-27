import Foundation

// `ChatDetailView` / `AppDelegate` 定义了这两个通知名（那两个文件不归本验收台编译——
// 分别是 app-ui / 应用启动线），这里补同名声明，字面量一字不差。
// **不复制任何被验逻辑**，只补两个通知名。
extension Notification.Name {
    static let showChatToast = Notification.Name("showChatToast")
    static let showSettingsWindow = Notification.Name("showSettingsWindow")
}

/// 慢速 LLM stub：每隔 `interval` 产一个 chunk，直到被取消。
///
/// 它的作用只有一个：给「取消后不再产出 chunk」提供**可控的时间轴**——
/// 用真后端无法稳定复现「取消发生在流中间」。记忆层的抽取器/库/检索器一律不许 stub。
final class StubSlowLLM: LLMService, @unchecked Sendable {
    let interval: Duration
    /// 产出多少个 chunk 后自然结束（默认 5，够形成一段非空回复）。
    let maxChunks: Int
    /// 每个 chunk 的内容。默认 `t1 t2 t3 …`（既有断言按这个字面量写的，不许改默认值）。
    /// 长程段要**接近真实轮长**的回复——回复太短会让「记忆块」里的助手侧几乎不占地方，
    /// 那样量出来的每轮增长与真实场景不是一个量级。
    let chunkTemplate: (Int) -> String

    private let box = Locked<State>(State())

    struct State {
        var task: Task<Void, Never>?
        var receivedPrompt: String?
        var receivedMessages: [Message] = []
        var cancelCallCount = 0
        var chunksYielded = 0
    }

    init(interval: Duration = .milliseconds(20), maxChunks: Int = 5,
         chunkTemplate: ((Int) -> String)? = nil) {
        self.interval = interval
        self.maxChunks = maxChunks
        self.chunkTemplate = chunkTemplate ?? { "t\($0) " }
    }

    var receivedPrompt: String? { box.value.receivedPrompt }
    var receivedMessages: [Message] { box.value.receivedMessages }
    var cancelCallCount: Int { box.value.cancelCallCount }
    var chunkCount: Int { box.value.chunksYielded }

    func streamChat(messages: [Message], settings: AppSettings, character: Character,
                    promptOverride: String?) -> AsyncThrowingStream<String, Error> {
        box.mutate {
            $0.receivedPrompt = promptOverride
            $0.receivedMessages = messages
        }

        let (interval, maxChunks, box, template) = (self.interval, self.maxChunks, self.box, self.chunkTemplate)
        return AsyncThrowingStream { continuation in
            let t = Task {
                var i = 0
                while !Task.isCancelled && i < maxChunks {
                    i += 1
                    box.mutate { $0.chunksYielded = i }
                    continuation.yield(template(i))
                    try? await Task.sleep(for: interval)
                }
                continuation.finish()
            }
            box.mutate { $0.task = t }
        }
    }

    func translate(text: String, targetLang: String, settings: AppSettings) async throws -> String { "" }

    func cancel() {
        var t: Task<Void, Never>?
        box.mutate {
            $0.cancelCallCount += 1
            t = $0.task
            $0.task = nil
        }
        t?.cancel()
    }
}

/// 一把锁 + 一个值。`NSLock` 在 async 上下文里不可直接用（编译器禁），
/// 所以读写都收进**非 async** 方法里。
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) { _value = value }

    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
    }

    func mutate(_ body: (inout T) -> Void) {
        lock.lock()
        body(&_value)
        lock.unlock()
    }
}

// MARK: - 断言框架

/// 极简断言收集器。**任何一条 check 失败都会让二进制以非 0 退出**——
/// 这是「门控必须能失败」的落点。
final class Checks {
    private(set) var passed: [String] = []
    private(set) var failed: [String] = []

    func check(_ condition: Bool, _ name: String, _ detail: String = "") {
        let line = detail.isEmpty ? name : "\(name)  [\(detail)]"
        if condition {
            passed.append(line)
            print("  ✅ \(line)")
        } else {
            failed.append(line)
            print("  ❌ \(line)")
        }
    }

    func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) {
        check(a == b, name, "得到 \(a)，期望 \(b)")
    }

    func section(_ title: String) {
        print("\n=== \(title) ===")
    }
}

// MARK: - 轮询小工具

enum Wait {
    /// 等到条件成立（或超时）。用于等「流结束 / 文件落盘 / 库写入」这类异步收尾。
    @discardableResult
    static func until(timeout: TimeInterval = 8, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return cond()
    }
}
