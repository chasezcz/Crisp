import Foundation
import CoreGraphics
import os.log

/// Executes a preset's display topology, orientation, mode and atomic layout in the
/// safe order so virtual displays and physical monitors never race each other:
///
///   1. Unmirror anything that would block connection or mode changes.
///   2. Connect (and create) every display the preset wants ON, with virtual displays
///      created directly at their target logical size.
///   3. Disconnect every display the preset wants OFF (including ALL physical displays
///      explicitly recorded with `connected: false`). Suspend `reconcile` for the whole batch so the
///      remembered-disconnect replayer never turns our just-connected virtual screen off.
///   4. Set rotation FIRST (so portrait mode tables exist before mode matching).
///   5. Apply logical resolution / HiDPI / refresh rate.
///   6. Write all origins in ONE atomic transaction anchored at (0,0), non-overlapping.
///   7. Verify live state honestly: never leave a checkmark on a failed connection.
@MainActor
final class PresetApplyEngine {
    static let shared = PresetApplyEngine()
    private init() {}

    private nonisolated static let log = Logger(subsystem: "com.crisp.app", category: "preset")

    struct Result: Equatable {
        var connectionFailure = false
        var refusedResolutions: [PresetApplyFailure.Refusal] = []
    }

    func apply(_ rawPreset: DisplayPreset) async -> Result {
        var outcome = Result()
        let toggle = PhysicalDisplayToggleService.shared
        // AirPlay (Screen Mirroring) is never part of a preset's scope: no connection,
        // mode, layout, brightness, or mirror writes targeting an AirPlay display.
        _ = AirPlayDisplayGuard.knownAirPlayUUIDs(probingOnline: true)
        let airPlayIDs = AirPlayDisplayGuard.knownAirPlayUUIDs(probingOnline: false)
        let preset = rawPreset.sanitized(excludingAirPlay: airPlayIDs)
        disconnectedBeforeApply = Set(toggle.disconnected.map { CrispVirtualDisplayIdentity.canonicalUUID($0.uuid) })
        toggle.presetBatchInProgress = true
        defer { toggle.presetBatchInProgress = false }

        await breakMirrorsBlocking(preset)

        guard await connectWanted(preset, outcome: &outcome) else {
            outcome.connectionFailure = true
            return outcome
        }
        await disconnectUnwanted(preset, outcome: &outcome)

        var live = await reloadLiveDisplays()
        let airPlayUUIDs = Set(live.filter(\.isAirPlayScreen).map { CrispVirtualDisplayIdentity.canonicalUUID($0.presetUUID) })
        let onlineUUIDs = Set(live.map { CrispVirtualDisplayIdentity.canonicalUUID($0.presetUUID) })
        let requiredReconnect: Set<String> = Set(preset.displays.compactMap { entry in
            entry.connected == true && disconnectedBeforeApply.contains(entry.stableDisplayUUID)
                ? entry.stableDisplayUUID : nil
        })
        let issues = PresetLayoutPlan.connectionIssues(
            preset: preset, onlineUUIDs: onlineUUIDs,
            requiredReconnectUUIDs: requiredReconnect, exemptUUIDs: airPlayUUIDs)
        // A screen wanted ON that never came back online is a real apply failure. A screen
        // that could not turn off (e.g. last active panel protection) is logged but never
        // blocks applying the rest of the preset's resolution, layout and color settings.
        let blockingIssues = issues.filter(\.expectedConnected)
        if !issues.isEmpty {
            Self.log.error("preset connection mismatch: \(issues.map { "\($0.displayUUID)=\(String(describing: $0.expectedConnected))" }.joined(separator: ", "), privacy: .public)")
        }
        if !blockingIssues.isEmpty {
            outcome.connectionFailure = true
            return outcome
        }

        // Apply orientation + mode on non-mirroring displays, then atomic layout.
        let mirroringTargets = Set(preset.displays.compactMap { entry -> String? in
            guard entry.connected != false, let src = entry.stableMirrorSourceUUID, !src.isEmpty else { return nil }
            return entry.stableDisplayUUID
        })

        let excludedIDs = airPlayUUIDs.union(Set(airPlayIDs.map { CrispVirtualDisplayIdentity.canonicalUUID($0) }))
        for entry in preset.displays {
            guard entry.connected != false,
                  !mirroringTargets.contains(entry.stableDisplayUUID),
                  !excludedIDs.contains(entry.stableDisplayUUID),
                  let display = live.first(where: { entry.matchesDisplay(uuid: $0.presetUUID) }),
                  display.isOnline,
                  !display.isAirPlayScreen else { continue }
            if let w = entry.width, let h = entry.height {
                let ok = await applyMode(entry: entry, width: w, height: h, to: display)
                if !ok { outcome.refusedResolutions.append(.init(display: display.name, width: w, height: h)) }
            }
        }

        // Reload modes/bounds after rotation and mode switches so origins use true sizes.
        live = await reloadLiveDisplays()
        await applyAtomicLayout(preset, live: live, mirroringTargets: mirroringTargets)

        for entry in preset.displays {
            guard entry.connected != false,
                  !excludedIDs.contains(entry.stableDisplayUUID),
                  let display = live.first(where: { entry.matchesDisplay(uuid: $0.presetUUID) }),
                  display.isOnline,
                  !display.isAirPlayScreen else { continue }
            await applyImageAndColor(entry, to: display)
        }

        await applyMirroring(preset, live: live, excludedIDs: excludedIDs)
        applyNightShift(preset.nightShift)
        return outcome
    }

