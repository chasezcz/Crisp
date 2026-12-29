import Foundation

/// Pure layout, orientation and post-apply verification rules for display presets.
///
/// Applying a preset in order (connect -> disconnect -> rotate -> mode -> one-shot origins)
/// relies on these pure decisions so the geometry and fallback rules are unit-testable
/// without touching WindowServer.
enum PresetLayoutPlan {
    struct ScreenGeometry {
        let id: String
        let savedX: Double
        let savedY: Double
        let width: Int
        let height: Int
        let isMain: Bool
    }

    struct Origin {
        let x: Int
        let y: Int
    }

    struct ModeCandidate: Equatable {
        let width: Int
        let height: Int
        let pixelWidth: Int
        let refreshRate: Double
        var isHiDPI: Bool { pixelWidth > width }

        init(width: Int, height: Int, pixelWidth: Int, refreshRate: Double) {
            self.width = width
            self.height = height
            self.pixelWidth = pixelWidth
            self.refreshRate = refreshRate
        }

        init(width: Int, height: Int, isHiDPI: Bool, refreshRate: Double) {
            self.init(width: width, height: height, pixelWidth: isHiDPI ? width * 2 : width, refreshRate: refreshRate)
        }
    }

    // MARK: - Rotation helpers

    /// Normalizes a stored rotation into 0/90/180/270, nil for unsupported values.
    static func normalizedRotation(_ degrees: Int?) -> Int? {
        guard let degrees else { return nil }
        let mod = ((degrees % 360) + 360) % 360
        return [0, 90, 180, 270].contains(mod) ? mod : nil
    }

    static func isQuarterTurn(_ degrees: Int) -> Bool {
        let r = ((degrees % 180) + 180) % 180
        return r != 0
    }

    // MARK: - Orientation-aware resolution target

    /// Step 1 — which rotation to apply BEFORE mode matching (nil = keep current rotation).
    ///
    /// - Explicit `rotation` (when `canRotate` is true) always wins.
    /// - Legacy preset with no saved rotation: keep current rotation if a matching mode exists;
    ///   otherwise try turning perpendicular (rescues presets saved in portrait whose rotation
    ///   got lost back to landscape).
    static func rotationToApply(
        target: ModeCandidate, rate: Double?,
        savedRotation: Int?, currentRotation: Int, canRotate: Bool,
        modes: [ModeCandidate], allowOneXFallback: Bool
    ) -> Int? {
        let currentRot = normalizedRotation(currentRotation) ?? 0
        let explicit = canRotate ? normalizedRotation(savedRotation) : nil
        if let explicit {
            return explicit == currentRot ? nil : explicit
        }
        if bestModeIndex(w: target.width, h: target.height, hiDPI: target.isHiDPI, rate: rate,
                         in: modes, allowOneXFallback: allowOneXFallback) != nil {
            return nil
        }
        if canRotate {
            let otherRot = currentRot % 180 == 0 ? 90 : 0
            let rotatedModes = modes.map { m in
                let scale = m.width > 0 ? Double(m.pixelWidth) / Double(m.width) : 1.0
                let newPW = Int((Double(m.height) * scale).rounded())
                return ModeCandidate(width: m.height, height: m.width, pixelWidth: max(m.height, newPW), refreshRate: m.refreshRate)
            }
            if bestModeIndex(w: target.width, h: target.height, hiDPI: target.isHiDPI, rate: rate,
                             in: rotatedModes, allowOneXFallback: allowOneXFallback) != nil {
                return otherRot
            }
        }
        return nil
    }

    /// Step 2 — index into the live enumerated `modes` list matching `(w, h, hiDPI, rate)`.
    /// `allowOneXFallback == false` refuses a 1x twin when `hiDPI == true` (Crisp virtual displays).
    static func bestModeIndex(w: Int, h: Int, hiDPI: Bool, rate: Double?,
                              in modes: [ModeCandidate], allowOneXFallback: Bool = true) -> Int? {
        let exactKind = modes.indices.filter { i in
            modes[i].width == w && modes[i].height == h && modes[i].isHiDPI == hiDPI
        }
        let pool = exactKind.isEmpty && allowOneXFallback
            ? modes.indices.filter { modes[$0].width == w && modes[$0].height == h }
            : exactKind
        guard !pool.isEmpty else { return nil }
        if let rate {
            if let idx = pool.first(where: { abs(modes[$0].refreshRate - rate) < 0.5 }) { return idx }
            if let idx = pool.first(where: { abs(modes[$0].refreshRate - rate) < 1.0 }) { return idx }
        }
        // Prefer fixed-rate over variable-rate is handled by list order (caller sorts); pick highest Hz.
        return pool.max { modes[$0].refreshRate < modes[$1].refreshRate }
    }

    // MARK: - Atomic origin computation

