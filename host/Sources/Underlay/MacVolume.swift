// The Mac's output volume and Linux's, kept equal (the agent's `volume`).
// Whichever the person is at leads: with Linux in front, a change of its
// sink is the Mac's new volume; otherwise a change of the Mac's is sent to
// Linux. Both are the default output, the one Linux's sound plays through.
//
// The level is whole percent and mute, the same on both sides, so what one
// side sets reads back from the other as it was and nothing echoes.
import CoreAudio
import Foundation

final class MacVolume {
    static let shared = MacVolume()

    private struct Level: Equatable {
        var percent: Int
        var muted: Bool
    }

    /// kAudioHardwareServiceDeviceProperty_VirtualMainVolume: the volume the
    /// Mac's own slider shows, which the device's channels may not have.
    private static let virtualMainVolume: AudioObjectPropertySelector = 0x766D_7663  // 'vmvc'

    private func address(_ selector: AudioObjectPropertySelector, output: Bool = true) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: output ? kAudioDevicePropertyScopeOutput : kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    /// Main thread only, as everything below.
    private var device = AudioObjectID(kAudioObjectUnknown)
    /// What the two sides last agreed on: a change that reads as this is
    /// ours coming back, or none.
    private var agreed: Level?

    private init() {
        var changed = address(kAudioHardwarePropertyDefaultOutputDevice, output: false)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &changed, .main) { [weak self] _, _ in
            self?.follow()
            self?.macChanged()
        }
        follow()
    }

    /// Listens to the default output device, whichever it is now. A device
    /// left behind keeps its listener, which only asks the new one.
    private func follow() {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = address(kAudioHardwarePropertyDefaultOutputDevice, output: false)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr,
              id != device else { return }
        device = id
        for selector in [MacVolume.virtualMainVolume, kAudioDevicePropertyMute] {
            var a = address(selector)
            guard AudioObjectHasProperty(id, &a) else { continue }
            AudioObjectAddPropertyListenerBlock(id, &a, .main) { [weak self] _, _ in self?.macChanged() }
        }
    }

    private func read() -> Level? {
        var volume = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var a = address(MacVolume.virtualMainVolume)
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &volume) == noErr else { return nil }
        var mute = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        a = address(kAudioDevicePropertyMute)
        // A device with no mute switch is never muted.
        if AudioObjectHasProperty(device, &a) {
            _ = AudioObjectGetPropertyData(device, &a, 0, nil, &size, &mute)
        }
        return Level(percent: Int((Double(volume) * 100).rounded()), muted: mute != 0)
    }

    private func write(_ level: Level) {
        var a = address(MacVolume.virtualMainVolume)
        var settable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device, &a, &settable) == noErr, settable.boolValue else { return }
        var volume = Float32(level.percent) / 100
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &volume)
        a = address(kAudioDevicePropertyMute)
        if AudioObjectHasProperty(device, &a) {
            var mute = UInt32(level.muted ? 1 : 0)
            AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &mute)
        }
    }

    private func post(_ level: Level) {
        Bridge.post("volume", [String(level.percent), level.muted ? "yes" : "no"])
    }

    /// The Mac's volume moved. Linux follows it unless Linux is the one in
    /// front, whose own volume leads then.
    private func macChanged() {
        guard let now = read(), now != agreed else { return }
        guard !Focus.shared.has() else { return }
        agreed = now
        post(now)
    }

    /// The Mac's volume to Linux, for a Linux that has just started and for
    /// the Mac coming to the front, in case a key moved the Mac's volume
    /// while Linux was.
    func send() {
        guard let now = read() else { return }
        agreed = now
        post(now)
    }

    /// Linux's sink moved. Only the Linux in front leads.
    func linuxSaid(_ f: [String]) {
        guard Focus.shared.has(), f.count >= 2, let percent = Int(f[0]), (0...100).contains(percent) else { return }
        let level = Level(percent: percent, muted: f[1] == "yes")
        agreed = level
        write(level)
    }
}
