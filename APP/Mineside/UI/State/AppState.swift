import Foundation
import Combine
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    @Published var characters: [Character] = [] {
        didSet { CharacterStore.saveAll(characters) }
    }

    @Published var selectedCharacterId: UUID? {
        didSet {
            if let id = selectedCharacterId, chatViewModels[id] == nil {
                let vm = ChatViewModel(characterId: id, appState: self)
                vm.loadHistory()
                chatViewModels[id] = vm
            }
        }
    }

    @Published var settings: AppSettings = SettingsStore.load() {
        didSet { SettingsStore.save(settings) }
    }

    @Published var settingsSheetPresented = false
    @Published var highlightSettingsSection: String?
    @Published var showModelManager = false

    @Published var highlightCharacterTTS: Bool = false
    @Published var highlightCharacterLLM: Bool = false

    // MARK: - 存储根与历史口令门（需求 §8.1 / §8.4）

    /// 存储根是否已由用户授权（`~/.mineside`）。没授权 → 界面要给一个「选择目录」的入口，
    /// 而不是闷头把数据写进容器（见 `StorageRootSection`）。
    @Published private(set) var storageRootAuthorized: Bool = false
    /// 授权失败 / 根不可用的原因（不吞）
    @Published private(set) var storageRootFailure: String?
    /// 存储根授权面板（§8.1：首次让用户选一次）
    @Published var storageRootSheetPresented = false

    /// 历史口令门的状态（§8.4-c）。视图**只许照它分支渲染**：
    /// `ChatHistoryGate.face(vaultState:)` 的落定结果。
    @Published private(set) var historyGateState: HistoryGate.State = .notConfigured
    var historyFace: ChatHistoryGate.Face { ChatHistoryGate.face(vaultState: historyGateState) }

    @Published private(set) var chatViewModels: [UUID: ChatViewModel] = [:]

    init() {
        // 存储根：先装书签解析器（未授权是正常状态，不报错），再读数据
        RootBookmark.installProvider()
        HistoryGate.shared.refresh()
        self.storageRootAuthorized = PersistenceStore.isRootAuthorized
        self.storageRootFailure = PersistenceStore.lastRootFailure
        self.historyGateState = HistoryGate.shared.state

        self.characters = CharacterStore.loadAll()
        if characters.isEmpty {
            let selen = Character(
                name: "Selen",
                avatarSystemImage: "sparkles",
                systemPrompt: "你是 Selen，端侧陪伴小精灵。语气温柔、有点懒懒的，会主动关心用户。",
                temperature: 0.85
            )
            self.characters = [selen]
        }
        if selectedCharacterId == nil {
            self.selectedCharacterId = characters.first?.id
        }
    }

    func makeNewCharacter() -> Character {
        Character(name: "新角色", avatarSystemImage: "person.crop.circle.fill",
                  systemPrompt: "你是一个友好的助手。", temperature: settings.llmTemperature)
    }

    func saveCharacter(_ character: Character) {
        if let idx = characters.firstIndex(where: { $0.id == character.id }) {
            characters[idx] = character
        } else {
            characters.append(character)
        }
        selectedCharacterId = character.id
    }

    func deleteCharacter(id: UUID) {
        characters.removeAll { $0.id == id }
        CharacterStore.delete(characterId: id)
        chatViewModels.removeValue(forKey: id)
        // 记忆按角色隔离：删角色连它的记忆库一起删（否则是隐私泄漏，且库会在下次同名角色上诈尸）。
        // 只删该角色的文件——其他角色的记忆不受影响。
        MemoryRegistry.purge(characterId: id)
        if selectedCharacterId == id {
            selectedCharacterId = characters.first?.id
        }
    }

    // MARK: - 角色资产替换 / 回退（需求 §8.2）

    /// 最近一次资产改动的人话摘要（成功）与失败原因（失败）。**两个都下发 UI**：
    /// 「换成功了」与「换失败了、而且已经回滚」是两句必须分开说的话。
    @Published private(set) var lastAssetChangeSummary: String?
    @Published private(set) var lastAssetChangeFailure: String?

    /// 把某个角色的**整棵**资产换成 `source` 目录的内容，换下来那份存成可回退的版本。
    ///
    /// 与 `CharacterAssetEditing.importStageAsset` 的分工：那一层是「把选中的文件/目录拷进 assets/」
    /// （编辑页里即选即落盘的交互），这一层是「整棵换掉 + 旧版本可回退 + 记忆护栏」。
    /// 记录侧的两栏（`stage.entry` / `avatarImagePath`）必须跟着新资产一起改——
    /// 否则磁盘上是新资产、记录里还指着旧入口，重启后就是「换了但没生效」。
    ///
    /// - Returns: 失败原因；成功返回 nil（失败时资产已回滚，记忆从未被碰）。
    @discardableResult
    func replaceCharacterAssets(characterId: UUID,
                                withDirectory source: URL,
                                stageEntry: String? = nil,
                                avatarImagePath: String? = nil) -> String? {
        let index = characters.firstIndex { $0.id == characterId }
        let previousEntry = index.flatMap { characters[$0].stage?.entry }
        let previousAvatar = index.flatMap { characters[$0].avatarImagePath }
        let previousStageKind = index.flatMap { characters[$0].stage?.kind } ?? settings.callScene

        do {
            let outcome = try CharacterAssetReplacement.replaceAssets(
                characterId: characterId,
                withDirectory: source,
                stageEntry: previousEntry ?? stageEntry,
                avatarImagePath: previousAvatar ?? avatarImagePath,
                reason: "替换前存档")
            if let index {
                var character = characters[index]
                if let stageEntry {
                    character.stage = StageBinding(kind: previousStageKind, entry: stageEntry)
                }
                if let avatarImagePath {
                    character.avatarImagePath = avatarImagePath
                }
                characters[index] = character      // didSet → CharacterStore.saveAll
            }
            lastAssetChangeSummary = outcome.summary
            lastAssetChangeFailure = nil
            return nil
        } catch {
            lastAssetChangeSummary = nil
            lastAssetChangeFailure = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            return lastAssetChangeFailure
        }
    }

    /// 该角色的资产存档（新的在前）。UI 拿它列「历史版本」给用户挑。
    func assetVersions(of characterId: UUID) -> [CharacterAssetReplacement.Version] {
        CharacterAssetReplacement.versions(of: characterId)
    }

    /// 回到某一版资产存档：**连同那一版记录里的 `stage.entry` / `avatarImagePath` 一起还回去**
    /// （只还原文件、不还原记录，会得到一个「文件回旧版、入口还是新版」的半拉状态）。
    @discardableResult
    func revertCharacterAssets(characterId: UUID, toVersionId: String) -> String? {
        do {
            let target = CharacterAssetReplacement.versions(of: characterId)
                .first { $0.id == toVersionId }
            let outcome = try CharacterAssetReplacement.revertAssets(characterId: characterId,
                                                                    toVersionId: toVersionId)
            if let index = characters.firstIndex(where: { $0.id == characterId }), let target {
                var character = characters[index]
                if let entry = target.stageEntry {
                    character.stage = StageBinding(kind: character.stage?.kind ?? settings.callScene,
                                                   entry: entry)
                }
                character.avatarImagePath = target.avatarImagePath
                characters[index] = character
            }
            lastAssetChangeSummary = outcome.summary
            lastAssetChangeFailure = nil
            return nil
        } catch {
            lastAssetChangeSummary = nil
            lastAssetChangeFailure = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            return lastAssetChangeFailure
        }
    }

    func openSettings() {
        settingsSheetPresented = true
        NotificationCenter.default.post(name: .showSettingsWindow, object: nil)
    }

    func openSettingsAndHighlight(_ section: String) {
        highlightSettingsSection = section
        settingsSheetPresented = true
        NotificationCenter.default.post(name: .showSettingsWindow, object: nil)
    }

    func openCharacterSettingsTTS() { highlightCharacterTTS = true }
    func openCharacterSettingsLLM() { highlightCharacterLLM = true }

    // MARK: - 存储根（§8.1，方案 C：沙箱 + 安全作用域书签）

    /// 用户在 `NSOpenPanel` 里选完目录之后调（`nil` = 用户点了取消）。
    ///
    /// 三件事：① 存 app-scoped 书签；② 把**旧容器根**的数据按「只增不删、逐字节复制」搬过来；
    /// ③ 刷新授权状态。任何一步失败都**只报错不崩**，数据一律留在原地。
    @discardableResult
    func authorizeStorageRoot(_ directory: URL?) -> String? {
        do {
            let root = try RootBookmark.authorize(directory: directory)
            RootBookmark.installProvider()
            let legacy = PersistenceStore.containerRootURL
            let report = PersistenceStore.migrateRoot(from: legacy, to: root)
            storageRootAuthorized = PersistenceStore.isRootAuthorized
            storageRootFailure = PersistenceStore.lastRootFailure
            if !report.conflicts.isEmpty {
                storageRootFailure = "有 \(report.conflicts.count) 个同名文件内容不同，没有覆盖（见日志）"
            }
            // 换根后记忆库与历史都要按新根重新看一遍
            MemoryRegistry.rootOverride = nil
            refreshHistoryGate()
            if report.copied.isEmpty {
                return nil
            }
            return "已迁移 \(report.copied.count) 个文件到 \(root.path)"
        } catch {
            storageRootFailure = error.localizedDescription
            storageRootAuthorized = PersistenceStore.isRootAuthorized
            return error.localizedDescription
        }
    }

    // MARK: - 历史口令门（§8.4）

    func refreshHistoryGate() {
        historyGateState = HistoryGate.shared.state
    }

    /// 首次设口令（§8.4-f：忘了就不可恢复，UI 必须明说）。返回错误文案，nil = 成功。
    func setUpHistoryPassword(_ password: String, remember: Bool) -> String? {
        do {
            let report = try HistoryGate.shared.setUpPassword(password, remember: remember)
            refreshHistoryGate()
            if report.encryptedPlaintextFiles > 0 {
                print("[AppState] 已把 \(report.encryptedPlaintextFiles) 个明文历史文件就地加密")
            }
            return nil
        } catch {
            refreshHistoryGate()
            return (error as? HistoryGate.Failure)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 解锁。返回错误文案，nil = 成功。失败文案**不区分**「口令错」与「文件坏」（§8.4-e）。
    func unlockHistory(password: String) -> String? {
        do {
            try HistoryGate.shared.unlock(password: password)
            refreshHistoryGate()
            reloadUnlockedHistory()
            return nil
        } catch {
            refreshHistoryGate()
            return (error as? HistoryGate.Failure)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 用钥匙串里记住的数据密钥免密解锁（§8.4 的「存 mac key」那一半）。
    func unlockHistoryWithRememberedKey() -> String? {
        do {
            try HistoryGate.shared.unlockWithRememberedKey()
            refreshHistoryGate()
            reloadUnlockedHistory()
            return nil
        } catch {
            refreshHistoryGate()
            return (error as? HistoryGate.Failure)?.errorDescription ?? error.localizedDescription
        }
    }

    func lockHistory() {
        HistoryGate.shared.lock()
        refreshHistoryGate()
        // 锁上之后历史不该留在内存里：卸掉各角色的历史 VM（下次选中会重新按门控读一次）
        chatViewModels.removeAll()
    }

    /// 解锁后把当前选中角色的历史读回来（锁定期间 `loadHistory` 读到的是空）
    private func reloadUnlockedHistory() {
        for (_, vm) in chatViewModels { vm.loadHistory() }
    }
}
