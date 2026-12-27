import Foundation

/// 记忆的**只读外观**，给界面用。
///
/// 名字与形状是**冻结的**（需求 §4.3 / app-ui 线按这个签名写面板，逐字不许改）：
/// ```swift
/// struct MemorySnapshot { struct Row { let label: String; let value: String; let at: String? }
///     let facts: [Row]; let events: [Row]; let summaries: [Row] }
/// @MainActor enum MemoryInspector { static func snapshot(characterId: UUID) -> MemorySnapshot? }
/// ```
///
/// 契约：
/// - **不抛错给调用方**：库打不开、表缺失、读失败一律返回 `nil`（面板显示"暂无记忆"即可），
///   绝不让界面因为记忆层坏了而崩或弹错。
/// - **只读**：不做任何写入、不建库、不改缓存里的上下文。库不存在时不会顺手造一个空库
///   （`context(for:)` 会建库，所以这里先看文件在不在）。
/// - 三层各按自己的时间口径给 `at`：事实是 `valid_from`（日期），事件/摘要是时间戳。
@MainActor
enum MemoryInspector {

    struct MemorySnapshot {
        struct Row {
            let label: String
            let value: String
            let at: String?
        }
        let facts: [Row]
        let events: [Row]
        let summaries: [Row]
    }

    /// 每层最多带几行（面板是只读摘要视图，不是浏览器）。
    static let rowLimit = 50

    static func snapshot(characterId: UUID) -> MemorySnapshot? {
        guard let ctx = MemoryRegistry.existingContext(for: characterId) else { return nil }
        do {
            let facts = try ctx.store.factsCurrent(limit: rowLimit).map {
                MemorySnapshot.Row(label: $0.slotLabel, value: $0.value,
                                   at: $0.validFrom.isEmpty ? nil : $0.validFrom)
            }
            let events = try ctx.store.events(limit: rowLimit).map {
                MemorySnapshot.Row(label: $0.actor == "selen" ? "Selen" : "用户",
                                   value: $0.text, at: $0.at.isEmpty ? nil : $0.at)
            }
            let summaries = try ctx.store.summaries(limit: rowLimit).map {
                MemorySnapshot.Row(label: "第\($0.coversTurns)轮", value: $0.text,
                                   at: $0.at.isEmpty ? nil : $0.at)
            }
            return MemorySnapshot(facts: facts, events: events, summaries: summaries)
        } catch {
            NSLog("[MemoryInspector] 读取记忆失败：\(error.localizedDescription)")
            return nil
        }
    }
}
