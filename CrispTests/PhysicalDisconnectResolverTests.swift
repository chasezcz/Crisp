import XCTest

final class PhysicalDisconnectResolverTests: XCTestCase {
    private let airPlayVendor: UInt32 = 0x6161706C
    private let airPlayModel: UInt32 = 0x61697270

    private func offlinePhysical(id: UInt32, vendor: UInt32 = 0x2613, model: UInt32 = 0x2700,
                                 loc: String? = nil, uuid: String? = nil,
                                 productName: String? = nil) -> PhysicalDisconnectResolver.Slot {
        PhysicalDisconnectResolver.Slot(
            id: id, uuid: uuid, isOnline: false, vendor: vendor, model: model, serial: 1,
            location: loc, productName: productName, isAirPlay: false, isCrispVirtual: false, isBuiltin: false
        )
    }

    func testStaleSlotOwnedByAirPlayIsNeverEnabled() {
        // T270LG was disconnected when it held displayID 12. AirPlay later came and went (or its slot 12
        // is currently offline). Resolving must return nil, NEVER slot 12.
        let airPlayOffline = PhysicalDisconnectResolver.Slot(
            id: 12, uuid: nil, isOnline: false, vendor: airPlayVendor, model: airPlayModel, serial: 0x29AC85F3,
            location: nil, isAirPlay: true, isCrispVirtual: false, isBuiltin: false
        )
        let record = PhysicalDisconnectResolver.Record(
            uuid: "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243", displayID: 12, isBuiltin: false,
            vendor: 0x2613, model: 0x2700, serial: 1, location: "IOService:/dispext0"
        )
        XCTAssertNil(PhysicalDisconnectResolver.resolveSlot(for: record, in: [airPlayOffline]))
    }

    func testStaleSlotOwnedByCrispVirtualIsNeverEnabled() {
        let virtualOffline = PhysicalDisconnectResolver.Slot(
            id: 16, uuid: nil, isOnline: false, vendor: 0xEEEE, model: 0xFC2FD875, serial: 1,
            location: nil, isAirPlay: false, isCrispVirtual: true, isBuiltin: false
        )
        let legacyRecord = PhysicalDisconnectResolver.Record(
            uuid: "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243", displayID: 16, isBuiltin: false,
            vendor: nil, model: nil, serial: nil, location: nil
        )
        XCTAssertNil(PhysicalDisconnectResolver.resolveSlot(for: legacyRecord, in: [virtualOffline]))
    }

    func testOfflinePhysicalMatchesNewReassignedIDByVendorModelAndLocation() {
        // T270LG now sits in slot 19 while AirPlay took over old slot 12.
        let airPlayOffline = PhysicalDisconnectResolver.Slot(
            id: 12, uuid: nil, isOnline: false, vendor: airPlayVendor, model: airPlayModel, serial: 9,
            location: nil, isAirPlay: true, isCrispVirtual: false, isBuiltin: false
        )
        let phys = offlinePhysical(id: 19, vendor: 0x2613, model: 0x2700, loc: "IOService:/dispext0")
        let record = PhysicalDisconnectResolver.Record(
            uuid: "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243", displayID: 12, isBuiltin: false,
            vendor: 0x2613, model: 0x2700, serial: 1, location: "IOService:/dispext0"
        )
        XCTAssertEqual(PhysicalDisconnectResolver.resolveSlot(for: record, in: [airPlayOffline, phys])?.id, 19)
    }

    func testOnlinePhysicalMatchesTrueUUIDEvenWhenIDChanged() {
        let uuid = "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243"
        let online = PhysicalDisconnectResolver.Slot(
            id: 25, uuid: uuid, isOnline: true, vendor: 0x2613, model: 0x2700, serial: 1,
            location: nil, isAirPlay: false, isCrispVirtual: false, isBuiltin: false
        )
        let record = PhysicalDisconnectResolver.Record(
            uuid: uuid, displayID: 12, isBuiltin: false, vendor: nil, model: nil, serial: nil, location: nil
        )
        XCTAssertEqual(PhysicalDisconnectResolver.resolveSlot(for: record, in: [online])?.id, 25)
    }

