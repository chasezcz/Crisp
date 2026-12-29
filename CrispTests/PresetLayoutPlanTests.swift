import XCTest

final class PresetLayoutPlanTests: XCTestCase {
    func testExplicitRotationAppliedWhenDifferent() {
        let modes: [PresetLayoutPlan.ModeCandidate] = [
            .init(width: 2560, height: 1440, pixelWidth: 2560, refreshRate: 100),
            .init(width: 1440, height: 2560, pixelWidth: 1440, refreshRate: 100)
        ]
        XCTAssertEqual(
            PresetLayoutPlan.rotationToApply(target: .init(width: 1440, height: 2560, isHiDPI: false, refreshRate: 100), rate: 100,
                                             savedRotation: 90, currentRotation: 0, canRotate: true,
                                             modes: modes, allowOneXFallback: true),
            90
        )
        XCTAssertNil(
            PresetLayoutPlan.rotationToApply(target: .init(width: 1440, height: 2560, isHiDPI: false, refreshRate: 100), rate: 100,
                                             savedRotation: 90, currentRotation: 90, canRotate: true,
                                             modes: modes, allowOneXFallback: true)
        )
    }

    func testLegacyPortraitPresetWithoutSavedRotationFallsBackToPortraitTurn() {
        let landscapeOnly: [PresetLayoutPlan.ModeCandidate] = [
            .init(width: 2560, height: 1440, pixelWidth: 2560, refreshRate: 100),
            .init(width: 1920, height: 1080, pixelWidth: 1920, refreshRate: 60)
        ]
        let rot = PresetLayoutPlan.rotationToApply(
            target: .init(width: 1440, height: 2560, isHiDPI: false, refreshRate: 100), rate: 100,
            savedRotation: nil, currentRotation: 0, canRotate: true,
            modes: landscapeOnly, allowOneXFallback: true
        )
        XCTAssertEqual(rot, 90)
    }

    func testPortraitModeMatchesAfterRotationSwap() {
        let portraitModes: [PresetLayoutPlan.ModeCandidate] = [
            .init(width: 1440, height: 2560, pixelWidth: 1440, refreshRate: 100),
            .init(width: 1200, height: 1600, pixelWidth: 1200, refreshRate: 100)
        ]
        XCTAssertEqual(
            PresetLayoutPlan.bestModeIndex(w: 1440, h: 2560, hiDPI: false, rate: 100, in: portraitModes),
            0
        )
        XCTAssertNil(PresetLayoutPlan.bestModeIndex(w: 1440, h: 2560, hiDPI: true, rate: 100, in: portraitModes, allowOneXFallback: false))
    }

    func testNonOverlappingOriginsAnchorMainAtZeroAndSeparateOverlaps() {
        let screens = [
            PresetLayoutPlan.ScreenGeometry(id: "MAIN", savedX: 50, savedY: 10, width: 2560, height: 1440, isMain: true),
            PresetLayoutPlan.ScreenGeometry(id: "SIDE", savedX: 100, savedY: 0, width: 1440, height: 2560, isMain: false),
            PresetLayoutPlan.ScreenGeometry(id: "LEFT", savedX: -1400, savedY: 0, width: 1440, height: 2560, isMain: false)
        ]
        let origins = PresetLayoutPlan.nonOverlappingOrigins(screens)
        XCTAssertEqual(origins["MAIN"]?.x, 0)
        XCTAssertEqual(origins["MAIN"]?.y, 0)
        let rects = screens.map { s -> CGRect in
            let o = origins[s.id]!
            return CGRect(x: o.x, y: o.y, width: s.width, height: s.height)
        }
        for i in 0..<rects.count {
            for j in (i + 1)..<rects.count {
                XCTAssertFalse(rects[i].intersects(rects[j]), "rect \(i) overlaps rect \(j)")
            }
        }
    }

