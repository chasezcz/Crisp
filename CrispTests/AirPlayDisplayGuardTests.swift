import XCTest

final class AirPlayDisplayGuardTests: XCTestCase {
    func testAppleAirPlayVendorAndModelAreDetected() {
        XCTAssertTrue(AirPlayDisplayGuard.isAirPlay(vendor: 0x6161706C, model: 0x61697270))
        XCTAssertTrue(AirPlayDisplayGuard.isAirPlay(vendor: 0x0000, model: 0x0000, coreDisplayIsAirPlay: true))
    }

    func testPhysicalAndCrispVirtualDisplaysAreNotAirPlay() {
        // Physical monitors
        XCTAssertFalse(AirPlayDisplayGuard.isAirPlay(vendor: 0x2613, model: 0x2700))
        XCTAssertFalse(AirPlayDisplayGuard.isAirPlay(vendor: 0x61A9, model: 0x27A1))
        // Crisp virtual display ('nexus screen')
        XCTAssertFalse(AirPlayDisplayGuard.isAirPlay(vendor: CrispVirtualDisplayIdentity.vendorID, model: 0xFC2F))
    }

    func testPresetConnectionPlanNeverDisconnectsAirPlay() {
        let airPlay = "133DBF7C-C119-43A4-B6F0-3632F79E8D58"
        let physical = "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243"
        let preset = DisplayPreset(name: "Desk", icon: "display", displays: [
            DisplayPresetEntry(displayUUID: airPlay, connected: false),
            DisplayPresetEntry(displayUUID: physical, connected: false)
        ])
        let excluded: Set<String> = [airPlay]
        let plan = preset.connectionPlan(
            online: [airPlay, physical],
            disconnected: [],
            physicalOnline: [airPlay, physical],
            neverDisconnect: excluded
        )
        XCTAssertFalse(plan.disconnect.contains(CrispVirtualDisplayIdentity.canonicalUUID(airPlay)))
        XCTAssertEqual(plan.disconnect, [physical])
    }

    func testHeadlessPresetPlanExemptsAirPlay() {
        let airPlay = "133DBF7C-C119-43A4-B6F0-3632F79E8D58"
        let physical = "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243"
        let crispVirtual = CrispVirtualDisplayIdentity.uuid(productID: 1, serialNumber: 1)
        let preset = DisplayPreset(
            name: "Remote",
            icon: "display",
            displays: [DisplayPresetEntry(displayUUID: crispVirtual, connected: true)],
            headlessOnly: true
        )
        let excluded: Set<String> = [airPlay]
        let plan = preset.connectionPlan(
            online: [airPlay, physical, crispVirtual],
            disconnected: [],
            physicalOnline: [airPlay, physical],
            neverDisconnect: excluded
        )
        XCTAssertFalse(plan.disconnect.contains(CrispVirtualDisplayIdentity.canonicalUUID(airPlay)))
        XCTAssertTrue(plan.disconnect.contains(physical))
    }

    func testPresetConnectionPlanStillReconnectsNonAirPlay() {
        let airPlay = "133DBF7C-C119-43A4-B6F0-3632F79E8D58"
        let preset = DisplayPreset(name: "Desk", icon: "display", displays: [
            DisplayPresetEntry(displayUUID: airPlay, connected: true)
        ])
        let excluded: Set<String> = [airPlay]
        let plan = preset.connectionPlan(
            online: [],
            disconnected: [airPlay],
            neverDisconnect: excluded
        )
        XCTAssertTrue(plan.reconnect.isEmpty)
        let normalPlan = preset.connectionPlan(online: [], disconnected: [airPlay])
        XCTAssertEqual(normalPlan.reconnect, [CrispVirtualDisplayIdentity.canonicalUUID(airPlay)])
    }
}
