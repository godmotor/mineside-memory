import Combine
import Foundation
import SwiftUI

@MainActor
final class ChatViewModel: ObservableObject {
    let characterId: UUID
    /// 角色的记录一变（换头像、改人设、换音色）就跟着转发一次，
    /// 否则从 `appState.characters` 里算出来的 `character` 变了，
    /// 气泡上的头像却不会重画 —— 用户看到的就是「保存了但界面没反应」。
    private var characterObservation: AnyCancellable?

    weak var appState: AppState? {
        didSet { observeCharacters() }
    }

    /// 装载历史期间不要回写磁盘（刚读出来的东西原样写回去是纯浪费）。
    private var isLoadingHistory = false

    @Published var messages: [Message] = [] {
        didSet {
            guard !isLoadingHistory else { return }
            // 流式分片每个都触发 didSet；走节流合并，一轮最多落几次盘（需求 §2.3 持久化）。
            MessageStore.scheduleSave(messages, characterId: characterId)
        }
    }
    @Published var inputText: String = ""
    @Published var isStreaming: Bool = false
    @Published var errorMessage: String?
    @Published private(set) var bridgeUnavailable = false
    @Published var ttsPlayingMessageId: UUID?

    /// 这一轮的情绪（需求 §2.2 交互 2）。**两层口径的落定结果**：
    /// ① 模型首行的 `[[mood:…]]` 标注（优先）；② 缺失/非法时确定性分类器兜底。
    /// nil = 本轮还没有明确情绪——舞台这时显示 `thinking`（生成中）/ `neutral`。
    ///
    /// 类型用 `EmotionMood`（Services/Emotion）而不是 `AvatarRuntimeState.Mood`：
    /// State 层不反向依赖 Views/Stage 的类型（那样只编 State 的验收台会编不过）。
    @Published var mood: EmotionMood?
    /// 本轮的情绪管线：从流里剥掉 `[[mood:…]]`（标注绝不进历史/字幕/TTS/记忆写入），并落定情绪。
    private var emotionPipeline = EmotionPipeline()

    /// 本会话的状态块注入器（spec §2 的 `[STATE_BLOCK]` 尾部件）。
    /// **按会话持有**（不是全局量）：并行两条流会互相盖掉全局槽（本仓踩过）。
    /// 懒建：关着开关的会话不该为它付一次构造（含一条默认块渲染）。
    private var stateBlockSession: StateBlockSession?

    /// 取（必要时建）本会话的状态块注入器。
    func stateBlock(for settings: AppSettings) -> StateBlockSession {
        if let s = stateBlockSession { return s }
        let s = StateBlockSession()
        stateBlockSession = s
        return s
    }

    /// 当前 LLM 服务实例（取消时要能在 URLSession 层断掉它）
    private var llmService: LLMService?
    /// 当前流式任务句柄
    private var streamTask: Task<Void, Never>?
    /// 流代际：取消/新一轮都会 +1。流内的回调只在代际未变时才写回状态，
    /// 这样「点了停止之后不再冒出任何 chunk」是结构上成立的，而不是靠时序运气。
    private var streamGeneration = 0

    /// 当前 TTS 合成+播放任务（打断时 cancel）
    private var ttsTask: Task<Void, Never>?
    /// 当前朗读用的 TTS 服务实例。**必须留着**：`ttsTask.cancel()` 只取消 Swift 侧的等待，
    /// 真正把在飞的 HTTP 合成请求断掉要靠它自己的 `cancel()`（见 `HTTPTTSService.cancel`）。
    private var ttsService: TTSService?
    /// 「没有语音模型」每次启动只说一次——自动朗读每轮都会走到这里，不该每轮弹一遍
    private var didWarnMissingVoiceModel = false
    /// 朗读失败同理，只提示一次，不刷屏
    private var didWarnSpeechFailure = false

    // MARK: Toast（聊天页顶部滑出提示）
    @Published var toastText: String?
    @Published var toastOffset: CGFloat = -80

    var character: Character? {
        appState?.characters.first { $0.id == characterId }
    }

    /// 这个会话累计花掉的 token（输入 + 输出）。
    /// 只统计**有记录**的那几条：老消息没有用量就是 0，不按字数估。
    var totalTokens: Int {
        messages.reduce(0) { $0 + ($1.promptTokens ?? 0) + ($1.completionTokens ?? 0) }
    }

    var tokenBreakdown: (prompt: Int, completion: Int, counted: Int) {
        var p = 0, c = 0, n = 0
        for m in messages {
            guard let pi = m.promptTokens, let co = m.completionTokens else { continue }
            p += pi; c += co; n += 1
        }
        return (p, c, n)
    }

