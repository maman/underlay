import Foundation
import Testing
@testable import Underlay

@Test func screenTimeLockoutNotificationMatchesThisProcess() {
    let pid = getpid()
    let name = ScreenTimeLockout.notificationName
    func note(_ info: [String: Any]?) -> Notification {
        Notification(name: name, object: nil, userInfo: info)
    }
    let on: [String: Any] = [ScreenTimeLockout.pidKey: NSNumber(value: pid),
                             ScreenTimeLockout.stateKey: NSNumber(value: true)]
    let off: [String: Any] = [ScreenTimeLockout.pidKey: NSNumber(value: pid),
                              ScreenTimeLockout.stateKey: NSNumber(value: false)]
    #expect(ScreenTimeLockout.state(in: note(on), pid: pid) == true)
    #expect(ScreenTimeLockout.state(in: note(off), pid: pid) == false)
    #expect(ScreenTimeLockout.state(in: note(on), pid: pid + 1) == nil)
    #expect(ScreenTimeLockout.state(in: note(nil), pid: pid) == nil)
    #expect(ScreenTimeLockout.state(in: note([ScreenTimeLockout.pidKey: NSNumber(value: pid)]), pid: pid) == nil)
}
