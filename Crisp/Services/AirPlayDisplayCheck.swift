import Foundation
import CoreGraphics

/// Live CoreGraphics / CoreDisplay lookups for AirPlayDisplayGuard.
extension AirPlayDisplayGuard {
    static func isAirPlayDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        guard displayID != kCGNullDirectDisplay else { return false }
        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID)
        if isAirPlay(vendor: vendor, model: model) {
            rememberKnownAirPlay(displayID)
            return true
        }
        guard let info = _CoreDisplayCreateInfoDictionary?(displayID)?.takeRetainedValue() as? [String: Any]
        else { return false }
        let flag: Bool
        if let num = info["kCGDisplayIsAirPlay"] as? NSNumber { flag = num.boolValue }
        else { flag = (info["kCGDisplayIsAirPlay"] as? Bool) ?? false }
        if flag { rememberKnownAirPlay(displayID) }
        return flag
    }

    @MainActor
    static func isAirPlayDisplay(_ display: DisplayInfo) -> Bool {
        isAirPlayDisplay(display.displayID) || isKnownAirPlayUUID(display.displayUUID)
    }

    /// 探测在线 AirPlay 屏幕并写入已知 UUID 集合；返回已知的全部 AirPlay UUID（含离线）。
    /// 预设的连接、镜像、模式和捕获统一用这个集合做排除。
    static func knownAirPlayUUIDs(probingOnline: Bool = true) -> Set<String> {
        if probingOnline {
            for id in CGHelpers.onlineDisplays() {
                if isAirPlayDisplay(id), let uuid = CGHelpers.uuidString(for: id) {
                    recordKnownAirPlayUUID(uuid)
                }
            }
        }
        return knownUUIDs()
    }

    private static func rememberKnownAirPlay(_ displayID: CGDirectDisplayID) {
        guard let uuid = CGHelpers.uuidString(for: displayID) else { return }
        recordKnownAirPlayUUID(uuid)
    }

    /// Whether a preset UUID (Crisp identity UUID, CG UUID or id-N) belongs to an AirPlay screen.
    @MainActor
    static func isAirPlayPresetUUID(_ presetUUID: String) -> Bool {
        if isKnownAirPlayUUID(presetUUID) { return true }
        guard !CrispVirtualDisplayIdentity.isCrispVirtualUUID(presetUUID) else { return false }
        return CGHelpers.onlineDisplays().contains { id in
            isAirPlayDisplay(id)
                && DisplayInfo.presetUUIDStatic(for: id) == presetUUID
        }
    }
}

extension DisplayInfo {
    var isAirPlayScreen: Bool {
        AirPlayDisplayGuard.isAirPlayDisplay(self)
    }
}
