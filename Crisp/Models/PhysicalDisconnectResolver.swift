import Foundation

/// Pure decision core for mapping Crisp's remembered physical-disconnect records to CURRENT
/// display slots (SLS display IDs). WindowServer reassigns numeric display IDs and returns no CG
/// UUID for an SLS-disabled display, so blindly enabling a stored `displayID` can turn on an AirPlay
/// or virtual screen that now owns that slot. Never does.
enum PhysicalDisconnectResolver {
    static let airPlayVendorID: UInt32 = 0x6161706C  // 'aapl'

    struct Slot: Equatable {
        let id: UInt32
        /// Canonical UUID from CoreDisplay's info dictionary, or nil if only a placeholder is known.
        let uuid: String?
        let isOnline: Bool
        let vendor: UInt32
        let model: UInt32
        let serial: UInt32
        let location: String?
        var productName: String? = nil
        let isAirPlay: Bool
        let isCrispVirtual: Bool
        let isBuiltin: Bool
    }

    struct Record: Equatable {
        let uuid: String
        var name: String = ""
        let displayID: UInt32
        let isBuiltin: Bool?
        let vendor: UInt32?
        let model: UInt32?
        let serial: UInt32?
        let location: String?
    }

    /// True only for a real physical display slot Crisp may enable or disable.
    static func isPhysicalSlot(_ slot: Slot) -> Bool {
        !slot.isAirPlay && !slot.isCrispVirtual && slot.vendor != airPlayVendorID
    }

    /// Resolves a disconnect record to a slot from `slots`, or nil when the physical panel is
    /// not attached as a disabled slot. Never returns an AirPlay or virtual display slot.
    static func resolveSlot(for record: Record, in slots: [Slot]) -> Slot? {
        let recordKey = AirPlayDisplayGuard.normalizeUUID(record.uuid)
        // 1. Exact UUID on an online (or still-identified) physical display.
        if let exact = slots.first(where: {
            $0.uuid.map { AirPlayDisplayGuard.normalizeUUID($0) } == recordKey && isPhysicalSlot($0)
        }) {
            return exact
        }

        // 2. Fallback only on OFFLINE physical slots. Online slots already proved their own UUID.
        let offline = slots.filter { !$0.isOnline && isPhysicalSlot($0) }
        guard !offline.isEmpty else { return nil }

        if let loc = record.location, !loc.isEmpty,
           let byLoc = offline.first(where: { $0.location == loc }) {
            return byLoc
        }

        if let vendor = record.vendor, vendor != 0, vendor != airPlayVendorID, let model = record.model {
            let byVendorModel = offline.filter { $0.vendor == vendor && $0.model == model }
            if byVendorModel.count == 1 { return byVendorModel[0] }
            if let serial = record.serial, serial != 0,
               let bySerial = byVendorModel.first(where: { $0.serial == serial }) {
                return bySerial
            }
            if let exactSlot = byVendorModel.first(where: { $0.id == record.displayID }) { return exactSlot }
            return byVendorModel.first
        }

        // 3. Legacy record without vendor/model: match by attached framebuffer product name
        //    (from IOMobileFramebuffer, which survives SLS disconnect) on offline physical slots.
        if !record.name.isEmpty {
            let byName = offline.filter { slot in
                slot.isBuiltin == (record.isBuiltin == true)
                    && (slot.productName.map { $0 == record.name || record.name.hasPrefix($0) || $0.hasPrefix(record.name) } ?? false)
            }
            if byName.count == 1, let only = byName.first { return only }
        }
        // Last resort for legacy records: stored slot ONLY if it is an offline physical slot
        // whose builtin flag matches. Offline-only, never a live AirPlay or virtual display.
        if let legacy = offline.first(where: { $0.id == record.displayID }),
           legacy.isBuiltin == (record.isBuiltin == true) {
            return legacy
        }
        return nil
    }

    /// Drops disconnect records that belong to known AirPlay UUIDs (even offline), AirPlay names,
    /// or slots that resolve to a Crisp virtual or AirPlay display.
    static func shouldPruneRecord(_ record: Record, recordName: String,
                                  knownAirPlayUUIDs: Set<String>, slots: [Slot]) -> Bool {
        let key = AirPlayDisplayGuard.normalizeUUID(record.uuid)
        if knownAirPlayUUIDs.contains(where: { AirPlayDisplayGuard.normalizeUUID($0) == key }) { return true }
        if AirPlayDisplayGuard.isAirPlayDisplayName(recordName) { return true }
        if record.vendor == airPlayVendorID { return true }
        // Exact UUID match against ANY known slot (including virtual and AirPlay): prune unless physical.
        if let exact = slots.first(where: {
            $0.uuid.map { AirPlayDisplayGuard.normalizeUUID($0) } == key
        }) {
            return !isPhysicalSlot(exact)
        }
        guard let slot = resolveSlot(for: record, in: slots) else {
            // Unresolvable records for non-physical fallback keys (v..., id-...) are stale too.
            return record.uuid.hasPrefix("v") || record.uuid.hasPrefix("id-")
        }
        return !isPhysicalSlot(slot)
    }
}
