import Foundation

/// 应用设置持久化（settings.json）
enum SettingsStore {
    static func load() -> AppSettings {
        let url = PersistenceStore.settingsURL
        guard let data = try? Data(contentsOf: url) else {
            return AppSettings()
        }
        return (try? PersistenceStore.decode(AppSettings.self, from: data)) ?? AppSettings()
    }

    static func save(_ settings: AppSettings) {
        do {
            let data = try PersistenceStore.encode(settings)
            try PersistenceStore.writeAtomic(data, to: PersistenceStore.settingsURL)
        } catch {
            print("[SettingsStore] 保存失败: \(error)")
        }
    }
}