    private var disconnectedBeforeApply: Set<String> = []

    // MARK: - Connection

    private func breakMirrorsBlocking(_ preset: DisplayPreset) async {
        let displays = DisplayManagerAccessor.shared.displays
        let virtual = VirtualDisplayService.shared
        let inactiveVirtual = virtual.configs.filter { !virtual.isActive($0.id) }.map(\.displayUUID)
        let excludedAirPlay = AirPlayDisplayGuard.knownAirPlayUUIDs(probingOnline: false)
        let plan = preset.connectionPlan(
            online: Set(displays.filter { $0.isOnline && !$0.isAirPlayScreen }.map(\.presetUUID)),
            disconnected: Set(PhysicalDisplayToggleService.shared.disconnected.map(\.uuid) + inactiveVirtual),
            excluded: excludedAirPlay
        )
        let disconnecting = Set(plan.disconnect)
        for display in displays where display.isOnline {
            guard !display.isAirPlayScreen else { continue }
            let uuid = CrispVirtualDisplayIdentity.canonicalUUID(display.presetUUID)
            let srcID = CGDisplayMirrorsDisplay(display.displayID)
            // Never unmirror an AirPlay target or break its mirror link through another display.
            if let sourceID = MirrorService.shared.mirrorSource(for: display.displayID),
               AirPlayDisplayGuard.isAirPlayDisplay(sourceID) {
                continue
            }
            let source = srcID == kCGNullDirectDisplay ? nil : DisplayInfo.presetUUIDStatic(for: srcID)
            if let source, AirPlayDisplayGuard.isAirPlayPresetUUID(source) { continue }
            let entry = preset.displays.first { $0.matchesDisplay(uuid: uuid) }
            let desired = entry?.stableMirrorSourceUUID
            if source != nil,
               disconnecting.contains(uuid)
                || source.map({ disconnecting.contains($0) }) == true
                || (desired != nil && desired != source) {
                _ = await MirrorService.shared.disableMirror(displayID: display.displayID)
            }
        }
    }

