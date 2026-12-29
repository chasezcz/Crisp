import Foundation
import CoreGraphics

/// Live CoreGraphics / CoreDisplay lookups for AirPlayDisplayGuard.
extension AirPlayDisplayGuard {
    static func isAirPlayDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        guard displayID != kCGNullDirectDisplay else { return false }
        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID)
        if isAirPlay(vendor: vendor, model: model) { return true }
        guard let info = _CoreDisplayCreateInfoDictionary?(displayID)?.takeRetainedValue() as? [String: Any]
        else { return false }
        if let flag = info["kCGDisplayIsAirPlay"] as? NSNumber { return flag.boolValue }
        return (info["kCGDisplayIsAirPlay"] as? Bool) ?? false
    }

    static func isAirPlayDisplay(_ display: DisplayInfo) -> Bool {
        if isAirPlay(vendor: display.vendorNumber, model: display.modelNumber) { return true }
        return isAirPlayDisplay(display.displayID)
    }

    /// Canonical UUIDs of all online AirPlay displays, for exempting them from preset disconnects.
    static func onlineAirPlayUUIDs() -> Set<String> {
        var result = Set<String>()
        for id in CGHelpers.onlineDisplays() where isAirPlayDisplay(id) {
            if let uuid = CGHelpers.uuidString(for: id) {
                result.insert(CrispVirtualDisplayIdentity.canonicalUUID(uuid))
            }
        }
        return result
    }
}

extension DisplayInfo {
    var isAirPlayScreen: Bool {
        AirPlayDisplayGuard.isAirPlayDisplay(self)
    }
}
