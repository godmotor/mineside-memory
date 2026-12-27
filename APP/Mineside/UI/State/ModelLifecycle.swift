import Foundation

// MARK: - 策略
//
// 需求 §4.4「动态加载/卸载 ❌ 不存在」的落点。
//
// 这里**只管策略与状态机**，不碰任何后端协议；真正的加载/卸载动作在 `ModelHost`
// 的具体实现里（生产 = `OllamaModelHost`，验收台 = 自己的 host）。
//
// 三个参数都可注入（`idleUnloadSeconds` / `enabled` / `managedModels`），
// 时钟也可注入（`LifecycleClock`）——所以「空闲 T 秒」在验收台里**不真等**，
// 是 `VirtualClock.advance(by:)` 直接把虚拟时间推过去。

/// 空闲卸载策略。
struct ModelLifecyclePolicy: Equatable {
    /// 总开关。关掉时 `ModelLifecycleManager` 完全惰性：一次 host 调用都不发。
    var enabled: Bool = false
    /// 空闲多久卸载（T）。
    var idleUnloadSeconds: TimeInterval = 300
    /// 最小驻留：装载后不足这么久**不许**卸载（防「载入即卸载」的抖动）。
    var minResidencySeconds: TimeInterval = 60
    /// 退避倍数：卸载后很快又被重载 → 该模型的下一次空闲阈值乘这个数（上限见下）。
    var backoffFactor: Double = 2
    /// 退避上限。
    var maxIdleUnloadSeconds: TimeInterval = 1800
    /// 名单：只对这些模型生效。**空数组合法**，语义是「没有模型被托管」。
    /// 全部托管请用 `coversAllModels`。
    var managedModels: [String] = []
    /// `managedModels` 为空时的解释开关——空数组到底是「全管」还是「不管」会要人命，
    /// 所以不给默认歧义：默认 `managedModels = []` + `coversAllModels = true` = 全管。
    var coversAllModels: Bool = true

    func manages(_ model: String) -> Bool {
        if coversAllModels { return true }
        return managedModels.contains(model)
    }

    /// 全关（生产默认值）。`ModelLifecycleManager.shared` 出厂就是这个。
    static let disabled = ModelLifecyclePolicy(enabled: false)
}

// MARK: - 时钟

/// 可注入时钟。生产 = `SystemClock`；验收台 = `VirtualClock`（`advance` 推时间，不真 sleep）。
protocol LifecycleClock: AnyObject {
    var now: Date { get }
    /// 排一个延时回调，返回可取消句柄。
    /// 回调是 `async` —— 这样虚拟时钟能**按顺序 await 完**每一次触发，
    /// 断言才不是「赌 Task 调度」。
    func schedule(after delay: TimeInterval, _ body: @escaping @Sendable () async -> Void) -> LifecycleTimer
}

final class LifecycleTimer {
    private let lock = NSLock()
    private var onCancel: (() -> Void)?

    init(_ onCancel: @escaping () -> Void) { self.onCancel = onCancel }

    func cancel() {
        lock.lock()
        let f = onCancel
        onCancel = nil
        lock.unlock()
        f?()
    }
}

/// 生产时钟：真挂真 sleep。
final class SystemClock: LifecycleClock {
    var now: Date { Date() }

    func schedule(after delay: TimeInterval, _ body: @escaping @Sendable () async -> Void) -> LifecycleTimer {
        let box = CancellableTask()
        box.task = Task {
            do { try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000)) }
            catch { return }                    // 被取消 → 不触发
            if Task.isCancelled { return }
            await body()
        }
        return LifecycleTimer { box.cancel() }
    }

    private final class CancellableTask: @unchecked Sendable {
        var task: Task<Void, Never>?
        private let lock = NSLock()
        func cancel() { lock.lock(); let t = task; task = nil; lock.unlock(); t?.cancel() }
    }
}

/// 验收台时钟：时间由 `advance(by:)` 手动推进，`sleep` 一次都不发生。
final class VirtualClock: LifecycleClock {
    private final class Entry {
        let id: Int
        let due: Date
        let body: @Sendable () async -> Void
        var cancelled = false
        init(id: Int, due: Date, body: @escaping @Sendable () async -> Void) {
            self.id = id; self.due = due; self.body = body
        }
    }

