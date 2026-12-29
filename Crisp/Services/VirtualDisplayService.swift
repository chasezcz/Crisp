import CoreGraphics
import Foundation

// ObjC objects without Sendable conformance, used sequentially (create on main, apply in background, result
// on main), so @unchecked is safe.
extension CGVirtualDisplayDescriptor: @unchecked @retroactive Sendable {}
extension CGVirtualDisplay: @unchecked @retroactive Sendable {}
extension CGVirtualDisplaySettings: @unchecked @retroactive Sendable {}

@MainActor
final class VirtualDisplayService: ObservableObject, @unchecked Sendable {
    static let shared = VirtualDisplayService()
    private init() {
        loadConfigs()
    }

    // MARK: - Config Model

    struct VirtualDisplayConfig: Codable, Identifiable, Equatable {
        let id: UUID
        var name: String
        /// Logical ("looks like") point width.
        var width: Int
        /// Logical ("looks like") point height.
        var height: Int
        var refreshRate: Double
        var hiDPI: Bool
        var autoCreate: Bool
        /// Legacy pre-logical-width flag: `hiDPI` used to mean "offer 2x modes" and
        /// `startsHiDPI` meant "start at 2x" while `width/height` were backing pixels.
        /// Kept optional for decoding and one-time migration; new writes mirror `hiDPI`.
        var startsHiDPI: Bool?

        var productID: UInt32 {
            let bytes = id.uuid
            return UInt32(bytes.0) << 24 | UInt32(bytes.1) << 16 | UInt32(bytes.2) << 8 | UInt32(bytes.3)
        }

        var serialNumber: UInt32 {
            let bytes = id.uuid
            return UInt32(bytes.4) << 24 | UInt32(bytes.5) << 16 | UInt32(bytes.6) << 8 | UInt32(bytes.7)
        }

        var displayUUID: String {
            CrispVirtualDisplayIdentity.uuid(productID: productID, serialNumber: serialNumber)
        }

        /// Whether the configured start mode is 2x HiDPI (`hiDPI` is the source of truth).
        var effectiveHiDPI: Bool { hiDPI }

        init(id: UUID = UUID(), name: String, width: Int, height: Int,
             refreshRate: Double = 60.0, hiDPI: Bool = true, autoCreate: Bool = true) {
            self.id = id
            self.name = name
            self.width = width
            self.height = height
            self.refreshRate = refreshRate
            self.hiDPI = hiDPI
            self.autoCreate = autoCreate
            self.startsHiDPI = hiDPI
        }

    }

    static let refreshRateOptions = CrispControlModel.virtualRefreshRates

    static func summary(_ config: VirtualDisplayConfig) -> String {
        "\(config.width) × \(config.height) · \(RefreshRateFormat.label(config.refreshRate))"
            + (config.effectiveHiDPI ? " · HiDPI" : "")
    }

    // MARK: - State

    @Published var configs: [VirtualDisplayConfig] = []

    @Published private(set) var activeConfigIDs: Set<UUID> = []

    private var activeDisplayObjects: [UUID: CGVirtualDisplay] = [:]

    private let configsKey = "crisp.VirtualDisplayConfigs"
    private let logicalWidthsMigratedKey = "crisp.VirtualDisplayLogicalWidthMigrated"
    private let maxPixelWideFallback: UInt32 = 8192
    private let maxPixelHighFallback: UInt32 = 8192

    /// Vendor ID stamped on every Crisp virtual display: a race-free signature, live the instant the
    /// display is online.
    static let crispVirtualVendorID = CrispVirtualDisplayIdentity.vendorID

    // MARK: - Queries

    func displayID(of configID: UUID) -> CGDirectDisplayID? {
        activeDisplayObjects[configID]?.displayID
    }

    func isActive(_ configID: UUID) -> Bool {
        activeConfigIDs.contains(configID)
    }

    /// The UUID a preset stores: WindowServer gives a virtual display a random UUID on Apple Silicon, so
    /// Crisp's is stored by config identity.
    func presetUUID(of display: DisplayInfo) -> String {
        let id = display.displayID
        guard CGDisplayVendorNumber(id) == Self.crispVirtualVendorID,
              let config = configs.first(where: {
                  $0.productID == CGDisplayModelNumber(id) && $0.serialNumber == CGDisplaySerialNumber(id)
              }) else { return display.displayUUID }
        return config.displayUUID
    }

