import XCTest

final class VirtualDisplayModesTests: XCTestCase {
    func testHiDPILadderIncludesDefaultAndMenuEligibleSteps() {
        let sizes = VirtualDisplayModes.hiDPILogicalSizes(defaultWidth: 1920, defaultHeight: 1200)
        XCTAssertFalse(sizes.isEmpty)
        XCTAssertTrue(sizes.contains(.init(width: 1920, height: 1200)))
        XCTAssertTrue(sizes.contains(.init(width: 1280, height: 800)))
        XCTAssertEqual(sizes.last, .init(width: 1920, height: 1200))
        XCTAssertEqual(sizes, sizes.sorted())
        XCTAssertTrue(sizes.count <= VirtualDisplayModes.maxHiDPILogicalSizes)
        for size in sizes {
            XCTAssertGreaterThanOrEqual(size.width, 1280)
            XCTAssertGreaterThanOrEqual(size.height, 720)
            XCTAssertTrue(size.width.isMultiple(of: 2))
            XCTAssertTrue(size.height.isMultiple(of: 2))
        }
    }

    func testSmallDefaultSizeStillProducesItsOwnStop() {
        let sizes = VirtualDisplayModes.hiDPILogicalSizes(defaultWidth: 1440, defaultHeight: 900)
        XCTAssertEqual(sizes.last, .init(width: 1440, height: 900))
    }

    func testPixelSizesAreDeclaredInPairsForHiDPI() {
        let pixels = VirtualDisplayModes.pixelSizesToDeclare(configWidth: 1920, configHeight: 1200, hiDPI: true)
        let set = Set(pixels)
        for logical in VirtualDisplayModes.hiDPILogicalSizes(defaultWidth: 1920, defaultHeight: 1200) {
            XCTAssertTrue(set.contains(.init(width: logical.width * 2, height: logical.height * 2)))
            XCTAssertTrue(set.contains(.init(width: logical.width, height: logical.height)))
        }
        XCTAssertEqual(VirtualDisplayModes.maxBackingSize(configWidth: 1920, configHeight: 1200, hiDPI: true).width, 3840)
        XCTAssertEqual(VirtualDisplayModes.maxBackingSize(configWidth: 1920, configHeight: 1200, hiDPI: true).height, 2400)
    }

    func testNonHiDPIOnlyDeclaresNativeSize() {
        let pixels = VirtualDisplayModes.pixelSizesToDeclare(configWidth: 1920, configHeight: 1200, hiDPI: false)
        XCTAssertEqual(pixels, [.init(width: 1920, height: 1200)])
    }

    func testBestModeIndexNeverSubstitutesOneXForHiDPIRequest() {
        let modes: [VirtualDisplayModes.ModeEntry] = [
            .init(width: 1920, height: 1200, pixelWidth: 1920, refreshRate: 60),
            .init(width: 1920, height: 1200, pixelWidth: 3840, refreshRate: 60),
            .init(width: 1920, height: 1200, pixelWidth: 3840, refreshRate: 120)
        ]
        XCTAssertEqual(
            VirtualDisplayModes.bestModeIndex(logicalWidth: 1920, logicalHeight: 1200, isHiDPI: true,
                                              preferredRefreshRate: 60, in: modes),
            1
        )
        let onlyOneX = [VirtualDisplayModes.ModeEntry(width: 1920, height: 1200, pixelWidth: 1920, refreshRate: 60)]
        XCTAssertNil(VirtualDisplayModes.bestModeIndex(logicalWidth: 1920, logicalHeight: 1200, isHiDPI: true,
                                                       preferredRefreshRate: 60, in: onlyOneX))
    }
}