    private var current: Date
    private var entries: [Entry] = []
    private var nextId = 0
    private let lock = NSLock()

    /// 被推进过的时间总量，供断言「确实等够了 T」。
    private(set) var advancedSeconds: TimeInterval = 0

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) { current = start }

    var now: Date { lock.lock(); defer { lock.unlock() }; return current }

    /// 还挂着的（未取消、未触发）定时器数——用来断言「防抖把 timer 取消了」。
    var pendingTimerCount: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.filter { !$0.cancelled }.count
    }

    func schedule(after delay: TimeInterval, _ body: @escaping @Sendable () async -> Void) -> LifecycleTimer {
        lock.lock()
        let e = Entry(id: nextId, due: current.addingTimeInterval(max(0, delay)), body: body)
        nextId += 1
        entries.append(e)
        lock.unlock()
        return LifecycleTimer { [weak self] in
            guard let self else { return }
            self.lock.lock(); e.cancelled = true; self.lock.unlock()
        }
    }

    /// 推进虚拟时间。到期回调**按到期顺序 await 完**再返回——
    /// 回到调用点时状态已经落定，断言不用等调度器。
    func advance(by delta: TimeInterval) async {
        advancedSeconds += delta
        let target = now.addingTimeInterval(delta)
        while true {
            lock.lock()
            let due = entries
                .filter { !$0.cancelled && $0.due <= target }
                .min { $0.due < $1.due }
            if let due { entries.removeAll { $0 === due } }
            lock.unlock()
            guard let due else { break }
            lock.lock()
            if due.due > current { current = due.due }
            lock.unlock()
            await due.body()
        }
        lock.lock()
        if target > current { current = target }
        lock.unlock()
    }
}

// MARK: - 被托管的模型宿主

/// 一次「驻留情况」的读数。
struct HostProbe: Equatable {
    var resident: Bool
    /// 驻留内存字节数。**拿不到就是 nil，不许拿 0 冒充**
    /// （和 `LatencyReadout` 的口径一致——没有测量不是测量到 0）。
    var bytes: Int?
}

/// 一个「能装模型、能卸模型、能报实际驻留内存」的后端。
///
/// 探测单独一个 `probe`（而不是 `isResident`/`residentBytes` 两个同步 getter）：
/// 真值要问一次后端（ollama 是 `/api/ps`），那必须 `async`；且「拿不到」与
/// 「拿到了是空」是两件事，用可选值区分。
protocol ModelHost: AnyObject {
    /// 埋点里的宿主机标识（如 `ollama:http://127.0.0.1:11434`）。
    var identifier: String { get }
    /// 确保模型已装载。已在则**幂等**（不得重复加载）。
    func load(_ model: String) async throws
    /// 卸载模型。不在则幂等。
    func unload(_ model: String) async throws
    /// 问一次后端现在的驻留情况。**问不到 → nil**（不猜、不假定成功）。
    func probe(_ model: String) async -> HostProbe?
}

/// 不托管任何东西的后端（远端 API / mock）。**它的存在本身就是一条诚实声明**：
/// 这些后端的内存不在本机，卸载是 no-op，不假称"降下来了"。
final class NullModelHost: ModelHost, @unchecked Sendable {
    let identifier: String
    init(identifier: String = "none") { self.identifier = identifier }
    func load(_ model: String) async throws {}
    func unload(_ model: String) async throws {}
    func probe(_ model: String) async -> HostProbe? { nil }
}

// MARK: - 管理器

/// 空闲卸载状态机。
///
/// 不绑 `@MainActor`（`HTTPLLMService` 从任意线程发请求），内部一把锁。
final class ModelLifecycleManager: @unchecked Sendable {

    /// 一次请求的凭据。请求期间模型被「钉住」，不会卸载。
    struct Ticket {
        let model: String
        let id: Int
        /// 这次请求是否真的触发了装载（冷启动 → 首字会慢，这是要如实报的成本）。
        let didLoad: Bool
    }

