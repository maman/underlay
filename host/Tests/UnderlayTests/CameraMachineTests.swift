import Testing
@testable import Underlay

@Test func daxCameraWaitsForConsentAndDemand() {
    var camera = CameraMachine()
    let device = CameraDevice(id: "built-in", name: "Mac camera")
    _ = camera.handle(.machineStarted)
    _ = camera.handle(.permission(.granted))
    _ = camera.handle(.camera(device))
    #expect(camera.handle(.agentReady).contains(.send(.off)))
    #expect(!camera.handle(.agentListening).contains(.connect(1)))
    #expect(camera.handle(.sharing(true)).contains(.send(.on(device.name))))
    #expect(camera.handle(.agentListening).contains(.connect(1)))
    let accepted = camera.handle(.accepted(1))
    #expect(!accepted.contains(.startCapture(device, 1)))
    let requested = camera.handle(.requested(1))
    #expect(requested.contains(.startCapture(device, 1)))
    #expect(requested.contains(.answer(1)))
    let revoked = camera.handle(.permission(.denied))
    #expect(revoked.contains(.stopCapture))
    #expect(revoked.contains(.close(1)))
    #expect(revoked.contains(.send(.off)))
    #expect(!camera.handle(.requested(1)).contains(.answer(1)))
}

@Test func daxCameraRebootRejectsThePreviousLink() {
    var camera = CameraMachine()
    let device = CameraDevice(id: "built-in", name: "Mac camera")
    let events: [CameraEvent] = [.machineStarted, .permission(.granted), .camera(device),
                                 .sharing(true), .agentReady, .agentListening, .accepted(1), .requested(1)]
    for event in events {
        _ = camera.handle(event)
    }
    #expect(camera.handle(.machineExited).contains(.stopCapture))
    _ = camera.handle(.sharing(false))
    _ = camera.handle(.machineStarted)
    #expect(camera.handle(.agentReady).contains(.send(.off)))
    #expect(!camera.handle(.requested(1)).contains(.answer(1)))
}
