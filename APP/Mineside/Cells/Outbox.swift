//
//  Outbox.swift
//  Mineside/Core/Agent
//
//  Stored work：副作用先落盘，再执行。
//
//  为什么：投递（`/note`、外部 HTTP）失败的后果不是「这一条没发出去」，
//  而是**这件事从系统里消失了** —— 任务白跑，票上写着完成，她却永远
//  不知道发生过什么。所以规则是：先把要发的写进 outbox（append-only
//  journal），再发；发失败按类型退避重试；同类连败 3 次才上报，
//  不然一次网络抖动就把面板刷满。
//
//  dsh-superagent 003-execution 的口径：
//   - 投递失败退避：2s → 4s → 8s → … 封顶 1min
//   - 持久化失败（outbox 本身写不进）：硬件级，立即上报，不要退避
//   - 连续 3 次失败：上报 system problems，条目标毒、不再无限重试
//

import Foundation

/// 一条待执行的副作用。
public struct OutboxEntry: Sendable, Codable {
    public enum Kind: String, Codable, Sendable {
        /// 投到外部 HTTP（/note、bridge）—— 可退避重试
        case http
        /// 写文件 —— 通常不会失败，失败多半是路径/权限问题
        case file
    }

    public var id: String
    public var kind: Kind
    /// 目标（URL 或路径）
    public var target: String
    /// 要发/写的内容
    public var payload: String
    public var createdAt: Date
    /// 第几次尝试
    public var attempts: Int
    /// 下次该试的时间（退避算出来的）
    public var nextTryAt: Date
    /// 最后一次失败的原因
    public var lastError: String?
    /// 连败到顶、已上报、不再重试
    public var poisoned: Bool

    public init(id: String = "out_" + UUID().uuidString.prefix(8).lowercased(),
                kind: Kind, target: String, payload: String,
                createdAt: Date = Date(), attempts: Int = 0,
                nextTryAt: Date = Date(), lastError: String? = nil,
                poisoned: Bool = false) {
        self.id = id; self.kind = kind; self.target = target
        self.payload = payload; self.createdAt = createdAt
        self.attempts = attempts; self.nextTryAt = nextTryAt
        self.lastError = lastError; self.poisoned = poisoned
    }
}

/// 执行一条 outbox 条目。测试里注入假实现控制成败。
public typealias OutboxExecutor = @Sendable (OutboxEntry) async throws -> Void

/// 上报（毒条 / 硬件级写盘失败）—— 接到面板的 system problems。
public typealias OutboxReporter = @Sendable (String) -> Void

public actor Outbox {
    private var entries: [OutboxEntry] = []
    private let fileURL: URL?
    /// 退避基数（秒）。生产 2s；测试注入 0.01 之类。
    private let backoffBase: Double
    /// 封顶
    private let backoffCap: Double
    /// 连败几次算毒
    public static let poisonThreshold = 3

    private let executor: OutboxExecutor
    private var reporter: OutboxReporter?
    private var flushTask: Task<Void, Never>?

    public init(fileURL: URL? = nil,
                executor: @escaping OutboxExecutor,
                backoffBase: Double = 2.0,
                backoffCap: Double = 60.0) {
        self.fileURL = fileURL
        self.executor = executor
        self.backoffBase = backoffBase
        self.backoffCap = backoffCap
    }

    public func setReporter(_ r: @escaping OutboxReporter) {
        self.reporter = r
    }

    // MARK: - 落盘

    private struct Disk: Codable { var entries: [OutboxEntry] }

    /// journal 落盘。**这一步失败不上退避** —— outbox 自己都写不进去，
    /// 说明是硬件/权限问题，立即上报。
    private func persist() {
        guard let fileURL else { return }
        do {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            enc.outputFormatting = [.sortedKeys]
            try enc.encode(Disk(entries: entries)).write(to: fileURL)
        } catch {
            reporter?("outbox 落盘失败（硬件级，不退避）：" + error.localizedDescription)
        }
    }

    /// 重启后把没发完的读回来 —— 这正是「先存后做」的意义：
    /// 程序挂了，待发的活还在。
    public func load() {
        guard let fileURL,
              FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            entries = try dec.decode(Disk.self, from: Data(contentsOf: fileURL)).entries
        } catch {
            reporter?("outbox 读回失败：" + error.localizedDescription)
        }
    }

    // MARK: - 进 / 出

    /// 登记一条副作用。写进 journal 之后才返回 —— 「先存后做」的「先存」。
    public func enqueue(_ e: OutboxEntry) {
        entries.append(e)
        persist()
    }

    /// 待发条数（毒条不算）
    public var pending: Int {
        entries.filter { !$0.poisoned }.count
    }

    public var poisonedCount: Int {
        entries.filter { $0.poisoned }.count
    }

    public func allEntries() -> [OutboxEntry] { entries }

    /// 退避：2s → 4s → 8s → … 封顶。第 1 次失败等 base，第 n 次等 base×2^(n-1)
    private func backoff(attempts: Int) -> Double {
        let n = Double(max(1, attempts))
        return min(backoffBase * pow(2, n - 1), backoffCap)
    }

    /// 扫一遍：到期的试发；成败各自记账。
    /// 返回 (发了几条成功, 几条失败进退避, 几条标毒)。
    @discardableResult
    public func flush() async -> (sent: Int, retrying: Int, poisoned: Int) {
        var sent = 0, retrying = 0, newlyPoisoned = 0
        let now = Date()
        for i in entries.indices where !entries[i].poisoned {
            guard entries[i].nextTryAt <= now else { continue }
            do {
                try await executor(entries[i])
                entries.remove(at: i)
                sent += 1
                persist()
            } catch {
                entries[i].attempts += 1
                entries[i].lastError = error.localizedDescription
                if entries[i].attempts >= Self.poisonThreshold {
                    entries[i].poisoned = true
                    newlyPoisoned += 1
                    reporter?("outbox 条目连败 \(Self.poisonThreshold) 次，已标毒并停发：" +
                              "\(entries[i].kind.rawValue) → \(entries[i].target)（\(error.localizedDescription)）")
                    persist()
                } else {
                    // 没到毒线：按类型退避
                    let wait = backoff(attempts: entries[i].attempts)
                    entries[i].nextTryAt = now.addingTimeInterval(wait)
                    retrying += 1
                    persist()
                }
            }
        }
        return (sent, retrying, newlyPoisoned)
    }

    /// 后台循环：定期扫。测试里不要 start，手动 flush。
    public func start(interval: Double = 5.0) {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.flush()
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    public func stop() {
        flushTask?.cancel()
        flushTask = nil
    }
}
