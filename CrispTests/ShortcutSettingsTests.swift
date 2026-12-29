import XCTest

@MainActor
final class ShortcutSettingsTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "com.crisp.tests.shortcuts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func shortcut(keyCode: UInt16 = 4, label: String = "H") throws -> KeyboardShortcut {
        try XCTUnwrap(KeyboardShortcut(keyCode: keyCode, nsModifierFlags: 1 << 20, keyLabel: label))
    }

    /// Shortcuts saved by earlier versions keep loading from their keys.
    func testExistingShortcutKeysRemainCompatible() throws {
        let defaults = try isolatedDefaults()
        let existing = try shortcut()
        let data = try JSONEncoder().encode(existing)
        let keys: [ShortcutSettings.Action: String] = [
            .hidpi: "crisp.hidpiShortcut", .builtinDisplay: "crisp.builtinDisplayShortcut",
            .brightnessUp: "crisp.brightnessUpShortcut", .brightnessDown: "crisp.brightnessDownShortcut",
            .volumeUp: "crisp.volumeUpShortcut", .volumeDown: "crisp.volumeDownShortcut", .mute: "crisp.muteShortcut"
        ]
        for key in keys.values { defaults.set(data, forKey: key) }

        let settings = ShortcutSettings(defaults: defaults)

        for action in keys.keys { XCTAssertEqual(settings[action], existing, "\(action)") }
    }

    /// Static shortcuts only take keys from other static actions, and the removal is saved.
    func testStaticAssignmentClearsOtherStaticActions() throws {
        let defaults = try isolatedDefaults()
        var settings = ShortcutSettings(defaults: defaults)
        let keys = try shortcut()
        let other = try shortcut(keyCode: 18, label: "1")
        settings.assign(keys, to: .mute)
        settings.assign(other, to: .volumeUp)

        settings.assign(try shortcut(label: "И"), to: .builtinDisplay)

        XCTAssertNil(ShortcutSettings(defaults: defaults)[.mute])
        XCTAssertNotNil(ShortcutSettings(defaults: defaults)[.builtinDisplay])
        XCTAssertEqual(ShortcutSettings(defaults: defaults)[.volumeUp], other)
    }
}
