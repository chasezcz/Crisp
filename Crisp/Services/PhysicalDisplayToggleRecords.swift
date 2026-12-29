import CoreGraphics
import Foundation
import IOKit

/// Record-to-slot resolution, non-physical record pruning and safe shutdown restore for
/// `PhysicalDisplayToggleService`. Split into an extension to keep files under lint limits.
extension PhysicalDisplayToggleService {
    func currentSlots() -> [PhysicalDisconnectResolver.Slot] {
        let online = onlineDisplayIDs()
        let framebufferNames = externalFramebufferNamesByLocation()
        return allDisplaysIncludingDisabled().map { id in
            let u = uuid(for: id)
            let loc = channelLocation(for: id)
            return PhysicalDisconnectResolver.Slot(
                id: id,
                uuid: u.hasPrefix("id-") ? nil : u,
                isOnline: online.contains(id),
                vendor: CGDisplayVendorNumber(id),
                model: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id),
                location: loc,
                productName: loc.flatMap { framebufferNames[$0] },
                isAirPlay: AirPlayDisplayGuard.isAirPlayDisplay(id),
                isCrispVirtual: VirtualDisplayService.shared.isVirtualDisplay(id),
                isBuiltin: CGDisplayIsBuiltin(id) == 1
            )
        }
    }

    func channelLocation(for displayID: CGDirectDisplayID) -> String? {
        guard let info = _CoreDisplayCreateInfoDictionary?(displayID)?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        return info[kIODisplayLocationKey] as? String
    }

    /// Maps IORegistry service paths of `IOMobileFramebuffer` to their attached `ProductName`.
    /// Unlike CoreDisplay, the framebuffer keeps reporting `ProductName` after SLS disables the display.
    private func externalFramebufferNamesByLocation() -> [String: String] {
        var result: [String: String] = [:]
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOMobileFramebuffer"), &iterator
        ) == KERN_SUCCESS else { return result }
        defer { IOObjectRelease(iterator) }
        var entry = IOIteratorNext(iterator)
        while entry != IO_OBJECT_NULL {
            var path = [CChar](repeating: 0, count: 1024)
            if IORegistryEntryGetPath(entry, kIOServicePlane, &path) == KERN_SUCCESS {
                let attributes = IORegistryEntryCreateCFProperty(
                    entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? [String: Any]
                let product = (attributes?["ProductAttributes"] as? [String: Any])?["ProductName"] as? String
                if let product, !product.isEmpty {
                    let key = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    result[key] = product
                }
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
        return result
    }

    private func physicalRecord(_ record: DisconnectedDisplay) -> PhysicalDisconnectResolver.Record {
        PhysicalDisconnectResolver.Record(
            uuid: record.uuid,
            name: record.name,
            displayID: record.displayID,
            isBuiltin: record.isBuiltin,
            vendor: record.vendor,
            model: record.model,
            serial: record.serial,
            location: record.location
        )
    }

    func resolveSlotID(for record: DisconnectedDisplay, in slots: [PhysicalDisconnectResolver.Slot]) -> CGDirectDisplayID? {
        PhysicalDisconnectResolver.resolveSlot(for: physicalRecord(record), in: slots)?.id
    }

    func resolveCurrentID(for record: DisconnectedDisplay) -> CGDirectDisplayID? {
        resolveSlotID(for: record, in: currentSlots())
    }

    func resolveID(for record: DisconnectedDisplay, in ids: [CGDirectDisplayID]) -> CGDirectDisplayID? {
        resolveSlotID(for: record, in: currentSlots().filter { ids.contains($0.id) })
    }

    func forgetRecord(_ recordUUID: String) {
        mutateDisconnected { $0.removeAll { $0.uuid == recordUUID } }
        saveDesired()
    }

    /// Drops remembered-disconnect records targeting AirPlay or virtual screens so `reconcile`
    /// never switches them off and reconnect never touches them.
    @discardableResult
    func pruneAirPlayDisconnectRecords() -> Int {
        let before = disconnected.count
        _ = AirPlayDisplayGuard.knownAirPlayUUIDs(probingOnline: true)
        let slots = currentSlots()
        let knownAirPlay = AirPlayDisplayGuard.knownAirPlayUUIDs(probingOnline: false)
        mutateDisconnected { list in
            list.removeAll { record in
                PhysicalDisconnectResolver.shouldPruneRecord(
                    physicalRecord(record),
                    recordName: record.name,
                    knownAirPlayUUIDs: knownAirPlay,
                    slots: slots
                )
            }
        }
        let removed = before - disconnected.count
        if removed > 0 {
            saveDesired()
            Self.log.notice("dropped \(removed, privacy: .public) non-physical or AirPlay disconnect record(s)")
        }
        return removed
    }

    /// Synchronous best-effort safety from `applicationWillTerminate`: quitting Crisp tears down
    /// its virtual screens (unless created by another process), so before exit we light every
    /// physical display Crisp had disabled and clear those disconnect records. That guarantees
    /// quitting during a virtual-only remote scene never strands the Mac with no display lit,
    /// and the next launch starts from a clean, all-physical-panels-online desktop.
    func restoreVirtualOnlyPhysicalDisplaysSynchronously() {
        guard isSupported, !disconnected.isEmpty else { return }
        let slots = currentSlots()
        let offlinePhysicalIDs = Set(
            slots.filter {
                !$0.isOnline && PhysicalDisconnectResolver.isPhysicalSlot($0) && $0.location?.isEmpty == false
            }.map(\.id)
        )
        let ids: [CGDirectDisplayID] = offlinePhysicalIDs.filter { id in
            disconnected.contains { record in resolveSlotID(for: record, in: slots) == id }
        }
        // Pure synchronous transaction on this thread: never blocks on MainActor hops or
        // async locks from inside applicationWillTerminate.
        if !ids.isEmpty {
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success, let cfg = config {
                for id in ids {
                    SLSConfigureDisplayEnabled(cfg, id, true)
                }
                let result = CGCompleteDisplayConfiguration(cfg, .permanently)
                Self.log.notice("terminate: synchronous physical restore result \(result.rawValue, privacy: .public)")
            }
        }
        let litIDs = Set(ids)
        mutateDisconnected { list in
            list.removeAll { record in
                guard let slot = PhysicalDisconnectResolver.resolveSlot(for: physicalRecord(record), in: slots) else {
                    return false
                }
                return litIDs.contains(slot.id)
            }
        }
        saveDesired()
    }
}
