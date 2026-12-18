import Testing
@testable import Underlay

@Test func shortcutPermissionNameFollowsMacOSVersion() {
    #expect(Permissions.systemSettingsName(on: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)) == "Accessibility")
    #expect(Permissions.systemSettingsName(on: .init(majorVersion: 27, minorVersion: 2, patchVersion: 1)) == "Device Control and Data Access")
    #expect(Permissions.systemSettingsName(on: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0)) == "System & App Protection Override")
}

@Test func fullShortcutAccessIsRequiredFromMacOS27_3() {
    #expect(!Permissions.requiresFullAccess(on: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)))
    #expect(!Permissions.requiresFullAccess(on: .init(majorVersion: 27, minorVersion: 2, patchVersion: 1)))
    #expect(Permissions.requiresFullAccess(on: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0)))
}