    func isVirtualDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        // Vendor ID first (live at once, so a new display is filtered on the first refresh); the object set
        // below is a backstop.
        if CGDisplayVendorNumber(displayID) == Self.crispVirtualVendorID { return true }
        return activeDisplayObjects.values.contains { $0.displayID == displayID }
    }

    func configuredRefreshRate(for displayID: CGDirectDisplayID) -> Double? {
        guard CGDisplayVendorNumber(displayID) == Self.crispVirtualVendorID else { return nil }
        let product = CGDisplayModelNumber(displayID)
        let serial = CGDisplaySerialNumber(displayID)
        return configs.first(where: { $0.productID == product && $0.serialNumber == serial })?.refreshRate
    }

    /// Re-asserts the configured refresh rate while preserving the CURRENT logical size
    /// and HiDPI state. Never reverts a preset-chosen size back to the config's default size.
    func applyConfiguredRefreshRate(for displayID: CGDirectDisplayID) async {
        guard let rate = configuredRefreshRate(for: displayID),
              let current = CGDisplayCopyDisplayMode(displayID) else { return }
        if abs(current.refreshRate - rate) < 0.5 { return }
        _ = await applyLogicalMode(
            on: displayID, logicalWidth: current.width, logicalHeight: current.height,
            isHiDPI: current.pixelWidth > current.width, refreshRate: rate
        )
    }

    /// Applies a preset's explicit logical resolution + HiDPI to a Crisp virtual display.
    /// A HiDPI request never silently falls back to 1x.
    @discardableResult
    func applyPresetMode(displayID: CGDirectDisplayID, width: Int, height: Int,
                         isHiDPI: Bool, refreshRate: Double?) async -> Bool {
        let configRate = configuredRefreshRate(for: displayID)
        let preferredRate = refreshRate ?? configRate
        return await applyLogicalMode(
            on: displayID, logicalWidth: width, logicalHeight: height,
            isHiDPI: isHiDPI, refreshRate: preferredRate
        )
    }

    // MARK: - Create / Destroy

    /// Descriptor build and CGVirtualDisplay init run on the main actor (the API requires it); only `apply`
    /// runs off-main, since it can block on WindowServer IPC. See docs/display-notes.md
    /// (VirtualDisplayService.create).
    @discardableResult
    func create(config: VirtualDisplayConfig) async -> Bool {
        await create(config: config, startMode: nil)
    }

    @discardableResult
    private func create(
        config: VirtualDisplayConfig,
        startMode: StartMode?
    ) async -> Bool {
        let normalized = normalizedConfig(config)
        let targetLogicalW = startMode?.width ?? normalized.width
        let targetLogicalH = startMode?.height ?? normalized.height
        let targetHiDPI = startMode?.isHiDPI ?? normalized.effectiveHiDPI
        let targetRate = startMode?.refreshRate ?? normalized.refreshRate
        let extras: [VirtualDisplayModes.LogicalSize] = (targetLogicalW != normalized.width
            || targetLogicalH != normalized.height || targetHiDPI != normalized.effectiveHiDPI)
            ? [.init(width: targetLogicalW, height: targetLogicalH)] : []

        let hiDPI = targetHiDPI
        let maxBacking = VirtualDisplayModes.maxBackingSize(
            configWidth: normalized.width, configHeight: normalized.height,
            hiDPI: normalized.effectiveHiDPI, extraLogicalSizes: extras)
        let pixelSizes = VirtualDisplayModes.pixelSizesToDeclare(
            configWidth: normalized.width, configHeight: normalized.height, hiDPI: normalized.effectiveHiDPI)
        var allPixelSizes = Set(pixelSizes)
        for extra in extras {
            if targetHiDPI {
                allPixelSizes.insert(.init(width: extra.width * 2, height: extra.height * 2))
            }
            allPixelSizes.insert(.init(width: extra.width, height: extra.height))
        }
        let sortedPixels = allPixelSizes.sorted { $0.width != $1.width ? $0.width < $1.width : $0.height < $1.height }
        guard let pixelsWide = UInt32(exactly: maxBacking.width), let pixelsHigh = UInt32(exactly: maxBacking.height),
              pixelsWide > 0, pixelsHigh > 0, !sortedPixels.isEmpty,
              sortedPixels.count * 2 <= 220 else { return false }

        // Registration pops macOS's own "what to show" picker, which steals key focus and
        // would trip the panel's auto-dismiss; harmless at launch since the panel isn't open then.
        PanelOpenGuard.suppressAutoDismiss = true
        defer {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                PanelOpenGuard.suppressAutoDismiss = false
            }
        }

        let descriptor = CGVirtualDisplayDescriptor()
        let ppi: Double = 110.0
        descriptor.sizeInMillimeters = CGSize(
            width: Double(maxBacking.width) / ppi * 25.4,
            height: Double(maxBacking.height) / ppi * 25.4
        )
        descriptor.maxPixelsWide = pixelsWide
        descriptor.maxPixelsHigh = pixelsHigh
        descriptor.name = normalized.name.isEmpty ? String(localized: "Crisp Virtual") : normalized.name
        descriptor.vendorID = Self.crispVirtualVendorID  // must be non-zero or init returns nil
        descriptor.productID = normalized.productID
        descriptor.serialNum = normalized.serialNumber

        guard let virtualDisplay = CGVirtualDisplay(descriptor: descriptor) else {
            return false
        }

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = hiDPI

        // Keep object count well below WindowServer's ~400-object ceiling: ladder modes declare the
        // configured refresh rate, plus 60 Hz when different (never >2 rates for a dense ladder).
        var ladderRates: [Double] = [targetRate]
        for candidate in [normalized.refreshRate, 60.0] where !ladderRates.contains(where: { abs($0 - candidate) < 0.1 }) {
            ladderRates.append(candidate)
        }
        ladderRates = Array(ladderRates.prefix(2))
        var modes: [CGVirtualDisplayMode] = []
        for p in sortedPixels {
            for rate in ladderRates {
                modes.append(CGVirtualDisplayMode(width: UInt(p.width), height: UInt(p.height), refreshRate: rate))
            }
        }
        settings.modes = modes

        let vd = virtualDisplay
        let s = settings
        let applyResult: Bool = await CGHelpers.runWithTimeout(seconds: 10, fallback: false) {
            vd.apply(s)
        }
        guard applyResult else { return false }
        guard virtualDisplay.displayID != kCGNullDirectDisplay else { return false }

        activeDisplayObjects[config.id] = virtualDisplay
        activeConfigIDs.insert(config.id)

        let displayID = virtualDisplay.displayID
        // A Crisp virtual display must be its own extended screen, never a hardware mirror of a
        // physical monitor (mirroring would both steal the physical layout and redirect mode sets).
        _ = await ensureExtended(displayID: displayID)
        return await applyLogicalMode(
            on: displayID, logicalWidth: targetLogicalW, logicalHeight: targetLogicalH,
            isHiDPI: targetHiDPI, refreshRate: targetRate, persist: true
        )
    }

    /// Ensures a virtual display is active and running at the requested logical size.
    /// If the size is outside the currently declared ladder, recreates the display with a
    /// temporary extended ladder (same config UUID, so preset matching stays stable).
    @discardableResult
    func ensureLogicalMode(configID: UUID, width: Int, height: Int, isHiDPI: Bool,
                           refreshRate: Double?) async -> Bool {
        guard let config = configs.first(where: { $0.id == configID }) else { return false }
        if isActive(configID), let displayID = activeDisplayObjects[configID]?.displayID {
            // Never destroy a live virtual screen to change its mode: recreating a Crisp virtual
            // display that a remote client is viewing kills the stream and churns display IDs.
            // Every Crisp ladder already declares dense HiDPI and 1x sizes; apply directly on it.
            let applied = await applyLogicalMode(
                on: displayID, logicalWidth: width, logicalHeight: height,
                isHiDPI: isHiDPI, refreshRate: refreshRate, persist: false
            )
            _ = await ensureExtended(displayID: displayID)
            return applied
        }
        return await create(config: config, startMode: StartMode(width: width, height: height, isHiDPI: isHiDPI, refreshRate: refreshRate))
    }

    /// Unmirrors a Crisp virtual display from anything it might be mirroring so it lives in
    /// its own desktop space. Safe to call repeatedly.
    @discardableResult
    func ensureExtended(displayID: CGDirectDisplayID) async -> Bool {
        var ok = true
        if CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay {
            ok = await MirrorService.shared.disableMirror(displayID: displayID)
        }
        // WindowServer sometimes mirrors a physical display onto a newly created virtual display instead
        // of the reverse; break any mirror link that involves this virtual display.
        for other in CGHelpers.onlineDisplays() where other != displayID {
            if CGDisplayMirrorsDisplay(other) == displayID {
                ok = await MirrorService.shared.disableMirror(displayID: other) && ok
            }
        }
        return ok
    }

    /// Applies an explicit logical point size + HiDPI on a Crisp virtual display, falling back
    /// to a rate in the mode table if the exact refresh rate isn't offered at that size.
    /// When `persist` is true (startup config apply), verifies the mode holds for 0.3 s so a
    /// registration-time WindowServer reset cannot replace it (#284).
    @discardableResult
    func applyLogicalMode(on displayID: CGDirectDisplayID, logicalWidth: Int, logicalHeight: Int,
                          isHiDPI: Bool, refreshRate: Double?, persist: Bool = true) async -> Bool {
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        let wantedPixelsW = isHiDPI ? logicalWidth * 2 : logicalWidth
        let wantedPixelsH = isHiDPI ? logicalHeight * 2 : logicalHeight

        func findMode() -> CGDisplayMode? {
            guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else { return nil }
            let matches = modes.filter {
                $0.width == logicalWidth && $0.height == logicalHeight
                    && $0.pixelWidth == wantedPixelsW && $0.pixelHeight == wantedPixelsH
            }
            if let rate = refreshRate, let exact = matches.first(where: { abs($0.refreshRate - rate) < 0.5 }) {
                return exact
            }
            if let rate = refreshRate, let close = matches.first(where: { abs($0.refreshRate - rate) < 1.0 }) {
                return close
            }
            return matches.max { $0.refreshRate < $1.refreshRate }
        }

        for _ in 0..<10 {
            guard let target = findMode() else {
                await ReconfigEvents.shared.next(for: displayID, matching: .setModeFlag, timeout: 0.3)
                continue
            }
            if let cur = CGDisplayCopyDisplayMode(displayID),
               cur.width == target.width, cur.height == target.height,
               cur.pixelWidth == target.pixelWidth,
               abs(cur.refreshRate - target.refreshRate) < 0.5 {
                // Already on target: no mode-set event will fire for a no-op change.
                return true
            }
            _ = await ResolutionService.applyModeSync(target, on: displayID)
            // Wait briefly for WindowServer to report the settled mode before re-issuing.
            for _ in 0..<10 {
                if let cur = CGDisplayCopyDisplayMode(displayID),
                   cur.width == target.width, cur.height == target.height,
                   cur.pixelWidth == target.pixelWidth {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        guard let cur = CGDisplayCopyDisplayMode(displayID) else { return false }
        return cur.width == logicalWidth && cur.height == logicalHeight
            && (cur.pixelWidth > cur.width) == isHiDPI
    }

    func destroyAll() {
        for uuid in activeConfigIDs {
            activeDisplayObjects.removeValue(forKey: uuid)
        }
        activeConfigIDs.removeAll()
    }

    func setActive(_ enabled: Bool, configID: UUID) async -> Bool {
        guard let config = configs.first(where: { $0.id == configID }) else { return false }
        if enabled {
            if !isActive(configID), !(await create(config: config)) { return false }
            guard let displayID = activeDisplayObjects[configID]?.displayID else { return false }
            var online = false
            for _ in 0..<30 {
                if CGDisplayIsOnline(displayID) != 0 { online = true; break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard online else { return false }
            _ = await ensureExtended(displayID: displayID)
            return true
        }
        guard let displayID = activeDisplayObjects[configID]?.displayID else { return true }
        // Another lit display must stay: an active one, or one mirroring this virtual (online but not
        // active). Not every online display: a #91 zero-EDID stub is online and shows nothing.
        guard CGHelpers.onlineDisplays().contains(where: {
            $0 != displayID && (CGDisplayIsActive($0) != 0 || CGDisplayMirrorsDisplay($0) == displayID)
        }) else { return false }
        destroy(configID: configID)
        await waitForDisplayOffline(displayID)
        return !isDisplayOnline(displayID)
    }

    @discardableResult
    func destroy(configID: UUID) -> Bool {
        guard activeDisplayObjects[configID] != nil else {
            return false
        }

        activeDisplayObjects.removeValue(forKey: configID)
        activeConfigIDs.remove(configID)

        return true
    }

    // MARK: - Config Management

    @discardableResult
    func addAndCreate(_ config: VirtualDisplayConfig) async -> Bool {
        guard !configs.contains(where: { $0.id == config.id }) else {
            return await create(config: config)
        }
        // Create first; only persist on success to avoid stale config if process crashes.
        if await create(config: config) {
            configs.append(config)
            saveConfigs()
            return true
        }
        return false
    }

    func removeConfig(id: UUID) {
        destroy(configID: id)
        configs.removeAll { $0.id == id }
        saveConfigs()
    }

    /// Name/autoCreate update in place; resolution, HiDPI and refresh-rate changes recreate the live display.
    @discardableResult
    func updateConfig(_ updated: VirtualDisplayConfig) async -> Bool {
        guard let idx = configs.firstIndex(where: { $0.id == updated.id }) else { return false }
        let old = configs[idx]
        var next = normalizedConfig(updated)
        next.startsHiDPI = next.hiDPI
        configs[idx] = next
        saveConfigs()

        let modeChanged = old.width != next.width
            || old.height != next.height
            || old.hiDPI != next.hiDPI
            || old.refreshRate != next.refreshRate
        if modeChanged && isActive(updated.id) {
            if let displayID = activeDisplayObjects[updated.id]?.displayID,
               await applyLogicalMode(on: displayID, logicalWidth: next.width, logicalHeight: next.height,
                                      isHiDPI: next.hiDPI, refreshRate: next.refreshRate, persist: false) {
                return true
            }
            let oldDisplayID = activeDisplayObjects[updated.id]?.displayID
            destroy(configID: updated.id)
            if let oldDisplayID { await waitForDisplayOffline(oldDisplayID) }
            return await create(config: next)
        }
        return true
    }

    private func normalizedConfig(_ config: VirtualDisplayConfig) -> VirtualDisplayConfig {
        var c = config
        // Keep stored fields coherent; `width`/`height` are logical points in all new code.
        c.hiDPI = config.effectiveHiDPI
        c.startsHiDPI = c.hiDPI
        return c
    }

    private func isDisplayOnline(_ displayID: CGDirectDisplayID) -> Bool {
        CGHelpers.onlineDisplays().contains(displayID)
    }

    /// Bounded wait for a torn-down virtual display to leave the online list: teardown is async, on
    /// WindowServer's time.
    private func waitForDisplayOffline(_ displayID: CGDirectDisplayID) async {
        guard isDisplayOnline(displayID) else { return }
        await ReconfigEvents.shared.next(for: displayID, matching: .removeFlag, timeout: 1.5)
    }

    // MARK: - Persistence

    private func loadConfigs() {
        guard let data = UserDefaults.standard.data(forKey: configsKey),
              let decoded = try? JSONDecoder().decode([VirtualDisplayConfig].self, from: data)
        else { return }
        if UserDefaults.standard.bool(forKey: logicalWidthsMigratedKey) {
            configs = decoded.map(normalizedConfig)
        } else {
            // One-time migration from backing-pixel dimensions to logical dimensions:
            // previously `startsHiDPI == true` started at `width/2 × height/2` HiDPI, which
            // shrank `1920x1200` configs down to an unreadable `960x600` desktop. Treating
            // `width`/`height` directly as the logical target keeps the intended 1920x1200
            // Retina desktop and never changes `width/height` numbers unexpectedly.
            configs = decoded.map(normalizedConfig)
            UserDefaults.standard.set(true, forKey: logicalWidthsMigratedKey)
            saveConfigs()
        }

        // Delay lets WindowServer stabilise before re-creating autoCreate virtual displays.
        let autoCreateConfigs = configs.filter { $0.autoCreate }
        if !autoCreateConfigs.isEmpty {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 800_000_000)
                for config in autoCreateConfigs {
                    // A virtual display from a crashed previous session may still be registered.
                    guard !virtualDisplayAlreadyExists(config: config) else {
                        continue
                    }
                    _ = await create(config: config)
                }
            }
        }
    }

    private func virtualDisplayAlreadyExists(config: VirtualDisplayConfig) -> Bool {
        for displayID in CGHelpers.onlineDisplays() {
            if CGDisplayVendorNumber(displayID) == Self.crispVirtualVendorID,
               CGDisplayModelNumber(displayID) == config.productID,
               CGDisplaySerialNumber(displayID) == config.serialNumber {
                return true
            }
        }
        return false
    }

    private func saveConfigs() {
        guard let data = try? JSONEncoder().encode(configs) else { return }
        UserDefaults.standard.set(data, forKey: configsKey)
    }
}

extension DisplayInfo {
    var presetUUID: String { VirtualDisplayService.shared.presetUUID(of: self) }
}

extension VirtualDisplayService {
    struct StartMode {
        let width: Int
        let height: Int
        let isHiDPI: Bool
        let refreshRate: Double?
    }
}