    func testSceneRemembersPhysicalAndVirtualSwitchesWithoutSpecialMode() {
        let vUUID = CrispVirtualDisplayIdentity.uuid(productID: 0x11112222, serialNumber: 0x33334444)
        let remote = DisplayPreset(name: "Remote", icon: "display", displays: [
            DisplayPresetEntry(displayUUID: "PHYS", connected: false),
            DisplayPresetEntry(displayUUID: vUUID, connected: true)
        ])
        let plan = remote.connectionPlan(online: ["PHYS"], disconnected: [])
        XCTAssertEqual(plan.disconnect, ["PHYS"])
        XCTAssertTrue(plan.reconnect.isEmpty)

        let onlinePlan = remote.connectionPlan(online: [], disconnected: [vUUID])
        XCTAssertEqual(onlinePlan.reconnect, [CrispVirtualDisplayIdentity.canonicalUUID(vUUID)])
        XCTAssertEqual(onlinePlan.disconnect, [])
    }

    func testConnectionIssuesReportStuckScreenAndFailedRequiredReconnect() {
        let preset = DisplayPreset(name: "Scene", icon: "display", displays: [
            DisplayPresetEntry(displayUUID: "PHYS1", connected: false),
            DisplayPresetEntry(displayUUID: "PHYS2", connected: true)
        ])
        let issues = PresetLayoutPlan.connectionIssues(
            preset: preset, onlineUUIDs: ["PHYS1"],
            requiredReconnectUUIDs: ["PHYS2"]
        )
        XCTAssertEqual(Set(issues.map(\.displayUUID)), ["PHYS1", "PHYS2"])
    }

    func testConnectionIssuesExemptAirPlayDisplays() {
        let airPlay = "133DBF7C-C119-43A4-B6F0-3632F79E8D58"
        let preset = DisplayPreset(name: "Remote", icon: "display", displays: [
            DisplayPresetEntry(displayUUID: airPlay, connected: false)
        ])
        let issues = PresetLayoutPlan.connectionIssues(
            preset: preset, onlineUUIDs: [airPlay],
            requiredReconnectUUIDs: [], exemptUUIDs: [airPlay]
        )
        XCTAssertTrue(issues.isEmpty)
        let withoutExemption = PresetLayoutPlan.connectionIssues(
            preset: preset, onlineUUIDs: [airPlay],
            requiredReconnectUUIDs: []
        )
        XCTAssertFalse(withoutExemption.isEmpty)
    }

    func testLegacyHeadlessAndShortcutFieldsAreIgnoredOnDecode() throws {
        let legacy = Data("""
        {"id":"11111111-2222-3333-4444-555555555555","name":"Remote","icon":"laptopcomputer",
         "headlessOnly":true,
         "shortcut":{"keyCode":45,"carbonModifiers":6400,"keyLabel":"N"},
         "displays":[{"id":"99999999-8888-7777-6666-555555555555","displayUUID":"0000EEEE-4F5D-1FC9-F211-444900000000",
         "connected":true,"width":2560,"height":1440,"arrangementX":0,"arrangementY":0}]}
        """.utf8)
        let preset = try JSONDecoder().decode(DisplayPreset.self, from: legacy)
        let encoded = try JSONEncoder().encode(preset)
        let json = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(json.contains("headlessOnly"))
        XCTAssertFalse(json.contains("shortcut"))
        XCTAssertTrue(preset.includesConnection)
    }

    func testLegacyPresetWithoutRotationDecodesAndKeepsCompatibility() throws {
        let json = Data("""
        {"id":"11111111-2222-3333-4444-555555555555","name":"Old","icon":"display",
         "displays":[{"id":"99999999-8888-7777-6666-555555555555","displayUUID":"ABC",
         "width":2560,"height":1440,"arrangementX":0,"arrangementY":0}]}
        """.utf8)
        let preset = try JSONDecoder().decode(DisplayPreset.self, from: json)
        XCTAssertNil(preset.displays[0].rotation)
        XCTAssertTrue(preset.includesArrangement)
    }
}