    /// Computes a non-overlapping origin for every display in `screens`, anchored so the
    /// main display (or the saved (0,0) display, or the first screen) lands at (0,0).
    ///
    /// Preserves the user's relative placement directions: a display saved to the right of
    /// main stays to the right of main, one below stays below. If saved coordinates overlap
    /// after resolution/rotation changes, displays are nudged along their dominant axis to
    /// the nearest free edge instead of writing overlapping origins one by one.
    static func nonOverlappingOrigins(_ screens: [ScreenGeometry]) -> [String: Origin] {
        guard !screens.isEmpty else { return [:] }
        let anchor: ScreenGeometry
        if let main = screens.first(where: { $0.isMain }) {
            anchor = main
        } else if let zero = screens.first(where: { abs($0.savedX) < 1 && abs($0.savedY) < 1 }) {
            anchor = zero
        } else {
            anchor = screens[0]
        }

        var placed: [(id: String, rect: CGRect)] = []
        var result: [String: Origin] = [anchor.id: Origin(x: 0, y: 0)]
        placed.append((anchor.id, CGRect(x: 0, y: 0, width: anchor.width, height: anchor.height)))

        // Order deterministically: explicit (0,0) secondary entries right after anchor, then by saved position.
        let rest = screens.filter { $0.id != anchor.id }.sorted { lhs, rhs in
            let lDist = abs(lhs.savedX - anchor.savedX) + abs(lhs.savedY - anchor.savedY)
            let rDist = abs(rhs.savedX - anchor.savedX) + abs(rhs.savedY - anchor.savedY)
            return lDist != rDist ? lDist < rDist : lhs.id < rhs.id
        }

        for screen in rest {
            let desiredX = screen.savedX - anchor.savedX
            let desiredY = screen.savedY - anchor.savedY
            let rect = resolvedRect(desiredX: desiredX, desiredY: desiredY,
                                    w: CGFloat(screen.width), h: CGFloat(screen.height),
                                    anchorRect: placed[0].rect, existing: placed.map(\.rect))
            result[screen.id] = Origin(x: Int(rect.minX.rounded()), y: Int(rect.minY.rounded()))
            placed.append((screen.id, rect))
        }
        return result
    }

    private static func resolvedRect(desiredX: Double, desiredY: Double, w: CGFloat, h: CGFloat,
                                     anchorRect: CGRect, existing: [CGRect]) -> CGRect {
        var rect = CGRect(x: desiredX.rounded(), y: desiredY.rounded(), width: w, height: h)
        func overlaps(_ r: CGRect) -> Bool {
            existing.contains { $0.intersects(r) }
        }
        guard overlaps(rect) else { return rect }

        // Nudge along the axis that carries the strongest relative intent away from the anchor.
        let dx = desiredX
        let dy = desiredY
        for _ in 0..<40 where overlaps(rect) {
            let blocker = existing.first { $0.intersects(rect) } ?? anchorRect
            if abs(dy) > abs(dx) {
                if dy >= 0 { rect.origin.y = blocker.maxY } else { rect.origin.y = blocker.minY - h }
            } else {
                if dx >= 0 { rect.origin.x = blocker.maxX } else { rect.origin.x = blocker.minX - w }
            }
            // If push on the dominant axis still collides laterally, slide perpendicular too.
            var guardCount = 0
            while overlaps(rect), guardCount < 10 {
                guardCount += 1
                let other = existing.first { $0.intersects(rect) }!
                if abs(dy) > abs(dx) {
                    rect.origin.x = other.maxX
                } else {
                    rect.origin.y = other.maxY
                }
            }
        }
        return rect
    }

    // MARK: - Connection verification

    struct ConnectionIssue: Equatable {
        let displayUUID: String
        let expectedConnected: Bool
    }

    /// Verifies post-apply online state against the preset's connection intent.
    ///
    /// - `onlineUUIDs`: preset-matching UUIDs of currently online displays.
    /// - `onlinePhysicalUUIDs`: canonical UUIDs of currently online physical displays (non-virtual,
    ///   excluding AirPlay targets whose connection is owned by Screen Mirroring).
    /// - `requiredReconnectUUIDs`: UUIDs that were held in Crisp's disconnected set before apply
    ///   and whose preset entry demands `connected: true`. If still offline after apply, that
    ///   is a real reconnect failure (physically unplugged monitors that were never in `disconnected`
    ///   are not in this set and remain skipped without error, as before).
    /// - `exemptUUIDs`: displays whose connection Crisp never changes (AirPlay screens).
    static func connectionIssues(
        preset: DisplayPreset, onlineUUIDs: Set<String>, onlinePhysicalUUIDs: Set<String>,
        requiredReconnectUUIDs: Set<String>, exemptUUIDs: Set<String> = []
    ) -> [ConnectionIssue] {
        let online = Set(onlineUUIDs.map(CrispVirtualDisplayIdentity.canonicalUUID))
        let required = Set(requiredReconnectUUIDs.map(CrispVirtualDisplayIdentity.canonicalUUID))
        let exempt = Set(exemptUUIDs.map(CrispVirtualDisplayIdentity.canonicalUUID))
        var issues: [ConnectionIssue] = []
        for entry in preset.displays {
            guard !exempt.contains(entry.stableDisplayUUID) else { continue }
            guard let connected = entry.connected else { continue }
            let uuid = entry.stableDisplayUUID
            if !connected, online.contains(uuid) {
                issues.append(ConnectionIssue(displayUUID: uuid, expectedConnected: connected))
            } else if connected, !online.contains(uuid), required.contains(uuid) {
                issues.append(ConnectionIssue(displayUUID: uuid, expectedConnected: connected))
            }
        }
        if preset.canEnterHeadlessOnly, !onlinePhysicalUUIDs.isEmpty {
            for uuid in onlinePhysicalUUIDs.sorted() {
                issues.append(ConnectionIssue(displayUUID: uuid, expectedConnected: false))
            }
        }
        return issues
    }
}