    private func connectWanted(_ preset: DisplayPreset, outcome: inout Result) async -> Bool {
        let virtual = VirtualDisplayService.shared
        let displays = DisplayManagerAccessor.shared.displays
        let onlineVirtualIDs = Set(virtual.configs.filter { virtual.isActive($0.id) }.map(\.displayUUID))
        let excludedSet = Set(AirPlayDisplayGuard.knownAirPlayUUIDs(probingOnline: true).map {
            CrispVirtualDisplayIdentity.canonicalUUID($0)
        })
        let onlineIdentityUUIDs = Set(displays.filter(\.isOnline).map { CrispVirtualDisplayIdentity.canonicalUUID($0.presetUUID) })

        for entry in preset.displays where entry.connected == true {
            if excludedSet.contains(entry.stableDisplayUUID)
                || AirPlayDisplayGuard.isAirPlayPresetUUID(entry.displayUUID) { continue }
            // Already connected virtual config: make sure it runs at the preset's requested mode.
            if let config = virtual.configs.first(where: { entry.matchesDisplay(uuid: $0.displayUUID) }) {
                let key = config.displayUUID
                let alreadyOn = onlineVirtualIDs.contains(key) || onlineUUIDsContainsVirtual(config.displayUUID, in: displays)
                if alreadyOn, let w = entry.width, let h = entry.height {
                    if let id = virtual.displayID(of: config.id),
                       await !virtual.applyPresetMode(displayID: id, width: w, height: h,
                                                      isHiDPI: entry.isHiDPI ?? true, refreshRate: entry.refreshRate) {
                        // Mode outside current ladder: recreate with it included.
                        _ = await virtual.ensureLogicalMode(configID: config.id, width: w, height: h,
                                                            isHiDPI: entry.isHiDPI ?? true, refreshRate: entry.refreshRate)
                    }
                } else if !alreadyOn {
                    if let w = entry.width, let h = entry.height {
                        if !(await virtual.ensureLogicalMode(configID: config.id, width: w, height: h,
                                                             isHiDPI: entry.isHiDPI ?? true, refreshRate: entry.refreshRate)) {
                            return false
                        }
                    } else if !(await virtual.setActive(true, configID: config.id)) {
                        return false
                    }
                }
                continue
            }
            guard !onlineIdentityUUIDs.contains(entry.stableDisplayUUID),
                  !displays.contains(where: { entry.matchesDisplay(uuid: $0.presetUUID) && $0.isOnline }) else { continue }
            // Only Crisp's physical-disconnect records can be reconnected by Crisp. A display that
            // is simply not attached (or is a foreign remote/virtual screen) is skipped, never forced.
            guard PhysicalDisplayToggleService.shared.isDisconnected(uuid: entry.stableDisplayUUID)
                    || PhysicalDisplayToggleService.shared.disconnected.contains(where: {
                        $0.uuid.caseInsensitiveCompare(entry.displayUUID) == .orderedSame
                    }) else { continue }
            _ = await InputSwitchService.shared.reconnect(uuid: entry.stableDisplayUUID)
        }

        // Physical display reconnects are asynchronous: wait until every physical display this
        // preset wants ON is actually back in CGGetOnlineDisplayList before we turn other screens off.
        let wantedPhysical = preset.displays
            .filter { $0.connected == true && !CrispVirtualDisplayIdentity.isCrispVirtualUUID($0.stableDisplayUUID) }
            .filter { !excludedSet.contains($0.stableDisplayUUID) }
            .filter { !AirPlayDisplayGuard.isAirPlayPresetUUID($0.displayUUID) }
            .filter { PhysicalDisplayToggleService.shared.isDisconnected(uuid: $0.displayUUID) }
            .map(\.stableDisplayUUID)
        if !wantedPhysical.isEmpty {
            for _ in 0..<60 {
                let onlinePhys = Set(CGHelpers.onlineDisplays().map { DisplayInfo.presetUUIDStatic(for: $0) })
                    .map(CrispVirtualDisplayIdentity.canonicalUUID)
                let onlineSet = Set(onlinePhys)
                if wantedPhysical.allSatisfy({ onlineSet.contains($0) }) { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        PhysicalDisplayToggleService.shared.displayManager?.refreshDisplays()
        return true
    }

    private func onlineUUIDsContainsVirtual(_ uuid: String, in displays: [DisplayInfo]) -> Bool {
        displays.contains { $0.isOnline && $0.presetUUID == uuid }
    }

    private func disconnectUnwanted(_ preset: DisplayPreset, outcome: inout Result) async {
        let virtual = VirtualDisplayService.shared
        let toggle = PhysicalDisplayToggleService.shared
        let inactiveVirtual = virtual.configs.filter { !virtual.isActive($0.id) }.map(\.displayUUID)
        let displays = DisplayManagerAccessor.shared.displays
        let excludedAirPlay = Set(AirPlayDisplayGuard.knownAirPlayUUIDs(probingOnline: true).map {
            CrispVirtualDisplayIdentity.canonicalUUID($0)
        })
        let plan = preset.connectionPlan(
            online: Set(displays.filter { $0.isOnline && !$0.isAirPlayScreen }.map(\.presetUUID)),
            disconnected: Set(toggle.disconnected.map(\.uuid) + inactiveVirtual),
            excluded: excludedAirPlay
        )

        let toDisconnect = plan.disconnect.filter { uuid in
            !excludedAirPlay.contains(uuid) && !AirPlayDisplayGuard.isAirPlayPresetUUID(uuid)
        }

        // Physical displays first (target virtual screens are already online, so last-screen guards pass),
        // then surplus Crisp virtual displays (so turning off a virtual never races a physical reconnect).
        let physicalToDisconnect = toDisconnect.compactMap { uuid -> DisplayInfo? in
            displays.first { d in
                CrispVirtualDisplayIdentity.canonicalUUID(d.presetUUID) == uuid
                    && d.isOnline && !d.isAirPlayScreen && !virtual.isVirtualDisplay(d.displayID)
            }
        }
        for display in physicalToDisconnect {
            let result = await toggle.disconnect(display, fromPreset: true, deferStateRestore: true)
            if case .failure(.timedOut) = result {
                // Timeout can still land; post-apply enumeration decides honestly.
            } else if case .failure = result {
                Self.log.error("preset disconnect refused for \(display.presetUUID, privacy: .public)")
            }
        }

        for uuid in toDisconnect {
            guard let config = virtualConfigsByUUID()[uuid]
                ?? virtual.configs.first(where: { CrispVirtualDisplayIdentity.canonicalUUID($0.displayUUID) == uuid })
            else { continue }
            if virtual.isActive(config.id) || virtual.displayID(of: config.id).map({ CGDisplayIsOnline($0) != 0 }) == true {
                _ = await virtual.setActive(false, configID: config.id)
            }
        }

        // Wait for async topology to settle (off flags removed, reconnects online).
        for _ in 0..<30 {
            let onlineNow = Set(CGHelpers.onlineDisplays().map {
                CrispVirtualDisplayIdentity.canonicalUUID(DisplayInfo.presetUUIDStatic(for: $0))
            })
            let allDisconnectedOff = toDisconnect.allSatisfy { uuid in
                !onlineNow.contains(CrispVirtualDisplayIdentity.canonicalUUID(uuid))
            }
            if allDisconnectedOff { break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        toggle.displayManager?.refreshDisplays()
        toggle.displayManager?.refreshExistingDisplayModes()
    }

    private func virtualConfigsByUUID() -> [String: VirtualDisplayService.VirtualDisplayConfig] {
        Dictionary(uniqueKeysWithValues: VirtualDisplayService.shared.configs.map { ($0.displayUUID, $0) })
    }

    private func reloadLiveDisplays() async -> [DisplayInfo] {
        DisplayManagerAccessor.shared.displays = DisplayManagerAccessor.shared.displays
        if let dm = PhysicalDisplayToggleService.shared.displayManager {
            dm.refreshDisplays()
        }
        let list = DisplayManagerAccessor.shared.displays.filter(\.isOnline)
        for display in list {
            await display.loadDetails()
            display.currentDisplayMode = DisplayMode.currentMode(for: display.displayID)
        }
        return DisplayManagerAccessor.shared.displays.filter(\.isOnline)
    }

    // MARK: - Orientation & Mode

    private func applyMode(entry: DisplayPresetEntry, width w: Int, height h: Int, to display: DisplayInfo) async -> Bool {
        let virtualService = VirtualDisplayService.shared
        let isVirtual = virtualService.isVirtualDisplay(display.displayID)
        let hiDPI = entry.isHiDPI ?? false

        // Unmirror first (#65) or WindowServer redirects mode changes to the mirror source.
        if !isVirtual, MirroredModeService.shared.isActive(for: display.displayID) {
            if !(await MirroredModeService.shared.restore(display: display)) { return false }
        }

        if isVirtual {
            guard let configID = configID(forVirtualDisplay: display) else { return false }
            // Preset rate wins over config default rate so the entry restores exactly what was saved.
            let ok = await virtualService.ensureLogicalMode(
                configID: configID, width: w, height: h, isHiDPI: hiDPI, refreshRate: entry.refreshRate)
            // WindowServer applies mode changes asynchronously; confirm on the actual current mode
            // for up to 2 s instead of failing on a stale snapshot while the mode settles.
            for _ in 0..<20 {
                if let cur = DisplayMode.currentMode(for: display.displayID),
                   cur.width == w, cur.height == h, cur.isHiDPI == hiDPI {
                    display.currentDisplayMode = cur
                    return true
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            display.currentDisplayMode = DisplayMode.currentMode(for: display.displayID)
            return ok
        }

        // Physical display: orientation first, then match live enumerated modes.
        let currentRot = Int(CGDisplayRotation(display.displayID).rounded())
        let canRotate = ResolutionService.shared.canRotate(display)
        let candidates = display.availableModes.map {
            PresetLayoutPlan.ModeCandidate(width: $0.width, height: $0.height, pixelWidth: $0.pixelWidth, refreshRate: $0.refreshRate)
        }
        if let rot = PresetLayoutPlan.rotationToApply(
            target: .init(width: w, height: h, isHiDPI: hiDPI, refreshRate: entry.refreshRate ?? 60), rate: entry.refreshRate,
            savedRotation: entry.rotation, currentRotation: currentRot, canRotate: canRotate,
            modes: candidates, allowOneXFallback: true
        ), let targetRot = DisplayRotation(rawValue: rot) {
            guard await ResolutionService.shared.setRotation(targetRot, on: display.displayID) else { return false }
            await display.loadDetails()
            display.currentDisplayMode = DisplayMode.currentMode(for: display.displayID)
            display.bounds = CGDisplayBounds(display.displayID)
        } else if let explicit = PresetLayoutPlan.normalizedRotation(entry.rotation), canRotate, explicit != currentRot {
            if let targetRot = DisplayRotation(rawValue: explicit),
               await ResolutionService.shared.setRotation(targetRot, on: display.displayID) {
                await display.loadDetails()
                display.currentDisplayMode = DisplayMode.currentMode(for: display.displayID)
                display.bounds = CGDisplayBounds(display.displayID)
            }
        }

        return await applyPhysicalMode(width: w, height: h, isHiDPI: hiDPI, rate: entry.refreshRate, to: display)
    }

    private func applyPhysicalMode(width w: Int, height h: Int, isHiDPI hiDPI: Bool,
                                   rate: Double?, to display: DisplayInfo) async -> Bool {
        let current = DisplayMode.currentMode(for: display.displayID)
        if let cur = current, cur.width == w, cur.height == h, cur.isHiDPI == hiDPI {
            if rate == nil || abs(cur.refreshRate - (rate ?? cur.refreshRate)) < 1.0 { return true }
        }
        let candidates = display.availableModes.map {
            PresetLayoutPlan.ModeCandidate(width: $0.width, height: $0.height, pixelWidth: $0.pixelWidth, refreshRate: $0.refreshRate)
        }
        guard let idx = PresetLayoutPlan.bestModeIndex(w: w, h: h, hiDPI: hiDPI, rate: rate, in: candidates, allowOneXFallback: true) else {
            // Beyond-cap mirror size (ultrawide #65/#232) is still valid on physical panels.
            if hiDPI, MirroredModeService.beyondCapStops(for: display).contains(where: { $0.width == w && $0.height == h }) {
                return await MirroredModeService.shared.apply(display: display, width: w, height: h)
            }
            return false
        }
        let mode = display.availableModes[idx]
        if let cur = current, cur.width == mode.width, cur.height == mode.height,
           cur.isHiDPI == mode.isHiDPI, abs(cur.refreshRate - mode.refreshRate) < 0.5 {
            return true
        }
        MirroredModeService.shared.forgetSaved(for: display)
        let ok = await ResolutionService.shared.setDisplayMode(mode, for: display.displayID)
        if ok { display.currentDisplayMode = mode }
        return ok
    }

    private func configID(forVirtualDisplay display: DisplayInfo) -> UUID? {
        let target = CrispVirtualDisplayIdentity.canonicalUUID(display.presetUUID)
        return VirtualDisplayService.shared.configs.first { $0.displayUUID == target }?.id
    }

    // MARK: - Atomic layout

    private func applyAtomicLayout(_ preset: DisplayPreset, live: [DisplayInfo], mirroringTargets: Set<String>) async {
        var geometry: [PresetLayoutPlan.ScreenGeometry] = []
        var byUUID: [String: DisplayInfo] = [:]
        var anchorFromPreset: String?

        for entry in preset.displays {
            guard entry.connected != false, !mirroringTargets.contains(entry.stableDisplayUUID),
                  let x = entry.arrangementX, let y = entry.arrangementY else { continue }
            guard let display = live.first(where: { entry.matchesDisplay(uuid: $0.presetUUID) }),
                  display.isOnline, !display.isAirPlayScreen else { continue }
            let size = CGDisplayBounds(display.displayID).size
            let w = max(Int(size.width), 1), h = max(Int(size.height), 1)
            let isMain = entry.arrangementX == 0 && entry.arrangementY == 0 && (anchorFromPreset == nil)
            if isMain { anchorFromPreset = entry.stableDisplayUUID }
            geometry.append(.init(id: entry.stableDisplayUUID, savedX: x, savedY: y, width: w, height: h, isMain: isMain))
            byUUID[entry.stableDisplayUUID] = display
        }
        guard !geometry.isEmpty else { return }

        // Only apply layout when at least one placement changes; avoids unnecessary commits.
        let origins = PresetLayoutPlan.nonOverlappingOrigins(geometry)
        var toApply: [(id: CGDirectDisplayID, x: Int, y: Int)] = []
        for (uuid, origin) in origins {
            guard let display = byUUID[uuid] else { continue }
            toApply.append((display.displayID, origin.x, origin.y))
        }
        let anchorUUID = geometry.first(where: { $0.isMain })?.id
        let mainID = anchorUUID.flatMap { byUUID[$0]?.displayID }
        _ = await ArrangementService.shared.applyLayout(origins: toApply, mainID: mainID)
        PhysicalDisplayToggleService.shared.displayManager?.refreshDisplays()
    }

    // MARK: - Image / Color / Mirror / NightShift

    private func applyImageAndColor(_ entry: DisplayPresetEntry, to display: DisplayInfo) async {
        if let hdr = entry.hdr, BrightnessBoostService.shared.isHDREnabled(for: display) != hdr {
            _ = await BrightnessBoostService.shared.setHDRPreference(hdr, for: display)
        }
        applyColor(entry.color, to: display)
        if let brightness = entry.brightness {
            BrightnessService.shared.setBrightnessSmooth(brightness * 100.0, for: display, isAutoAdjust: false, duration: 0.5)
        }
        if let adjustment = entry.imageAdjustment {
            GammaService.shared.set(adjustment, for: display, fade: 0.5)
        }
    }

    private func applyColor(_ color: PresetColor?, to display: DisplayInfo) {
        guard let color else { return }
        let displayID = display.displayID
        switch color {
        case .referencePreset(let index, let name):
            let service = DisplayPresetService.shared
            guard let target = PresetColor.referencePresetIndex(
                index: index, name: name,
                in: service.presets(for: displayID).map { ($0.index, $0.name) }
            ), service.activePresetIndex(for: displayID) != target else { return }
            service.setActivePreset(index: target, for: displayID)
        case .profile(let path):
            guard ColorProfileService.shared.currentProfileURL(for: displayID)?.path != path,
                  let profile = ICCProfile(url: URL(fileURLWithPath: path)) else { return }
            ColorProfileService.shared.setProfile(profile, for: displayID)
        }
    }

    private func applyMirroring(_ preset: DisplayPreset, live: [DisplayInfo], excludedIDs: Set<String>) async {
        let onlineUUIDs = Set(live.map { CrispVirtualDisplayIdentity.canonicalUUID($0.presetUUID) })
        let excluded = excludedIDs.union(Set(airPlayExcludedUUIDs(in: live)))
        let plan = preset.mirrorPlan(
            online: onlineUUIDs,
            currentMirrors: currentHardwareMirrors(in: live),
            excluded: excluded
        )
        let byUUID = Dictionary(live.map { ($0.presetUUID, $0) }, uniquingKeysWith: { first, _ in first })
        for uuid in plan.unmirror {
            if let display = byUUID.first(where: { $0.key == uuid || CrispVirtualDisplayIdentity.canonicalUUID($0.key) == uuid })?.value,
               !display.isAirPlayScreen,
               await MirrorService.shared.disableMirror(displayID: display.displayID) {
                display.currentDisplayMode = DisplayMode.currentMode(for: display.displayID)
            }
        }
        for link in plan.mirror {
            if let target = byUUID.values.first(where: { CrispVirtualDisplayIdentity.canonicalUUID($0.presetUUID) == link.targetUUID }),
               let source = byUUID.values.first(where: { CrispVirtualDisplayIdentity.canonicalUUID($0.presetUUID) == link.sourceUUID }),
               !target.isAirPlayScreen, !source.isAirPlayScreen,
               await MirrorService.shared.enableMirror(source: source.displayID, target: target.displayID) {
                target.currentDisplayMode = DisplayMode.currentMode(for: target.displayID)
            }
        }
    }

    private func airPlayExcludedUUIDs(in displays: [DisplayInfo]) -> [String] {
        var result = AirPlayDisplayGuard.knownAirPlayUUIDs(probingOnline: false).map {
            CrispVirtualDisplayIdentity.canonicalUUID($0)
        }
        for d in displays where d.isAirPlayScreen {
            result.append(CrispVirtualDisplayIdentity.canonicalUUID(d.presetUUID))
        }
        return result
    }

    private func currentHardwareMirrors(in displays: [DisplayInfo]) -> [String: String] {
        var result: [String: String] = [:]
        for display in displays where display.isOnline {
            if display.isAirPlayScreen { continue }
            if MirroredModeService.shared.isActive(for: display.displayID) { continue }
            guard let sourceID = MirrorService.shared.mirrorSource(for: display.displayID),
                  let source = displays.first(where: { $0.displayID == sourceID }),
                  !source.isAirPlayScreen else { continue }
            let targetUUID = CrispVirtualDisplayIdentity.canonicalUUID(display.presetUUID)
            let sourceUUID = CrispVirtualDisplayIdentity.canonicalUUID(source.presetUUID)
            result[targetUUID] = sourceUUID
        }
        return result
    }

    private func applyNightShift(_ nightShift: Bool?) {
        let effects = CoreBrightnessService.shared
        if let nightShift, effects.nightShiftAvailable, effects.nightShiftEnabled != nightShift {
            effects.setNightShift(nightShift)
        }
    }
}

extension DisplayInfo {
    static func presetUUIDStatic(for displayID: CGDirectDisplayID) -> String {
        let virtual = VirtualDisplayService.shared
        if CGDisplayVendorNumber(displayID) == VirtualDisplayService.crispVirtualVendorID {
            for config in virtual.configs
            where config.productID == CGDisplayModelNumber(displayID)
                && config.serialNumber == CGDisplaySerialNumber(displayID) {
                return config.displayUUID
            }
        }
        return CGHelpers.uuidString(for: displayID) ?? ""
    }
}
