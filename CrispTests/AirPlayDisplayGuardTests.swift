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
            excluded: excluded
        )
        XCTAssertFalse(plan.disconnect.contains(CrispVirtualDisplayIdentity.canonicalUUID(airPlay)))
        XCTAssertEqual(plan.disconnect, [physical])
    }

    func testPresetNeverReconnectsOrTouchesAirPlayEvenWhenIncluded() {
        let airPlay = "133DBF7C-C119-43A4-B6F0-3632F79E8D58"
        let physical = "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243"
        let crispVirtual = CrispVirtualDisplayIdentity.uuid(productID: 1, serialNumber: 1)
        let preset = DisplayPreset(
            name: "Remote",
            icon: "display",
            displays: [
                DisplayPresetEntry(displayUUID: airPlay, connected: true),
                DisplayPresetEntry(displayUUID: crispVirtual, connected: true)
            ]
        )
        let excluded: Set<String> = [airPlay]
        let plan = preset.connectionPlan(
            online: [airPlay, physical, crispVirtual],
            disconnected: [],
            excluded: excluded
        )
        XCTAssertTrue(plan.reconnect.isEmpty)
        XCTAssertTrue(plan.disconnect.isEmpty)
    }

    func testSanitizedDropsOfflineAirPlayEntriesAndMirrorLinks() {
        let airPlay = "133DBF7C-C119-43A4-B6F0-3632F79E8D58"
        let physical = "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243"
        let preset = DisplayPreset(name: "Desk", icon: "display", displays: [
            DisplayPresetEntry(displayUUID: airPlay, width: 1440, height: 900, connected: true, mirrorSourceUUID: physical),
            DisplayPresetEntry(displayUUID: physical, width: 2560, height: 1440, connected: true, mirrorSourceUUID: airPlay)
        ])
        let clean = preset.sanitized(excludingAirPlay: [airPlay])
        XCTAssertEqual(clean.displays.count, 1)
        XCTAssertEqual(clean.displays.first?.stableDisplayUUID, physical)
        XCTAssertNil(clean.displays.first?.mirrorSourceUUID)
        // AirPlay as mirror source must also be blocked in mirrorPlan.
        let mirrorPlan = clean.mirrorPlan(online: [physical, airPlay], currentMirrors: [physical: airPlay], excluded: [airPlay])
        XCTAssertTrue(mirrorPlan.mirror.isEmpty)
        XCTAssertTrue(mirrorPlan.unmirror.isEmpty)
    }

    func testKnownAirPlayUUIDPersistsAndNameFallbackMatchesRealNames() throws {
        let suite = "com.crisp.tests.airplay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(AirPlayDisplayGuard.recordKnownAirPlayUUID("133dbf7c-c119-43a4-b6f0-3632f79e8d58", defaults: defaults))
        XCTAssertFalse(AirPlayDisplayGuard.recordKnownAirPlayUUID("133DBF7C-C119-43A4-B6F0-3632F79E8D58", defaults: defaults))
        XCTAssertTrue(AirPlayDisplayGuard.isKnownAirPlayUUID("133DBF7C-C119-43A4-B6F0-3632F79E8D58", defaults: defaults))

        XCTAssertTrue(AirPlayDisplayGuard.isAirPlayDisplayName("xiaomi-nexus（隔空播放）"))
        XCTAssertTrue(AirPlayDisplayGuard.isAirPlayDisplayName("Living Room (AirPlay)"))
        XCTAssertTrue(AirPlayDisplayGuard.isAirPlayDisplayName("Living Room (airplay)"))
        XCTAssertFalse(AirPlayDisplayGuard.isAirPlayDisplayName("T270LG"))
        XCTAssertFalse(AirPlayDisplayGuard.isAirPlayDisplayName("nexus  screen"))
    }

    func testDDCPhysicalExternalFilterExcludesVirtualAndAirPlay() {
        XCTAssertTrue(DDCServiceMatcher.isDDCPhysicalExternal(vendor: 0x2613, model: 0x2700, isBuiltin: false, isAirPlay: false))
        XCTAssertFalse(DDCServiceMatcher.isDDCPhysicalExternal(vendor: 0x6161706C, model: 0x61697270, isBuiltin: false, isAirPlay: true))
        XCTAssertFalse(DDCServiceMatcher.isDDCPhysicalExternal(
            vendor: CrispVirtualDisplayIdentity.vendorID, model: 0x4F5D, isBuiltin: false, isAirPlay: false
        ))
        XCTAssertFalse(DDCServiceMatcher.isDDCPhysicalExternal(vendor: 0x756E6B6E, model: 0x76697274, isBuiltin: false, isAirPlay: false))
        XCTAssertFalse(DDCServiceMatcher.isDDCPhysicalExternal(vendor: 0x610, model: 0x1234, isBuiltin: true, isAirPlay: false))
    }
}