    private struct ModelState {
        var resident: Bool?                 // nil = 不知道
        var lastActivityAt: Date
        var armedTimer: LifecycleTimer?
        var backoff: Double = 1             // 退避倍数（作用于 idleUnloadSeconds）
        var fastReloads = 0                 // 卸载后很快就重载的次数
    }

    private let lock = NSLock()
    private var policy: ModelLifecyclePolicy
    private let clock: LifecycleClock
    private var host: ModelHost
    private let record: @Sendable (MetricsRecorder.ModelEvent) -> Void

    /// 读 host 引用：**只在没持锁的地方用**（`emit`、各 public 方法开头）。
    private var hostRef: ModelHost { lock.lock(); defer { lock.unlock() }; return host }

    private var states: [String: ModelState] = [:]
    private var inFlight: [String: Int] = [:]
    private var ticketSeq = 0

    init(policy: ModelLifecyclePolicy = .disabled,
         clock: LifecycleClock = SystemClock(),
         host: ModelHost = NullModelHost(),
         record: @escaping @Sendable (MetricsRecorder.ModelEvent) -> Void = { MetricsRecorder.shared.record($0) }) {
        self.policy = policy
        self.clock = clock
        self.host = host
        self.record = record
    }

    /// 生产单例。出厂**关着**（`policy.enabled == false`）：
    /// 启用方式见 `ServiceFactory.applyModelLifecycle(settings:)` 与文件末的说明。
    static let shared = ModelLifecycleManager()

    // MARK: 参数注入

    func update(policy newPolicy: ModelLifecyclePolicy) {
        lock.lock()
        policy = newPolicy
        let timers: [LifecycleTimer] = newPolicy.enabled
            ? []
            : states.compactMap { $0.value.armedTimer }
        if !newPolicy.enabled {
            for (m, var s) in states { s.armedTimer = nil; states[m] = s }
        }
        lock.unlock()
        // 关掉开关必须**同时撤掉已排的 timer**，否则关了还会卸一次（"我关了它怎么还在动"）。
        for t in timers { t.cancel() }
    }

    var currentPolicy: ModelLifecyclePolicy { lock.lock(); defer { lock.unlock() }; return policy }
    var hostIdentifier: String { hostRef.identifier }

    /// 换宿主 / 换策略（设置改了端点、验收台注入自己的 host）。**状态机一并清零**：
    /// 换了端点之后旧端点的「装载过」结论对新端点毫无意义。
    func reconfigure(host newHost: ModelHost, policy newPolicy: ModelLifecyclePolicy) {
        lock.lock()
        let endpointChanged = newHost.identifier != host.identifier
        let policyChanged = newPolicy != policy
        guard endpointChanged || policyChanged else { lock.unlock(); return }
        let timers: [LifecycleTimer] = endpointChanged ? states.compactMap { $0.value.armedTimer } : []
        host = newHost
        policy = newPolicy
        if endpointChanged {
            states.removeAll()
            inFlight.removeAll()
            loadCounts.removeAll()
            unloadCounts.removeAll()
            evictedAt.removeAll()
            lastLoadedAt.removeAll()
        } else if !newPolicy.enabled {
            for (m, var s) in states { s.armedTimer = nil; states[m] = s }
        }
        lock.unlock()
        for t in timers { t.cancel() }
    }

    /// 当前装着的模型名单（只读，验收台用）。
    var managedModelNames: [String] {
        lock.lock(); defer { lock.unlock() }
        return states.keys.sorted()
    }

    // MARK: 只读快照（验收台断言用）

    struct Snapshot: Equatable {
        var model: String
        var resident: Bool?
        var inFlight: Int
        var armedTimer: Bool
        var backoff: Double
        var loadCount: Int
        var unloadCount: Int
        var lastActivityAt: Date
    }

    private var loadCounts: [String: Int] = [:]
    private var unloadCounts: [String: Int] = [:]