    /// 订阅角色列表：只要任何一个角色的记录变了，就通知本会话的视图重画。
    /// 只在自己这个角色真的变了时才转发（别的角色换头像不该刷新整个会话）。
    private func observeCharacters() {
        characterObservation = appState?.$characters
            .map { [characterId] list in list.first { $0.id == characterId } }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// 顶部状态栏副标题
    var statusSubtitle: String {
        "在线"
    }

    /// 判断某条消息是否为"最新一条 assistant 消息"（含正在流式的）
    func isLastAssistant(idx: Int) -> Bool {
        guard idx == messages.count - 1 else { return false }
        return messages[idx].role == .assistant
    }

    init(characterId: UUID, appState: AppState) {
        self.characterId = characterId
        self.appState = appState
    }

    // MARK: - Toast

    func showToast(_ text: String) {
        toastText = text
        toastOffset = 0
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            await MainActor.run { self?.toastOffset = -80 }
            try? await Task.sleep(for: .milliseconds(400))
            await MainActor.run { self?.toastText = nil }
        }
    }

    private func currentLLMService() -> LLMService? {
        guard let appState else { return nil }
        return ServiceFactory.makeLLM(settings: appState.settings)
    }

    /// 埋点里的后端标识（mock / api:<名> / ollama:<模型>）。
    nonisolated static func backendLabel(_ settings: AppSettings) -> String {
        if settings.useMockLLM { return "mock" }
        if settings.isUsingApiModel, let c = settings.currentApiModel { return "api:\(c.name)" }
        return "ollama:\(settings.llmModel)"
    }

    func loadHistory() {
        isLoadingHistory = true
        messages = MessageStore.loadMessages(characterId: characterId)
        isLoadingHistory = false
    }

    // MARK: - 发送消息

    func retryBridgeMessage(_ messageId: UUID) {
        guard !isStreaming,
              let failed = messages.first(where: { $0.id == messageId }),
              let userId = failed.retryUserMessageId,
              let user = messages.first(where: { $0.id == userId }) else { return }
        let draft = inputText
        inputText = user.content
        send(imagePaths: user.imagePaths, retryUser: user)
        inputText = draft
    }

    /// 这个会话属于哪个渠道（应用内 / QQ / 微信）。
    var channel: InteractionChannel = .inApp

