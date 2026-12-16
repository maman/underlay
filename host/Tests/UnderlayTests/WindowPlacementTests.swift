import AppKit
import Testing
@testable import Underlay

@Test func libraryStaysVisibleAcrossSmallAndRemovedDisplays() {
    let area = NSRect(x: -900, y: 33, width: 900, height: 590)
    let offscreen = NSRect(x: 2000, y: -300, width: 1040, height: 680)
    #expect(WindowPlacement.fit(offscreen, in: area) == area)
    let small = NSRect(x: -805, y: 102, width: 420, height: 320)
    #expect(WindowPlacement.fit(small, in: area) == small)
}

@Test func guestPreservesAspectAndToolbarOnAnotherDisplay() throws {
    let area = NSRect(x: 20, y: 23, width: 940, height: 594)
    let old = NSRect(x: -3000, y: 1444, width: 1080, height: 820)
    let restored = try #require(WindowPlacement.guest(old, in: area, aspect: NSSize(width: 16, height: 10), chrome: 44))
    #expect(area.contains(restored))
    #expect(restored.width == 880)
    #expect(restored.height == 594)
    #expect(WindowPlacement.guest(.zero, in: area, aspect: area.size, chrome: 40) == nil)
}
