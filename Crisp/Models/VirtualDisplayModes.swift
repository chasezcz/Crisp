import Foundation

/// Pure geometry and mode-list planning for Crisp virtual displays.
///
/// `VirtualDisplayConfig.width` / `height` are **logical ("looks like") points**.
/// `CGVirtualDisplayMode(width:height:refreshRate:)` takes **backing pixels**, and
/// WindowServer only mints a working 2x HiDPI mode for logical size `(lw, lh)` when
/// BOTH `(2*lw, 2*lh)` and `(lw, lh)` pixel modes are declared (verified in
/// `scripts/mirror-hidpi-probe.swift` and `MirroredModeService`).
enum VirtualDisplayModes {
    /// Minimum logical dimension shown in Crisp's resolution list
    /// (mirrors `DisplayModeGeometry.isResolutionMenuEligible`: height >= 720, width >= 1280).
    static let minMenuLogicalWidth = 1280
    static let minMenuLogicalHeight = 720

    /// Cap the number of HiDPI logical sizes so the declared pixel-mode object count
    /// stays well below WindowServer's ~400-object ceiling once refresh rates multiply it.
    static let maxHiDPILogicalSizes = 28

    struct PixelSize: Hashable {
        let width: Int
        let height: Int
    }

    struct ModeEntry: Equatable {
        let width: Int
        let height: Int
        let pixelWidth: Int
        let refreshRate: Double
    }

    struct LogicalSize: Hashable, Comparable {
        let width: Int
        let height: Int

        static func < (lhs: LogicalSize, rhs: LogicalSize) -> Bool {
            lhs.width != rhs.width ? lhs.width < rhs.width : lhs.height < rhs.height
        }
    }

    /// Logical HiDPI sizes a HiDPI virtual display declares, ordered narrowest to widest.
    ///
    /// The configured default logical size `(width, height)` is the widest HiDPI stop;
    /// narrower stops give "Larger Text" steps down to 50% (or the 1280x720 menu floor).
    /// Non-HiDPI virtual displays have no ladder — just `(width, height)`.
    static func hiDPILogicalSizes(defaultWidth: Int, defaultHeight: Int) -> [LogicalSize] {
        guard defaultWidth >= 2, defaultHeight >= 2,
              defaultWidth.isMultiple(of: 2), defaultHeight.isMultiple(of: 2) else { return [] }
        let minW = max(minMenuLogicalWidth, defaultWidth / 2)
        guard minW <= defaultWidth else {
            return [LogicalSize(width: defaultWidth, height: defaultHeight)]
        }

        var sizes = Set<LogicalSize>()
        let aspect = Double(defaultHeight) / Double(defaultWidth)

        func add(width candidate: Int) {
            let lw = candidate & ~1
            let lh = (Int((Double(lw) * aspect).rounded()) & ~1)
            guard lw >= minW, lh >= minMenuLogicalHeight, lw <= defaultWidth else { return }
            sizes.insert(LogicalSize(width: lw, height: lh))
        }

        // Fine 16-point grid near the default size (BetterDisplay's grid, even steps keep 2x integer).
        var fine = defaultWidth
        let fineFloor = max(minW, defaultWidth - 12 * 16)
        while fine >= fineFloor {
            add(width: fine)
            fine -= 16
        }

        // Familiar scale ratios across the rest of the 50%..100% range, so common client
        // sizes (1920, 1600, 1440, 1280 on a 2560 logical desktop) are always present.
        let ratios: [Double] = [0.50, 0.55, 0.60, 0.625, 0.65, 0.70, 2.0 / 3.0, 0.75, 0.80, 0.85, 0.875, 0.90, 0.95, 1.0]
        for ratio in ratios {
            add(width: Int((Double(defaultWidth) * ratio).rounded()))
        }

        var ordered = sizes.sorted()
        if ordered.count > maxHiDPILogicalSizes {
            // Keep endpoints and evenly thin the middle so the slider stays well spaced.
            let last = ordered.count - 1
            var thinned: [LogicalSize] = []
            for index in 0..<maxHiDPILogicalSizes {
                let pick = Int((Double(index) * Double(last) / Double(maxHiDPILogicalSizes - 1)).rounded())
                thinned.append(ordered[pick])
            }
            var deduped: [LogicalSize] = []
            for size in thinned where deduped.last != size { deduped.append(size) }
            ordered = deduped
        }
        return ordered
    }

    /// Every backing pixel size to pass to `CGVirtualDisplayMode(width:height:)` (deduped, sorted).
    static func pixelSizesToDeclare(configWidth: Int, configHeight: Int, hiDPI: Bool) -> [PixelSize] {
        guard configWidth > 0, configHeight > 0 else { return [] }
        guard hiDPI else { return [PixelSize(width: configWidth, height: configHeight)] }
        var out = Set<PixelSize>()
        for size in hiDPILogicalSizes(defaultWidth: configWidth, defaultHeight: configHeight) {
            out.insert(PixelSize(width: size.width * 2, height: size.height * 2))
            out.insert(PixelSize(width: size.width, height: size.height))
        }
        return out.sorted { $0.width != $1.width ? $0.width < $1.width : $0.height < $1.height }
    }

    /// Maximum backing pixels across declared modes — descriptor.maxPixelsWide / maxPixelsHigh.
    static func maxBackingSize(configWidth: Int, configHeight: Int, hiDPI: Bool,
                               extraLogicalSizes: [LogicalSize] = []) -> PixelSize {
        var declared = pixelSizesToDeclare(configWidth: configWidth, configHeight: configHeight, hiDPI: hiDPI)
        for extra in extraLogicalSizes where hiDPI {
            declared.append(PixelSize(width: extra.width * 2, height: extra.height * 2))
            declared.append(PixelSize(width: extra.width, height: extra.height))
        }
        return PixelSize(width: declared.map(\.width).max() ?? configWidth,
                         height: declared.map(\.height).max() ?? configHeight)
    }

    /// Logical (points) dimensions used to match a `CGDisplayMode` in Crisp's lists.
    static func targetLogicalSize(configWidth: Int, configHeight: Int, hiDPIEnabled: Bool,
                                  requestLogicalWidth: Int? = nil, requestLogicalHeight: Int? = nil) -> LogicalSize {
        let w = requestLogicalWidth ?? configWidth
        let h = requestLogicalHeight ?? configHeight
        return LogicalSize(width: w, height: h)
    }

    /// Picks the best mode out of a display's enumerated `(width, height, pixelWidth, refreshRate)` list
    /// for a preset or startup request. Exact logical + HiDPI kind + refresh rate first; never silently
    /// falls back to 1x for an explicit `hiDPI == true` request (returns nil when unavailable).
    static func bestModeIndex(
        logicalWidth: Int, logicalHeight: Int, isHiDPI: Bool, preferredRefreshRate: Double?,
        in modes: [ModeEntry]
    ) -> Int? {
        let matches = modes.indices.filter {
            modes[$0].width == logicalWidth && modes[$0].height == logicalHeight
                && (isHiDPI ? modes[$0].pixelWidth > modes[$0].width : modes[$0].pixelWidth == modes[$0].width)
        }
        guard !matches.isEmpty else { return nil }
        if let rate = preferredRefreshRate,
           let exact = matches.first(where: { abs(modes[$0].refreshRate - rate) < 0.5 }) {
            return exact
        }
        if let rate = preferredRefreshRate,
           let close = matches.first(where: { abs(modes[$0].refreshRate - rate) < 1.0 }) {
            return close
        }
        return matches.max { modes[$0].refreshRate < modes[$1].refreshRate }
    }
}