    func snapshot(_ model: String) -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let s = states[model] ?? ModelState(resident: nil, lastActivityAt: clock.now)
        return Snapshot(model: model,
                        resident: s.resident,
                        inFlight: inFlight[model] ?? 0,
                        armedTimer: s.armedTimer != nil,
                        backoff: s.backoff,
                        loadCount: loadCounts[model] ?? 0,
                        unloadCount: unloadCounts[model] ?? 0,
                        lastActivityAt: s.lastActivityAt)
    }

    // MARK: 请求路径

    /// 请求开始：需要时装载，并在整个请求期间钉住模型。
    ///
    /// **不抛错**——这是刻意的。装载失败绝不能变成「聊天发不出去」：
    /// 后端自己会在真正请求时按需加载，这里失败只是白丢一次优化。
    func beginRequest(model: String) async -> Ticket {
        lock.lock()
        let p = policy
        var s = states[model] ?? ModelState(resident: nil, lastActivityAt: clock.now)
        s.armedTimer?.cancel()
        s.armedTimer = nil
        s.lastActivityAt = clock.now
        // 退避复位：如果这次装载距上次卸载已经够久，说明不是抖动
        if let evictedAt = evictedAt[model], clock.now.timeIntervalSince(evictedAt) >= p.minResidencySeconds {
            s.backoff = 1
            s.fastReloads = 0
        }
        inFlight[model, default: 0] += 1
        states[model] = s
        let managed = p.enabled && p.manages(model)
        let needsLoad = managed && (s.resident == false)
        let wasEvictedAt = evictedAt[model]
        lock.unlock()

        guard managed else {
            lock.lock(); let id = ticketSeq; ticketSeq += 1; lock.unlock()
            return Ticket(model: model, id: id, didLoad: false)
        }

        let h = hostRef
        if needsLoad {
            do {
                try await h.load(model)
            } catch {
                // 装载失败**绝不拖垮这一轮**：后端自己会在真正请求时按需加载。
                // 如实记一条 skip，并把状态打回「不知道」（不是 resident，也不谎称 evicted）。
                lock.lock(); states[model]?.resident = nil; lock.unlock()
                emit(kind: MetricsRecorder.ModelEvent.loadKind, model: model, reason: "load_failed",
                     idleMs: nil, bytesBefore: nil, bytesAfter: nil, ok: false,
                     error: error.localizedDescription)
                lock.lock(); let id = ticketSeq; ticketSeq += 1; lock.unlock()
                return Ticket(model: model, id: id, didLoad: false)
            }
            lock.lock()
            var st = states[model] ?? ModelState(resident: nil, lastActivityAt: clock.now)
            st.resident = true
            loadCounts[model, default: 0] += 1
            lastLoadedAt[model] = clock.now
            if let evAt = wasEvictedAt,
               clock.now.timeIntervalSince(evAt) < p.minResidencySeconds {
                // 快卸快装 = 抖动 → 把该模型的下一次空闲阈值翻倍（上限见策略）。
                st.fastReloads += 1
                st.backoff = min(p.backoffFactor * st.backoff,
                                 p.maxIdleUnloadSeconds / max(p.idleUnloadSeconds, 1))
            }
            states[model] = st
            evictedAt[model] = nil
            let idleMs = wasEvictedAt.map { clock.now.timeIntervalSince($0) * 1000 }
            lock.unlock()
            let after = await h.probe(model)
            emit(kind: MetricsRecorder.ModelEvent.loadKind, model: model, reason: "cold_start",
                 idleMs: idleMs, bytesBefore: nil, bytesAfter: after?.bytes,
                 verified: after != nil, ok: true, error: nil)
        }

        lock.lock(); let id = ticketSeq; ticketSeq += 1; lock.unlock()
        return Ticket(model: model, id: id, didLoad: needsLoad)
    }

    /// 请求结束：撤钉，空闲计时开始。
    ///
    /// `ok` = 这一轮请求是不是真的被后端服务了（HTTP 2xx / 流正常收尾）。
    /// 它只影响一件事：**模型还在不在内存里**——服务成功就等于它装上了，
    /// 失败就退回「不知道」。别把它当成"业务成功"的判据，这里不关心业务。
    func endRequest(_ ticket: Ticket, ok: Bool = true) {
        lock.lock()
        inFlight[ticket.model, default: 0] = max(0, (inFlight[ticket.model] ?? 1) - 1)
        var s = states[ticket.model] ?? ModelState(resident: nil, lastActivityAt: clock.now)
        s.lastActivityAt = clock.now
        let p = policy
        let idleCount = inFlight[ticket.model] ?? 0
        let managed = p.enabled && p.manages(ticket.model)
        let timer = s.armedTimer

        // **后端按需装载也要记进来**：本机 ollama 不是我们让它装的——请求一到它就装。
        // 一次**成功**的请求意味着模型确确实实在内存里，这不是猜；失败则把「知道」
        // 打回「不知道」（不谎称还在，也不谎称不在）。
        var becameResident = false
        if managed, s.resident != true {
            if ok {
                s.resident = true
                lastLoadedAt[ticket.model] = clock.now
                loadCounts[ticket.model, default: 0] += 1
                becameResident = true
            } else {
                s.resident = nil
            }
        }
        s.armedTimer = nil
        states[ticket.model] = s
        lock.unlock()

        timer?.cancel()
        if becameResident {
            emit(kind: MetricsRecorder.ModelEvent.loadKind, model: ticket.model, reason: "implicit",
                 idleMs: nil, bytesBefore: nil, bytesAfter: nil, verified: false, ok: true, error: nil)
        }

        guard managed, idleCount == 0 else { return }
        let threshold = effectiveIdleSeconds(ticket.model)
        let t = clock.schedule(after: threshold) { [weak self] in
            await self?.fireIdleUnload(ticket.model)
        }
        lock.lock()
        states[ticket.model]?.armedTimer = t
        lock.unlock()
    }

    /// 这一轮实际用的空闲阈值（含退避）。**埋点里报的是它，不是名义 T**。
    func effectiveIdleSeconds(_ model: String) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        let p = policy
        let base = p.idleUnloadSeconds
        let v = base * (states[model]?.backoff ?? 1)
        return min(v, max(p.maxIdleUnloadSeconds, base))
    }

    // MARK: 卸载

    private var evictedAt: [String: Date] = [:]

    /// 空闲到期。**所有条件在触发点重查**——排 timer 时的世界和触发时的世界不是同一个。
    func fireIdleUnload(_ model: String) async {
        lock.lock()
        let p = policy
        let s = states[model] ?? ModelState(resident: nil, lastActivityAt: clock.now)
        let idleCount = inFlight[model] ?? 0
        let idleFor = clock.now.timeIntervalSince(s.lastActivityAt)
        let threshold = min(p.idleUnloadSeconds * s.backoff, max(p.maxIdleUnloadSeconds, p.idleUnloadSeconds))
        states[model]?.armedTimer = nil
        lock.unlock()

        // 防抖 1：开关关了 / 不在名单 → 什么都不做
        guard p.enabled, p.manages(model) else {
            emit(kind: MetricsRecorder.ModelEvent.skipKind, model: model, reason: "not_managed",
                 idleMs: idleFor * 1000, bytesBefore: nil, bytesAfter: nil, ok: true, error: nil)
            return
        }
        // 防抖 2：请求又来了（钉住中）→ 放弃
        guard idleCount == 0 else {
            emit(kind: MetricsRecorder.ModelEvent.skipKind, model: model, reason: "in_flight",
                 idleMs: idleFor * 1000, bytesBefore: nil, bytesAfter: nil, ok: true, error: nil)
            return
        }
        // 防抖 3：触发点重算空闲时长，还没到就重新排一次（时钟被推快了 / 退避变了）
        guard idleFor >= threshold else {
            let remain = threshold - idleFor
            let t = clock.schedule(after: remain) { [weak self] in await self?.fireIdleUnload(model) }
            lock.lock(); states[model]?.armedTimer = t; lock.unlock()
            emit(kind: MetricsRecorder.ModelEvent.skipKind, model: model, reason: "not_idle_enough",
                 idleMs: idleFor * 1000, bytesBefore: nil, bytesAfter: nil, ok: true, error: nil)
            return
        }
        // 防抖 4：最小驻留——装载后不足 minResidency 不许卸（防「载入即卸载」抖动）
        let loadStamp = lastLoadedAt[model]
        let sinceLoad = loadStamp.map { clock.now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        guard sinceLoad >= p.minResidencySeconds else {
            let remain = max(0, p.minResidencySeconds - sinceLoad)
            let t = clock.schedule(after: remain) { [weak self] in await self?.fireIdleUnload(model) }
            lock.lock(); states[model]?.armedTimer = t; lock.unlock()
            emit(kind: MetricsRecorder.ModelEvent.skipKind, model: model, reason: "min_residency",
                 idleMs: idleFor * 1000, bytesBefore: nil, bytesAfter: nil, ok: true, error: nil)
            return
        }

        let h = hostRef
        let before = await h.probe(model)
        do {
            try await h.unload(model)
        } catch {
            emit(kind: MetricsRecorder.ModelEvent.unloadKind, model: model, reason: "idle",
                 idleMs: idleFor * 1000, bytesBefore: before?.bytes, bytesAfter: nil,
                 verified: false, ok: false, error: error.localizedDescription)
            return
        }

        // 卸载**必须复核**：说"降下来了"之前先问后端是不是真没了。
        // 复核拿不到结果（nil）时如实记 verified:false + bytesAfter:nil，**不假定成功**。
        let after = await h.probe(model)
        let stillThere = after?.resident ?? false
        lock.lock()
        states[model]?.resident = after?.resident
        if after?.resident == false {
            unloadCounts[model, default: 0] += 1
            evictedAt[model] = clock.now
        }
        lock.unlock()
        emit(kind: MetricsRecorder.ModelEvent.unloadKind, model: model,
             reason: stillThere ? "still_resident_after_unload" : "idle",
             idleMs: idleFor * 1000, bytesBefore: before?.bytes, bytesAfter: after?.bytes,
             verified: after != nil, ok: after?.resident == false,
             error: stillThere ? "卸载后复核仍报告驻留" : nil)
    }

    private var lastLoadedAt: [String: Date] = [:]

    private func emit(kind: String, model: String, reason: String, idleMs: Double?,
                      bytesBefore: Int?, bytesAfter: Int?, verified: Bool = false,
                      ok: Bool, error: String?) {
        record(MetricsRecorder.ModelEvent(
            kind: MetricsRecorder.ModelEvent.kind,
            ts: MetricsRecorder.iso(),
            event: kind,
            model: model,
            host: hostRef.identifier,
            reason: reason,
            idleMs: idleMs,
            residentBytesBefore: bytesBefore,
            residentBytesAfter: bytesAfter,
            verified: verified,
            ok: ok,
            error: error))
    }

    /// 立即卸载（不看空闲）。验收台用它模拟「进程重启」把状态机归零。
    func unloadNow(_ model: String, reason: String = "manual") async {
        lock.lock()
        inFlight[model] = 0
        let armed = states[model]?.armedTimer
        states[model]?.armedTimer = nil
        lock.unlock()
        armed?.cancel()
        let h = hostRef
        let before = await h.probe(model)
        try? await h.unload(model)
        let after = await h.probe(model)
        lock.lock()
        states[model]?.resident = after?.resident
        evictedAt[model] = clock.now
        unloadCounts[model, default: 0] += 1
        lock.unlock()
        emit(kind: MetricsRecorder.ModelEvent.unloadKind, model: model, reason: reason,
             idleMs: nil, bytesBefore: before?.bytes, bytesAfter: after?.bytes,
             verified: after != nil, ok: after?.resident == false, error: nil)
    }
}

extension ModelLifecycleManager {
    /// 一次请求的配对包装：装载 → 跑 body → 撤钉起空闲计时。
    /// `body` 抛错也撤钉（否则一次失败会把模型永远钉住，永远不许卸）。
    func withModel<T>(_ model: String, _ body: () async throws -> T) async rethrows -> T {
        let ticket = await beginRequest(model: model)
        defer { endRequest(ticket) }
        return try await body()
    }
}
