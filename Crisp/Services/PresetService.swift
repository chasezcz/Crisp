import Foundation
import CoreGraphics
import os.log

@MainActor
final class PresetService: ObservableObject, @unchecked Sendable {
    static let shared = PresetService()
    private static let log = Logger(subsystem: "com.crisp.app", category: "preset")

    @Published var presets: [DisplayPreset] = []
    @Published var isApplying: Bool = false
    @Published var applyingPresetID: UUID? = nil

    /// Preset the user last applied; checked in the UI until a manual change invalidates it. Session-only.
    @Published var activePresetID: UUID? = nil
    /// What the last apply could not do, for the red line under the preset (3 s) and crispctl's reply.
    @Published private(set) var applyFailure: PresetApplyFailure?

    func noteManualChange() {
        guard !isApplying else { return }
        if activePresetID != nil { activePresetID = nil }
    }

    /// Only a preset that controls connection (#211) stops being active when a display is turned on or off
    /// outside a preset.
    func noteConnectionChange() {
        guard let id = activePresetID, presets.first(where: { $0.id == id })?.includesConnection == true else { return }
        noteManualChange()
    }

    /// Night Shift switched in Crisp outside a preset: only a preset that controls it stops
    /// being the active one, so the switch does not uncheck presets it never touched.
    func noteNightShiftChange() {
        guard let id = activePresetID, presets.first(where: { $0.id == id })?.nightShift != nil else { return }
        noteManualChange()
    }

    private let filename = "presets.json"
    private var lastLoadedFileModification: Date?

    private init() {
        loadPresets()
    }

    // MARK: - Persistence

    func loadPresets() {
        guard let data = SettingsService.shared.data(filename: filename) else { return }
        lastLoadedFileModification = modificationDate()
        let decoded = DisplayPreset.decodeList(data)
        presets = decoded?.presets ?? []
        // The next save rewrites the file: keep a copy of what this build could not read.
        if decoded == nil || decoded?.unreadable != 0 {
            let copy = SettingsService.shared.keepCopy(of: filename)
            Self.log.error("presets.json: \(decoded?.unreadable ?? -1, privacy: .public) unreadable entries (-1 = whole file), copy kept: \(copy, privacy: .public)")
        }
    }

    func savePresets() {
        SettingsService.shared.save(presets, filename: filename)
        lastLoadedFileModification = modificationDate()
        // Shortcuts live on presets, so any preset change may add/remove/steal one.
        HotkeyService.shared.syncRegistrations()
    }

    private func normalizeHeadlessEntries(at index: Int) {
        let virtual = VirtualDisplayService.shared
        let displays = DisplayManagerAccessor.shared.displays
        var normalized: [DisplayPresetEntry] = []
        var seen = Set<String>()
        for e in presets[index].displays {
            if seen.contains(e.stableDisplayUUID) { continue }
            seen.insert(e.stableDisplayUUID)
            if CrispVirtualDisplayIdentity.isCrispVirtualUUID(e.displayUUID) {
                var v = e
                let activeConfig = virtual.configs.first { cfg in
                    virtual.isActive(cfg.id) && e.matchesDisplay(uuid: cfg.displayUUID)
                }
                if let cfg = activeConfig, v.connected != false {
                    v.connected = true
                    if v.width == nil, let id = virtual.displayID(of: cfg.id),
                       let mode = CGDisplayCopyDisplayMode(id) {
                        v.width = mode.width; v.height = mode.height
                        v.isHiDPI = mode.pixelWidth > mode.width; v.refreshRate = mode.refreshRate
                    }
                    if v.arrangementX == nil, let id = virtual.displayID(of: cfg.id) {
                        let origin = CGDisplayBounds(id).origin
                        v.arrangementX = origin.x; v.arrangementY = origin.y
                    }
                } else if v.connected == nil {
                    v.connected = false
                }
                normalized.append(v)
            } else {
                normalized.append(DisplayPresetEntry(displayUUID: e.displayUUID, connected: false))
            }
        }
        // Add any virtual configs not yet in the list (off by default).
        for config in virtual.configs where !seen.contains(config.displayUUID) {
            let isOn = virtual.isActive(config.id) || displays.contains { $0.isOnline && $0.presetUUID == config.displayUUID }
            normalized.append(DisplayPresetEntry(displayUUID: config.displayUUID, connected: isOn))
        }
        presets[index].displays = normalized
        presets[index].headlessOnly = true
    }