    private func makeSlot(id: UInt32, uuid: String?, vendor: UInt32, model: UInt32, serial: UInt32 = 1,
                          loc: String? = nil, name: String? = nil, isAirPlay: Bool = false,
                          isCrispVirtual: Bool = false, isOnline: Bool = false) -> PhysicalDisconnectResolver.Slot {
        PhysicalDisconnectResolver.Slot(
            id: id, uuid: uuid, isOnline: isOnline, vendor: vendor, model: model, serial: serial,
            location: loc, productName: name, isAirPlay: isAirPlay, isCrispVirtual: isCrispVirtual, isBuiltin: false
        )
    }

    private func makeRecord(uuid: String, name: String = "", displayID: UInt32 = 1,
                            vendor: UInt32? = nil, model: UInt32? = nil,
                            loc: String? = nil) -> PhysicalDisconnectResolver.Record {
        PhysicalDisconnectResolver.Record(
            uuid: uuid, name: name, displayID: displayID, isBuiltin: false,
            vendor: vendor, model: model, serial: nil, location: loc
        )
    }

    func testLegacyRecordMatchesFramebufferProductNameNotAirPlay() {
        // Legacy record has no vendor/model; slot 12 is now AirPlay named xiaomi-nexus, T270LG is in slot 19.
        let air = makeSlot(id: 12, uuid: nil, vendor: 0x6161706C, model: 0x61697270, name: "xiaomi-nexus", isAirPlay: true)
        let t270 = makeSlot(id: 19, uuid: nil, vendor: 0x2613, model: 0x2700, name: "T270LG")
        let record = makeRecord(uuid: "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243", name: "T270LG", displayID: 12)
        XCTAssertEqual(PhysicalDisconnectResolver.resolveSlot(for: record, in: [air, t270])?.id, 19)
    }

    func testPruneDropsAirPlayAndVirtualRecordsButKeepsPhysical() {
        let airPlayUUID = "133DBF7C-C119-43A4-B6F0-3632F79E8D58"
        let virtualCGUUID = "E7595EB1-4F61-4614-88A5-FD05E5724A9A"
        let airPlaySlot = PhysicalDisconnectResolver.Slot(
            id: 12, uuid: airPlayUUID, isOnline: true, vendor: airPlayVendor, model: airPlayModel, serial: 9,
            location: nil, isAirPlay: true, isCrispVirtual: false, isBuiltin: false
        )
        let virtualSlot = PhysicalDisconnectResolver.Slot(
            id: 28, uuid: virtualCGUUID, isOnline: true, vendor: 0xEEEE, model: 0xFC2F, serial: 1,
            location: nil, isAirPlay: false, isCrispVirtual: true, isBuiltin: false
        )
        let knownAirPlay: Set<String> = [airPlayUUID.lowercased()]

        let airPlayRecord = PhysicalDisconnectResolver.Record(
            uuid: airPlayUUID, displayID: 12, isBuiltin: false, vendor: nil, model: nil, serial: nil, location: nil
        )
        XCTAssertTrue(PhysicalDisconnectResolver.shouldPruneRecord(
            airPlayRecord, recordName: "xiaomi-nexus", knownAirPlayUUIDs: knownAirPlay, slots: [airPlaySlot]
        ))

        let virtualRecord = PhysicalDisconnectResolver.Record(
            uuid: virtualCGUUID, displayID: 28, isBuiltin: false, vendor: nil, model: nil, serial: nil, location: nil
        )
        XCTAssertTrue(PhysicalDisconnectResolver.shouldPruneRecord(
            virtualRecord, recordName: "nexus  screen", knownAirPlayUUIDs: knownAirPlay, slots: [virtualSlot]
        ))

        let physicalRecord = PhysicalDisconnectResolver.Record(
            uuid: "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243", displayID: 1, isBuiltin: false,
            vendor: 0x2613, model: 0x2700, serial: 1, location: nil
        )
        XCTAssertFalse(PhysicalDisconnectResolver.shouldPruneRecord(
            physicalRecord, recordName: "T270LG", knownAirPlayUUIDs: knownAirPlay, slots: []
        ))
    }
}