    func send(imagePaths: [String]? = nil, retryUser: Message? = nil) {
        // 每一轮都在这里记一笔：这一轮属于哪个渠道、多长。
        let _t0 = Date()
        defer {
            ChannelObservability.record(channel, kind: "turn",
                                        detail: "send",
                                        millis: Int(Date().timeIntervalSince(_t0) * 1000))
        }
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasImages = imagePaths != nil && !imagePaths!.isEmpty
        guard (!text.isEmpty || hasImages), !isStreaming, let character else { return }

        // 用户发了新的一条 = 上一轮还在念的立刻打断（需求 §2.2 交互 6）
        interruptSpeech()

        let userMessage = retryUser ?? Message(characterId: characterId, role: .user, content: text, imagePaths: imagePaths)
        if retryUser == nil { messages.append(userMessage) }
        else { messages.removeAll { $0.retryUserMessageId == userMessage.id } }

        let assistantMessage = Message(characterId: characterId, role: .assistant, content: "", isStreaming: true)
        messages.append(assistantMessage)
        let assistantMessageId = assistantMessage.id

        inputText = ""
        isStreaming = true
        errorMessage = nil

        // 新一轮：情绪从零开始。**上一轮的判定结果不许延续到这一轮**——
        // 否则一发新消息，舞台会先亮出上一轮的表情，再切 thinking。
        emotionPipeline = EmotionPipeline()
        mood = nil

        guard let service = currentLLMService() else {
            isStreaming = false
            errorMessage = "服务初始化失败"
            // 不留一个永远转圈的空气泡
            messages.removeAll { $0.id == assistantMessageId }
            return
        }
        llmService = service
        streamGeneration += 1
        let generation = streamGeneration

        let snapshot: [Message]
        if retryUser != nil, let index = messages.firstIndex(where: { $0.id == userMessage.id }) {
            snapshot = Array(messages[...index])
        } else {
            snapshot = messages
        }
        let settings = appState?.settings ?? AppSettings()
        // ① 埋点：本轮 trace。**必须在任何检索/写入之前建**——它要收五处填的东西，
        // 建晚了 `in` 段（发送那一刻的题面统计）就没了。轮号在轮末与 metrics 一起定。
        // 它只在本轮内存活（末段 `emit()` 落盘），**不跨轮、不落全局**。
        //
        // 注意它**不写 `MemoryTrace.current`**：用户在上一条还在流的时候又发一条时，
        // 两条流会并行，而 `MemoryTrace.current` 是**全局一个坑**——后发的那条会把坑占了，
        // 于是先前那条的 `rememberExchange` 把数据记到新一轮头上（实测过：`store` 段恒 0）。
        // 所以 `current` 只在**轮末写入那一小段同步区间**里指过来（见 `rememberExchange` 附近）。
        let trace = MemoryTraceReporter(characterId: characterId)
        trace.recordIn(question: text)
        // 记忆层开启且库可用 → 走 `<记忆>+[检索结果]+[问题]` 分层格式；否则回落原路径。
        let turn = prepareTurn(question: text, trace: trace)
        let memoryOn = turn != nil
        let layered = turn?.prompt
        let hits = turn?.hits ?? 0
        // 这一轮喂了哪几条事实。**存局部量、不存实例属性**（同上：两条流并行会互相盖）。
        let promptedFactIds = turn?.promptedFactIds ?? []
        let backend = Self.backendLabel(settings)
        let started = Date()

        streamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var ttftMs: Double?
            var chunks = 0
            var chars = 0
            var cancelled = false
            var failure: String?

            // 先过 agent：判意图 → 能办的（真工具或 mock）当场办完 → 不能办的明说。
            // 这一层不改她的人格，也不替她编台词：办完只回一句结果，其余交回桥。
            // 多步活：先给一句即时反馈，再去派细胞（拆图 + 并发执行要几十秒，
            // 空气泡一直转会被当成卡死）。
            let selen = ObservatoryStore.shared?.runtime?.selen
            if let selen, !hasImages, MissionDetector.looksLikeMission(text),
               let idx = self.messages.firstIndex(where: { $0.id == assistantMessageId }) {
                _ = selen
                self.messages[idx].content = "……这活我拆一下，稍等。"
            }
            // 一行日志：用户说任务话时，能不能真的派出去，全看这两个值。
            // 排查现场时不用猜（cua 抓不到窗口、AX 读不到输入框这类情况都遇到过）。
            NSLog("[mission] selen=%@ 判据=%@ owner=%@ 文本前 20=%@",
                  selen == nil ? "未装配" : "已装配",
                  MissionDetector.looksLikeMission(text) ? "命中" : "不命中",
                  settings.selenUserId,
                  String(text.prefix(20)))
            let agentOutcome = await ChatAgent.run(text, selen: selen,
                                                   owner: PersonID(settings.selenUserId))

            do {
                // B1：按时间段回顾的问题先查一次 KB（见 `KBRecall`）。Selen 桥不走这里：
                // 桥只收 `text`，证据拼进去会被记成用户说的话。
                var sendSnapshot = snapshot
                var sendPrompt = layered
                var cannedReply: String?
                var missionBrief: String?
                switch agentOutcome {
                case .handled(let reply, _), .refused(let reply, _):
                    cannedReply = reply
                case .delegated(let brief, _):
                    // **不直接当台词**：执行层的汇报塞进上下文，让 Selen 自己讲。
                    // 直接贴出去的话，她会突然变成在念工单（"验收 3/3 通过"）。
                    missionBrief = brief
                case .conversation:
                    break
                }
                if let brief = missionBrief, let bridge = service as? SelenBridgeService {
                    // Selen 的心智在 qq-bot 那边：结果写回**她的上下文**，
                    // 再由她自己的模型开口。App 这边不替她说话（否则就是两个脑子）。
                    let gist = brief.count > 600 ? String(brief.prefix(600)) + "…" : brief
                    try? await bridge.note(
                        "（刚才那件事我已经派人做完了，结果在这里：\n\(gist)）",
                        settings: settings)
                } else if let brief = missionBrief {
                    let note = Message(
                        characterId: characterId, role: .system,
                        content: """
                        （你刚才派的活已经做完了。执行层交回来的原话在下面 —— 那是工单，不是你的话。
                        用你自己的语气跟他说结果：一两句就够，提一下东西放哪了、成没成。
                        别念格式、别写「验收通过/节点/细胞/DAG/凭据」这类词，也别把原话抄一遍。

                        \(brief)）
                        """)
                    var withBrief = sendSnapshot
                    withBrief.append(note)
                    sendSnapshot = withBrief
                }
                if cannedReply == nil, !(service is SelenBridgeService), KBRecall.shouldConsult(text),
                   let grounding = await KBRecall.consult(text) {
                    if grounding.isEmpty {
                        cannedReply = KBRecall.emptyReply(grounding)
                    } else {
                        let block = KBRecall.render(grounding)
                        if let p = sendPrompt { sendPrompt = KBRecall.inject(block, intoLayered: p) }
                        else { sendSnapshot = KBRecall.inject(block, into: snapshot) }
                    }
                }
                let stream: AsyncThrowingStream<String, Error>
                if let cannedReply {
                    // 没有记录 → 不调模型，直接说没有（走同一条收尾：剥离器 / 埋点 / 记忆写入照旧）
                    stream = AsyncThrowingStream { $0.yield(cannedReply); $0.finish() }
                } else {
                    stream = service.streamChat(messages: sendSnapshot, settings: settings,
                                                character: character, promptOverride: sendPrompt)
                }
                for try await chunk in stream {
                    guard generation == self.streamGeneration, !Task.isCancelled else {
                        cancelled = true
                        break
                    }
                    if ttftMs == nil { ttftMs = Date().timeIntervalSince(started) * 1000 }
                    chunks += 1
                    chars += chunk.count          // 埋点口径不变：仍数**收到的原始分片字符数**
                    // 情绪标注从流里剥掉之后才进 messages：历史 / 字幕 / TTS / 记忆写入
                    // 读到的都是**可见文本**，标注不会漏到任何一个面上（需求 §2.2 交互 2）。
                    let visible = self.emotionPipeline.ingest(chunk)
                    // 标注一到就上舞台：它比泛泛的"正在思考"更明确（优先级见 `EmotionPipeline.stageMood`）。
                    if let annotated = self.emotionPipeline.annotatedMood { self.mood = annotated }
                    if !visible.isEmpty, let idx = self.messages.firstIndex(where: { $0.id == assistantMessageId }) {
                        self.messages[idx].content += visible
                    }
                }
                if generation != self.streamGeneration { cancelled = true }
                if generation == self.streamGeneration, service is SelenBridgeService {
                    self.bridgeUnavailable = false
                }
            } catch is CancellationError {
                cancelled = true
            } catch {
                failure = error.localizedDescription
                if generation == self.streamGeneration {
                    self.errorMessage = "LLM 错误：\(error.localizedDescription)"
                    if let bridgeError = error as? SelenBridgeError,
                       case .unreachable = bridgeError,
                       let idx = self.messages.firstIndex(where: { $0.id == assistantMessageId }) {
                        self.bridgeUnavailable = true
                        self.messages[idx].bridgeUnreachable = true
                        self.messages[idx].retryUserMessageId = userMessage.id
                    }
                }
            }

            let stillCurrent = generation == self.streamGeneration

            // 流收尾：剥离器里可能还压着"看起来像标注开头"的尾巴，这时必须交出来——
            // 否则回复的最后几个字会被静默吞掉（半截 token 的挂起是有代价的，这里就是付出的那一半）。
            // 收尾同时给出这一轮的情绪：标注优先，否则确定性分类器兜底。
            let verdict = self.emotionPipeline.finish()
            if !verdict.tail.isEmpty, stillCurrent,
               let idx = self.messages.firstIndex(where: { $0.id == assistantMessageId }) {
                self.messages[idx].content += verdict.tail
            }

            var replyText = ""
            if case .conversation = agentOutcome, stillCurrent {
                ChatTurnTrace.shared.stage("brain.decision.created", "交给桥：由她的心智决定回不回")
            }
            if let idx = self.messages.firstIndex(where: { $0.id == assistantMessageId }) {
                replyText = self.messages[idx].content
                if stillCurrent { self.messages[idx].isStreaming = false }
                if replyText.isEmpty && self.messages[idx].bridgeUnreachable != true {
                    self.messages.remove(at: idx)       // 一个字的占位不留
                } else if stillCurrent, settings.translationEnabled, !replyText.isEmpty {
                    await self.translateMessage(at: idx, settings: settings)
                }
            }
            if stillCurrent, !replyText.isEmpty {
                ChatTurnTrace.shared.stage("mouth.response.generated", String(replyText.prefix(60)))
            }
            // 这一轮用了多少 token：服务端给了就记在消息上，没给就留空。
            if let idx = self.messages.firstIndex(where: { $0.id == assistantMessageId }),
               let usage = (service as? SelenBridgeService)?.lastUsage {
                self.messages[idx].promptTokens = usage.prompt
                self.messages[idx].completionTokens = usage.completion
            }

            if stillCurrent {
                self.isStreaming = false
                self.llmService = nil
                self.streamTask = nil
                // 情绪落定（需求 §2.2 交互 2）：标注优先 → 规则兜底 → neutral。
                self.mood = verdict.mood
                // 回复结束 → **自动朗读**（需求 §2.2 交互 1）。
                // 被取消的轮次不念（用户按了停止还出声，那"停止"就没停）；
                // 已经开始念这条的也不再重来。
                // 语音：优先播她自己给出的音频（唱歌），其次是「她选择开口」的那一轮。
                // 这两条都不成立时保持安静 —— 在 QQ 上她也不是每条都发语音，
                // 界面无条件朗读会让 App 里的她和 QQ 上的她变成两个人。
                let bridge = service as? SelenBridgeService
                if let idx = self.messages.firstIndex(where: { $0.id == assistantMessageId }) {
                    self.messages[idx].voiceNote = bridge?.lastVoiceTurn
                }
                if let path = bridge?.lastAudioPaths.first, !path.isEmpty,
                   let idx = self.messages.firstIndex(where: { $0.id == assistantMessageId }) {
                    self.messages[idx].ttsAudioPath = path
                    self.messages[idx].voiceNoteIsSong = true
                } else if !cancelled, self.ttsPlayingMessageId == nil,
                          bridge?.lastVoiceTurn == true {
                    self.autoSpeakReply(messageId: assistantMessageId, text: replyText)
                }
            }
            // 一轮结束 → 立即落盘（流式期间的写是节流的）
            MessageStore.flush(characterId: self.characterId)

            // 记忆写入：用户侧 + 助手侧。失败只记日志，绝不冒泡。
            // ② ③ 两段埋点由 `MemoryContext.remember` 填，它从 `MemoryTrace.current` 拿 reporter。
            // **只在这个同步区间里把 current 指过来**（一设一写一清，中间没有 await），
            // 所以并行的另一条流不会在这个窗口里穿插；窗口之外 `current` 恒 nil，
            // 于是"直接调 remember 的离线台"也不会把数据记到别人头上。
            var facts = 0
            if memoryOn {
                MemoryTrace.current = trace
                facts = self.rememberExchange(userText: text, replyText: replyText)
                MemoryTrace.current = nil
            }

            // 埋点：首字延迟 / 本轮耗时 / 字符数
            let elapsedMs = Date().timeIntervalSince(started) * 1000
            let metrics = MetricsRecorder.shared.record(MetricsRecorder.shared.makeTurn(
                characterId: self.characterId,
                backend: backend,
                ttftMs: ttftMs,
                totalMs: elapsedMs,
                chars: chars,
                chunks: chunks,
                memoryEnabled: memoryOn,
                memoryFacts: facts,
                retrievalHits: hits,
                cancelled: cancelled,
                error: failure))

            // ⑥ gen 段 + 落盘。`citedFactIds` 要回复文本，只有这里拿得到。
            // trace 的轮号**跟着 metrics 那一轮**走，不许自己再数一个——两边对不上就没法联查。
            trace.recordGen(ttftMs: ttftMs, totalMs: elapsedMs, chars: replyText.count,
                            citedFactIds: self.citedFactIds(reply: replyText,
                                                            promptedIds: promptedFactIds))
            trace.assignTurn(metrics.turn)
            trace.emit()
        }
    }

    private func translateMessage(at idx: Int, settings: AppSettings) async {
        guard let service = currentLLMService() else { return }
        let text = messages[idx].content
        do {
            let translated = try await service.translate(text: text, targetLang: settings.translationTargetLang, settings: settings)
            if idx < messages.count, messages[idx].content == text {
                messages[idx].translation = translated
            }
        } catch {
            // 静默失败
        }
    }

    /// 停止生成。
    ///
    /// 四件事缺一不可：① **音频立即停 + 在飞的 TTS 合成中止**（需求 §2.2 交互 6：
    /// 按停止就该马上安静）；② 代际 +1（此后流内回调一律写不回来）；③ 取消持有流的 Task；
    /// ④ `LLMService.cancel()` → URLSessionTask.cancel()（上游真正断连）。
    /// 只做 ② = 表面停，上游还在跑；只做 ③④ 不换代际 = 在途 chunk 还可能落库。
    func cancelSend() {
        interruptSpeech()               // ① 先静音，别让人一边等"停止"一边听它念完
        streamGeneration += 1
        streamTask?.cancel()
        llmService?.cancel()
        streamTask = nil
        llmService = nil

        isStreaming = false
        if let idx = messages.lastIndex(where: { $0.isStreaming }) {
            messages[idx].isStreaming = false
            if messages[idx].content.isEmpty {
                messages.remove(at: idx)
            }
        }
        MessageStore.flush(characterId: characterId)
    }

    // MARK: - 朗读（TTS）

    /// 手动播放某条消息的语音。
    /// 再点一次正在播的那条 = 停止；点另一条 = 打断上一条（不叠加）。
    func playTTS(for messageId: UUID) {
        if ttsPlayingMessageId == messageId {
            // 同一句再点一次 = 暂停 / 继续，不是停止 —— 微信、QQ 都是这个行为。
            // 想彻底停下就切到别的消息，或者离开聊天页（`stopTTS`）。
            if AudioPlaybackService.shared.isPlaying {
                AudioPlaybackService.shared.pause()
            } else {
                AudioPlaybackService.shared.resume()
            }
            return
        }
        guard let msg = messages.first(where: { $0.id == messageId }) else { return }
        if let path = msg.ttsAudioPath, !path.isEmpty, let settings = appState?.settings {
            stopTTS()
            ttsPlayingMessageId = messageId
            playMouthSpeech(VoiceGateway.Clip(audioPath: path), text: msg.content,
                            messageId: messageId, trigger: .manual, settings: settings)
            return
        }
        guard !msg.content.isEmpty, msg.voiceNoteIsSong != true else { return }
        speak(text: msg.content, messageId: messageId, trigger: .manual)
    }

    /// 拖动语音气泡的进度条。
    ///
    /// 只对「当前这条」生效：别的气泡上的拖动是从零开始的假进度，
    /// 拖了也只会让音频从奇怪的位置响起来。
    func seekTTS(to fraction: Double, messageId: UUID) {
        guard ttsPlayingMessageId == messageId else { return }
        AudioPlaybackService.shared.seek(toFraction: fraction)
    }

    /// 语音气泡上的「转文字」。
    ///
    /// 她说话时 `content` 本来就有字，所以默认只做「展开 / 收起」，
    /// 不跑识别 —— 明明有原文还去识别一遍，等于让模型猜自己刚说过的话。
    /// 只有**纯音频**（没有文字）才真的调本地 whisper。
    func toggleTranscript(for messageId: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == messageId }) else { return }

        if messages[idx].transcript != nil {
            messages[idx].transcript = nil
            return
        }

        let content = EmotionTagParser.displayText(messages[idx].content)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !content.isEmpty {
            messages[idx].transcript = content
            return
        }

        guard let path = messages[idx].ttsAudioPath, !path.isEmpty else { return }
        messages[idx].transcript = "识别中…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let text = await SpeechTranscriptService.transcribe(audioPath: path)
            guard let i = self.messages.firstIndex(where: { $0.id == messageId }) else { return }
            self.messages[i].transcript = text ?? "（没听清）"
        }
    }

    /// 助手回复结束后**自动朗读**（需求 §2.2 交互 1）。
    ///
    /// 三道闸：① 设置里开着 `autoSpeakReplies`；② 回复非空；
    /// ③ 这轮没被取消（用户按了停止还念，就是"停止"没停）。
    // MARK: - 晚到的消息（唱歌 / 失败通知）

    /// 她那边一轮 /chat 只回「当下说的话」。唱歌要下载 + 换声，几分钟后才出声，
    /// 那条成品（或者「这次没唱成」）走 /outbox。界面按游标取，不丢。
    private var outboxTask: Task<Void, Never>?
    private var outboxCursor = 0
    private var outboxClient: SelenBridgeService?

    func startOutboxPolling() {
        guard outboxTask == nil, let appState else { return }
        let base = appState.settings.selenBridgeURL
        guard let url = URL(string: base) else { return }
        outboxClient = SelenBridgeService(baseURL: url)

        outboxTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let client = self.outboxClient else { break }
                if let page = try? await client.outbox(since: self.outboxCursor) {
                    self.absorb(page)
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func stopOutboxPolling() {
        outboxTask?.cancel()
        outboxTask = nil
    }

    /// 只收她这一轮之后新出现的消息；已经在列表里的（同一句 + 同一时间窗）不再加一遍。
    private func absorb(_ page: SelenBridgeService.OutboxPage) {
        if let c = page.cursor { outboxCursor = c }
        for m in page.messages {
            let text = (m.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let audio = m.voices?.first
            guard !text.isEmpty || audio != nil else { continue }
            let recent = messages.suffix(6)
            if !text.isEmpty, recent.contains(where: { $0.content == text }) { continue }

            var msg = Message(characterId: characterId, role: .assistant, content: text)
            if let audio, !audio.isEmpty {
                msg.ttsAudioPath = audio
                msg.voiceNoteIsSong = true
            }
            messages.append(msg)
        }
        MessageStore.flush(characterId: characterId)
    }

    func autoSpeakReply(messageId: UUID, text: String) {
        guard let appState, appState.settings.autoSpeakReplies else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        speak(text: text, messageId: messageId, trigger: .auto)
    }

    /// 预热语音：打开会话时后台先合成一句，把模型与参考音特征拉进内存。
    ///
    /// 为什么要预热：GPT-SoVITS 第一次合成要把权重换进内存、抽参考音的
    /// semantic token，本机（16GB、swap 常年吃满）实测冷启动一句要 20-30 秒。
    /// 用户在聊天页等第一句话时，等的是这段时间 —— 而它和这句话毫无关系。
    ///
    /// 只跑一次（每个进程），不占界面状态、失败也不提示：预热本来就是尽力而为。
    private static var didPrewarmVoice = false

    func prewarmVoice() {
        guard !Self.didPrewarmVoice else { return }
        Self.didPrewarmVoice = true

        // 用 @MainActor 的 Task（不是 detached）：只要求它在主 actor 上排队，
        // 里面的 await 不会挡住主线程，也不用把 ObservatoryStore 跨 actor 传。
        Task { @MainActor in
            // 进页面那一刻运行时可能还没装配完（boot 是异步的）。
            // 等一会儿再叫它，别把「还没起来」当成「预热失败」——
            // 之前就是直接 return，而且标记已经置位，于是永远不会再试。
            var waited = 0
            while !VoiceGateway.shared.isAttached && waited < 60 {
                try? await Task.sleep(for: .milliseconds(500))
                waited += 1
            }
            guard VoiceGateway.shared.isAttached else {
                Self.didPrewarmVoice = false
                NSLog("[chat] 语音预热跳过：嘴还没接上")
                return
            }
            let t0 = Date()
            let speech = await VoiceGateway.shared.speak("嗯。")
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            NSLog("[chat] 语音预热 %@，%d ms（不占界面，失败也无提示）",
                  speech == nil ? "失败" : "完成", ms)
        }
    }

    /// 说话。**语音归嘴**（`MouthDomain`）：挑音色、合成、以后接 RVC 都在那边，
    /// 界面只负责把音频播出来。
    ///
    /// 为什么不让界面自己调 TTS：那样「她在 QQ 上的声音」和「她在 App 里的声音」
    /// 是两套参数（情绪参考音只有嘴知道），听起来像两个人。这也是本仓之前的形态。
    private func speak(text: String, messageId: UUID, trigger: SpeechMetrics.Trigger) {
        guard let appState else { return }
        stopTTS()                       // 任何一次新朗读都先打断上一次（不叠加）

        // 情绪：优先用她那边报的（真实状态，来自 selen_emotion），
        // 没有再退回本轮的 mood 标注。都拿不到就让嘴用自己的。
        let emotion = (llmService as? SelenBridgeService)?.lastEmotion ?? mood?.rawValue

        // 嘴由 Views 层在启动时接进 VoiceGateway —— State 层不认识观测台，
        // 也不该认识（那会让「只编 State」的验收台编不过）。
        if VoiceGateway.shared.isAttached {
            ttsPlayingMessageId = messageId
            ttsTask = Task { @MainActor [weak self] in
                guard let self else { return }
                if let speech = await VoiceGateway.shared.speak(text, emotion: emotion) {
                    self.playMouthSpeech(speech, text: text, messageId: messageId,
                                         trigger: trigger, settings: appState.settings)
                    return
                }
                // 嘴没合成出来（provider 没配 / 服务没起）→ 退回本机 TTS。
                // 语音失败不该把整条回复憋死。
                self.speakViaLocalTTS(text: text, messageId: messageId, trigger: trigger)
            }
            return
        }
        speakViaLocalTTS(text: text, messageId: messageId, trigger: trigger)
    }

    /// 播放嘴产出的音频。
    private func playMouthSpeech(_ speech: VoiceGateway.Clip, text: String, messageId: UUID,
                                 trigger: SpeechMetrics.Trigger, settings: AppSettings) {
        // 把音频路径落进消息：下次进页面还能显示真实时长、还能转文字。
        // 不存的话气泡会退化成「按字数估的假时长」。
        if let idx = messages.firstIndex(where: { $0.id == messageId }) {
            messages[idx].ttsAudioPath = speech.audioPath
            // 重播已有音频时 Clip 里没带起点，别把上次存下的冲掉
            if !speech.starts.isEmpty { messages[idx].ttsSpanStarts = speech.starts }
        }
        let started = Date()
        let characterId = self.characterId
        ttsTask = Task { @MainActor [weak self] in
            var failure: String?
            var cancelled = false
            do {
                let url = URL(fileURLWithPath: speech.audioPath)
                let data = try Data(contentsOf: url)
                try Task.checkCancellation()
                try AudioPlaybackService.shared.play(data)
                for await playing in AudioPlaybackService.shared.$isPlaying.values where !playing {
                    if AudioPlaybackService.shared.isPaused { continue }
                    break
                }
            } catch is CancellationError {
                cancelled = true
            } catch {
                if Task.isCancelled { cancelled = true } else { failure = error.localizedDescription }
            }
            guard let self else { return }
            SpeechMetrics.shared.record(SpeechMetrics.shared.make(
                characterId: characterId,
                messageId: messageId,
                trigger: trigger,
                settings: settings,
                textChars: text.count,
                // 合成在嘴那边花的：她报的 latencyMs 才是真实成本
                synthMs: Double(speech.latencyMs),
                firstAudioMs: AudioPlaybackService.shared.firstAudioLatencyMs(since: started),
                totalMs: Date().timeIntervalSince(started) * 1000,
                cancelled: cancelled,
                error: failure))
            if let failure { self.warnSpeechFailure(failure) }
            self.clearTTSState(messageId)
        }
    }

    /// 本机自带的 TTS（嘴不可用时的退路）。
    private func speakViaLocalTTS(text: String, messageId: UUID, trigger: SpeechMetrics.Trigger) {
        guard let appState else { return }

        let settings = appState.settings
        guard !settings.useMockTTS else {
            warnMissingVoiceModel(trigger: trigger)
            return
        }

        let tts = ServiceFactory.makeTTS(settings: settings)
        let voiceId = character?.ttsVoiceId ?? settings.ttsVoiceId
        // 角色**显式**指定的音色（不是 settings 兜底）。传给 TTS 服务是为了让
        // 「角色显式 > API 模型自带 > settings 默认」这条优先级是确定的——
        // 光看 voiceId 一个字符串，分不出它是角色选的还是兜底的。
        let explicitVoiceId = character?.ttsVoiceId
        let characterId = self.characterId
        let started = Date()

        ttsService = tts
        ttsPlayingMessageId = messageId

        ttsTask = Task { @MainActor [weak self] in
            var synthMs: Double?
            var failure: String?
            var cancelled = false
            do {
                // 本机 TTS 不认情绪标签，不去掉就会把「方括号愉悦」念出来
                let data = try await tts.synthesize(text: EmotionTagParser.displayText(text),
                                                    settings: settings,
                                                    voiceId: voiceId,
                                                    explicitVoiceId: explicitVoiceId)
                synthMs = Date().timeIntervalSince(started) * 1000
                try Task.checkCancellation()
                try AudioPlaybackService.shared.play(data)
                // 等播放结束：播完（delegate）或被打断都会让 isPlaying 变 false
                for await playing in AudioPlaybackService.shared.$isPlaying.values where !playing {
                    if AudioPlaybackService.shared.isPaused { continue }
                    break
                }
            } catch is CancellationError {
                cancelled = true
            } catch {
                if Task.isCancelled { cancelled = true } else { failure = error.localizedDescription }
            }

            guard let self else { return }
            // 首音频延迟：**从"决定朗读"到第一次真的出声**（不是到拿到字节）
            let firstAudioMs = AudioPlaybackService.shared.firstAudioLatencyMs(since: started)
            SpeechMetrics.shared.record(SpeechMetrics.shared.make(
                characterId: characterId,
                messageId: messageId,
                trigger: trigger,
                settings: settings,
                textChars: text.count,
                synthMs: synthMs,
                firstAudioMs: firstAudioMs,
                totalMs: Date().timeIntervalSince(started) * 1000,
                cancelled: cancelled,
                error: failure))

            if let failure { self.warnSpeechFailure(failure) }
            self.clearTTSState(messageId)
        }
    }

    /// 打断朗读：**音频立即停 + 在飞的合成请求真的中止**。
    ///
    /// 三件事：① `AudioPlaybackService.stop()` 立刻静音并把口型归零；
    /// ② `ttsTask.cancel()` 让等待中的播放循环退出；
    /// ③ `ttsService.cancel()` 取消在飞的 HTTP 合成——**没有 ③ 就只是"听不见了"，
    /// 请求还在跑到超时**（app-core 修掉的那个「表面停」是同一个毛病）。
    func interruptSpeech() {
        stopTTS()
    }

    /// 停止当前语音（打断、切消息、离开聊天页、开始语音输入都走这里）
    func stopTTS() {
        ttsTask?.cancel()
        ttsTask = nil
        ttsService?.cancel()            // ← 上游 HTTP 合成真的断
        ttsService = nil
        AudioPlaybackService.shared.stop()
        ttsPlayingMessageId = nil
    }

    private func clearTTSState(_ messageId: UUID) {
        if ttsPlayingMessageId == messageId { ttsPlayingMessageId = nil }
    }

    // MARK: - 语音输入落地

    /// 录音开始：先把正在念的打断掉（用户开口 = 打断，需求 §2.2 交互 6）
    func beginVoiceInput() {
        interruptSpeech()
    }

    /// 把转写结果填进输入框。
    ///
    /// **只填，不发送**——需求 §2.2 交互 7 要求"转写结果先给用户看、可以改再发送"。
    /// 已有文字时不覆盖，而是接在后面（用户可能先打了一半）。
    func applyVoiceTranscript(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            inputText = trimmed
        } else {
            inputText += (inputText.hasSuffix(" ") ? "" : " ") + trimmed
        }
    }

    // MARK: - 朗读相关的用户提示（没有语音模型 / 朗读失败）

    private func warnMissingVoiceModel(trigger: SpeechMetrics.Trigger) {
        // 自动朗读每轮都会走到这里，只在启动后第一次提醒；用户手动点播则每次都提醒
        guard trigger == .manual || !didWarnMissingVoiceModel else { return }
        didWarnMissingVoiceModel = true
        showToast("没有安装语音模型，我还不会说话唉 —— 去「设置 → 语音」配一个")
    }

    private func warnSpeechFailure(_ reason: String) {
        guard !didWarnSpeechFailure else { return }
        didWarnSpeechFailure = true
        showToast("朗读失败：\(reason)")
    }
}