    private func modificationDate() -> Date? {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Crisp/presets.json")
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Pick up external edits to presets.json (e.g. scripted scene configuration) on next apply.
    func loadPresetsIfCurrent() {
        guard let mtime = modificationDate(), mtime != lastLoadedFileModification else { return }
        loadPresets()
        HotkeyService.shared.syncRegistrations()
    }

    // MARK: - CRUD

    func addPreset(_ preset: DisplayPreset) {
        presets.append(preset)
        savePresets()
    }

    func deletePreset(id: UUID) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        presets.remove(at: index)
        if activePresetID == id { activePresetID = nil }
        savePresets()
    }

    // MARK: - Shortcuts (issue #61)

    /// Sets a preset's shortcut, stealing the combo from every other holder: last save wins.
    func commitShortcut(_ shortcut: KeyboardShortcut?, forPresetID id: UUID) {
        guard SettingsService.shared.assignPresetShortcut(shortcut, forPresetID: id, presets: &presets) else { return }
        savePresets()
    }

    func updatePreset(id: UUID) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        let existing = presets[index]
        let captured = captureCurrentState(
            name: existing.name, icon: existing.icon,
            includeResolution: existing.includesResolution,
            includeBrightness: existing.includesBrightness,
            includeArrangement: existing.includesArrangement,
            includeImageAdjustment: existing.includesImageAdjustment,
            includeHDR: existing.includesHDR,
            includeConnection: existing.includesConnection,
            includeColor: existing.includesColor,
            includeNightShift: existing.includes(.nightShift),
            headlessOnly: existing.isHeadlessOnly
        )
        presets[index].displays = existing.isHeadlessOnly
            ? captured.displays
            : DisplayPreset.updatedEntries(old: existing.displays, captured: captured.displays)
        presets[index].nightShift = captured.nightShift
        savePresets()
        activePresetID = id
    }

    /// Identity updates directly; a capture is dropped or re-captured only when its inclusion changed, so a
    /// rename keeps stored values.
    func editPreset(id: UUID, name: String, icon: String, colorName: String?,
                    captures: Set<PresetCapture>, headlessOnly: Bool = false) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[index].name = name
        presets[index].icon = icon
        presets[index].colorName = colorName
        let wasHeadless = presets[index].isHeadlessOnly
        presets[index].headlessOnly = headlessOnly ? true : nil
        if headlessOnly, !wasHeadless {
            normalizeHeadlessEntries(at: index)
        }
        savePresets()
        for capture in PresetCapture.allCases
        where presets[index].includes(capture) != captures.contains(capture) {
            setCapture(id: id, capture, included: captures.contains(capture))
        }
    }

    /// Off drops the stored value (nil, so apply skips it); on re-captures the live value, impossible for
    /// an offline display.
    func setCapture(id: UUID, _ capture: PresetCapture, included: Bool) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        if capture == .nightShift {
            presets[index].nightShift = included ? CoreBrightnessService.shared.nightShiftEnabled : nil
            savePresets()
            if activePresetID == id { activePresetID = nil }
            return
        }
        let displays = DisplayManagerAccessor.shared.displays
        presets[index].displays = presets[index].displays.map { entry in
            var e = entry
            guard included else {
                e.clear(capture)
                return e
            }
            if capture == .connection,
               let live = displays.first(where: { entry.matchesDisplay(uuid: $0.presetUUID) }),
               live.isAirPlayScreen {
                e.connected = nil
                return e
            }
            if capture == .connection, PhysicalDisplayToggleService.shared.isDisconnected(uuid: entry.displayUUID) {
                e.connected = false
                return e
            }
            if capture == .connection,
               let config = VirtualDisplayService.shared.configs.first(where: { entry.matchesDisplay(uuid: $0.displayUUID) }),
               !VirtualDisplayService.shared.isActive(config.id) {
                e.connected = false
                return e
            }
            guard let live = displays.first(where: { entry.matchesDisplay(uuid: $0.presetUUID) && $0.isOnline }) else {
                return e
            }
            recapture(capture, from: live, in: displays, into: &e)
            return e
        }
        if capture == .connection, included {
            presets[index].displays += offEntries(excluding: presets[index].displays)
        }
        savePresets()
        if activePresetID == id { activePresetID = nil }
    }

    private func recapture(_ capture: PresetCapture, from live: DisplayInfo, in displays: [DisplayInfo],
                           into e: inout DisplayPresetEntry) {
        switch capture {
        case .resolution:
            let mode = live.currentDisplayMode
            e.width = mode?.width ?? live.pixelWidth
            e.height = mode?.height ?? live.pixelHeight
            e.isHiDPI = mode?.isHiDPI ?? false
            e.refreshRate = mode?.refreshRate
        case .brightness:
            e.brightness = live.brightness / 100.0
        case .arrangement:
            e.arrangementX = live.bounds.origin.x
            e.arrangementY = live.bounds.origin.y
            e.mirrorSourceUUID = mirrorSourceUUID(of: live, in: displays)
            e.rotation = live.rotationDegrees
        case .imageAdjustment:
            e.imageAdjustment = imageAdjustment(of: live)
        case .hdr:
            e.hdr = hdr(of: live)
        case .connection:
            e.connected = true
        case .color:
            e.color = color(of: live)
        case .nightShift:
            break  // setCapture stores it on the preset
        }
    }

    // MARK: - Apply

    func applyPreset(_ preset: DisplayPreset) async {
        guard !isApplying else { return }
        isApplying = true
        applyingPresetID = preset.id
        defer {
            isApplying = false
            applyingPresetID = nil
        }

        applyFailure = nil
        // Re-read from disk in case the file was edited while Crisp ran (keeps external edits live).
        loadPresetsIfCurrent()
        let toApply = presets.first(where: { $0.id == preset.id }) ?? preset

        let outcome = await PresetApplyEngine.shared.apply(toApply)
        if outcome.connectionFailure || !outcome.refusedResolutions.isEmpty {
            activePresetID = nil
            applyFailure = PresetApplyFailure(presetID: toApply.id, refusals: outcome.refusedResolutions)
        } else {
            activePresetID = toApply.id
        }
        let failure = applyFailure
        if failure != nil {
            clearErrorLater { [self] in if applyFailure == failure { applyFailure = nil } }
        }
    }

    // MARK: - Capture

    /// Snapshots the online displays into a new preset; an excluded attribute is stored nil and left alone
    /// on apply.
    func captureCurrentState(name: String, icon: String,
                             includeResolution: Bool = true,
                             includeBrightness: Bool = true,
                             includeArrangement: Bool = true,
                             includeImageAdjustment: Bool = false,
                             includeHDR: Bool = false,
                             includeConnection: Bool = false,
                             includeColor: Bool = false,
                             includeNightShift: Bool = false,
                             headlessOnly: Bool = false) -> DisplayPreset {
        let displays = DisplayManagerAccessor.shared.displays
        var entries: [DisplayPresetEntry] = displays.compactMap { display -> DisplayPresetEntry? in
            guard display.isOnline else { return nil }
            let isVirt = VirtualDisplayService.shared.isVirtualDisplay(display.displayID)
            if headlessOnly && !isVirt && !display.isAirPlayScreen {
                // Physical screens are explicitly off in a Laptop preset; store no geometry for them.
                return DisplayPresetEntry(displayUUID: display.presetUUID, connected: false)
            }
            let mode = display.currentDisplayMode
            return DisplayPresetEntry(
                displayUUID: display.presetUUID,
                width: includeResolution ? (mode?.width ?? display.pixelWidth) : nil,
                height: includeResolution ? (mode?.height ?? display.pixelHeight) : nil,
                isHiDPI: includeResolution ? (mode?.isHiDPI ?? false) : nil,
                refreshRate: includeResolution ? mode?.refreshRate : nil,
                brightness: includeBrightness ? display.brightness / 100.0 : nil,
                arrangementX: includeArrangement ? display.bounds.origin.x : nil,
                arrangementY: includeArrangement ? display.bounds.origin.y : nil,
                rotation: includeArrangement ? display.rotationDegrees : nil,
                imageAdjustment: includeImageAdjustment ? imageAdjustment(of: display) : nil,
                hdr: includeHDR ? hdr(of: display) : nil,
                connected: (includeConnection || headlessOnly) ? true : nil,
                color: includeColor ? color(of: display) : nil,
                mirrorSourceUUID: includeArrangement ? mirrorSourceUUID(of: display, in: displays) : nil
            )
        }
        if includeConnection { entries += offEntries(excluding: entries) }
        var preset = DisplayPreset(name: name, icon: icon, displays: entries)
        if includeNightShift { preset.nightShift = CoreBrightnessService.shared.nightShiftEnabled }
        if headlessOnly {
            preset.headlessOnly = true
            // Every Crisp virtual config that was OFF during capture must be explicitly off,
            // except the currently active ones just captured above; physical entries are marked false
            // in preset metadata via headlessOnly on apply, never hidden.
            let activeIDs = Set(entries.map(\.stableDisplayUUID))
            preset.displays += VirtualDisplayService.shared.configs
                .filter { !VirtualDisplayService.shared.isActive($0.id) && !activeIDs.contains($0.displayUUID) }
                .map { DisplayPresetEntry(displayUUID: $0.displayUUID, connected: false) }
        }
        return preset
    }

    private func offEntries(excluding entries: [DisplayPresetEntry]) -> [DisplayPresetEntry] {
        var result = PhysicalDisplayToggleService.shared.disconnected
            .filter { record in !entries.contains { $0.matchesDisplay(uuid: record.uuid) } }
            .map { DisplayPresetEntry(displayUUID: $0.uuid, connected: false) }
        let virtual = VirtualDisplayService.shared
        let recorded = Set((entries + result).map(\.stableDisplayUUID))
        result += virtual.configs
            .filter { !virtual.isActive($0.id) && !recorded.contains(CrispVirtualDisplayIdentity.canonicalUUID($0.displayUUID)) }
            .map { DisplayPresetEntry(displayUUID: $0.displayUUID, connected: false) }
        return result
    }

    private func imageAdjustment(of display: DisplayInfo) -> GammaAdjustment {
        var adjustment = GammaService.shared.loadSavedState(for: display) ?? GammaAdjustment()
        adjustment.isPaused = false
        return adjustment
    }

    private func mirrorSourceUUID(of display: DisplayInfo, in displays: [DisplayInfo]) -> String {
        if MirroredModeService.shared.isActive(for: display.displayID) { return "" }
        guard let sourceID = MirrorService.shared.mirrorSource(for: display.displayID),
              let source = displays.first(where: { $0.displayID == sourceID }) else { return "" }
        return CrispVirtualDisplayIdentity.canonicalUUID(source.presetUUID)
    }

    private func hdr(of display: DisplayInfo) -> Bool? {
        let boost = BrightnessBoostService.shared
        return boost.isEligibleForHDRToggle(display) ? boost.isHDREnabled(for: display) : nil
    }

    /// A display's color as the card shows it (#226): the active reference preset, else the ICC profile.
    private func color(of display: DisplayInfo) -> PresetColor? {
        let presets = DisplayPresetService.shared.presets(for: display.displayID)
        guard presets.isEmpty else {
            let active = DisplayPresetService.shared.activePresetIndex(for: display.displayID)
            return presets.first { $0.index == active }.map { .referencePreset(index: $0.index, name: $0.name) }
        }
        return ColorProfileService.shared.currentProfileURL(for: display.displayID)
            .map { .profile(path: $0.path) }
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
            ) else {
                Self.log.info("display \(displayID): reference preset \(index) \(name, privacy: .public) is gone")
                return
            }
            if service.activePresetIndex(for: displayID) != target {
                service.setActivePreset(index: target, for: displayID)
            }
        case .profile(let path):
            guard ColorProfileService.shared.currentProfileURL(for: displayID)?.path != path else { return }
            guard let profile = ICCProfile(url: URL(fileURLWithPath: path)) else {
                Self.log.info("display \(displayID): color profile \(path, privacy: .public) is gone")
                return
            }
            ColorProfileService.shared.setProfile(profile, for: displayID)
        }
    }

    /// Whether any online display has the HDR row: the save form shows the HDR capture only then.
    var anyHDRDisplay: Bool {
        DisplayManagerAccessor.shared.displays.contains { $0.isOnline && hdr(of: $0) != nil }
    }

    var anyImageAdjustment: Bool {
        DisplayManagerAccessor.shared.displays.contains { $0.isOnline && !imageAdjustment(of: $0).isNeutral }
    }

}

/// A preset apply that was not complete. No `refusals` means the display connections failed, and nothing
/// after them was applied.
struct PresetApplyFailure: Equatable {
    struct Refusal: Equatable {
        let display: String
        let width: Int, height: Int
    }
    let presetID: UUID
    let refusals: [Refusal]

    var panelText: String {
        guard !refusals.isEmpty else { return String(localized: "A display could not be turned on or off. The preset is not applied.") }
        // The size as text: a number in a localized string gets a thousands separator.
        return (refusals.map { String(localized: "\($0.display) did not take \("\($0.width) × \($0.height)").") }
            + [String(localized: "The rest is applied.")]).joined(separator: " ")
    }

    /// crispctl's errors are English.
    var controlText: String {
        guard !refusals.isEmpty else { return "could not apply the preset's display connections" }
        return refusals.map { "\($0.display) did not take \($0.width)x\($0.height)" }.joined(separator: "; ")
            + "; the rest of the preset is applied"
    }
}
