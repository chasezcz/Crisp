import Foundation

/// AirPlay 屏幕（屏幕镜像 / 隔空播放投屏，vendor/model 为 Apple 写入的 'aapl'/'airp'）。
/// 这类屏幕的虚拟显示对象生命周期归系统 AirPlay 会话管：外部用 SLSConfigureDisplayEnabled
/// 强关会让 AirPlayUIAgent 直接销毁虚拟屏并断开投屏流，事后无法靠 enable 恢复。
/// 因此 Crisp 一律不打开也不关闭这类屏幕，也不把它们的连接、镜像、模式或亮度记进场景。
enum AirPlayDisplayGuard {
    static let vendorID: UInt32 = 0x6161706C  // 'aapl'
    static let modelID: UInt32 = 0x61697270   // 'airp'

    /// 已知 AirPlay 屏幕的 CG UUID（小写，持久化）。AirPlay 离线时无法查 kCGDisplayIsAirPlay，
    /// 而它的 UUID 跨会话不变；记下来后旧场景里的 AirPlay 条目和断开记忆即使离线也能剔除。
    private static let knownUUIDsKey = "crisp.KnownAirPlayDisplayUUIDs"

    static func isAirPlay(vendor: UInt32, model: UInt32, coreDisplayIsAirPlay: Bool = false) -> Bool {
        coreDisplayIsAirPlay || (vendor == vendorID && model == modelID)
    }

    /// 纯决策核心：给定持久化记录与本次在线探测到的 AirPlay UUID，合并出新的已知集合。
    static func mergedKnownUUIDs(stored: [String], observed: [String]) -> Set<String> {
        var result = Set(stored.map(normalizeUUID))
        for uuid in observed {
            let normalized = normalizeUUID(uuid)
            guard !normalized.isEmpty else { continue }
            result.insert(normalized)
        }
        return result
    }

    static func knownUUIDs(defaults: UserDefaults = .standard) -> Set<String> {
        mergedKnownUUIDs(stored: defaults.stringArray(forKey: knownUUIDsKey) ?? [], observed: [])
    }

    @discardableResult
    static func recordKnownAirPlayUUID(_ uuid: String, defaults: UserDefaults = .standard) -> Bool {
        let normalized = normalizeUUID(uuid)
        guard !normalized.isEmpty else { return false }
        let current = knownUUIDs(defaults: defaults)
        guard !current.contains(normalized) else { return false }
        let next = current.union([normalized]).sorted()
        defaults.set(next, forKey: knownUUIDsKey)
        return true
    }

    static func isKnownAirPlayUUID(_ uuid: String, defaults: UserDefaults = .standard) -> Bool {
        knownUUIDs(defaults: defaults).contains(normalizeUUID(uuid))
    }

    static func normalizeUUID(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 按名字识别 AirPlay 断开记录。macOS 默认名为「<接收端名称>（隔空播放）」或 "<name> (AirPlay)"，
    /// 因此同时匹配中英文括号与单独的 AirPlay 词；纯产品名（如 `xiaomi-nexus`）不在这里猜，
    /// 交给持久化的已知 AirPlay UUID 集合判断。
    static func isAirPlayDisplayName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("隔空播放")
            || lower.contains("(airplay)")
            || lower.contains("（airplay）")
            || lower.hasSuffix(" airplay")
            || lower == "airplay"
    }
}
