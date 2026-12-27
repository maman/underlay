// The Mac trackpad's acceleration at its current Tracking speed, for the
// guest's opt-in KWin pointer shim (guest/underlay-pointer). The curves are
// the trackpad's own `HIDAccelCurves`; the speed is the HID event system's
// `HIDTrackpadAcceleration`. Sent as `pointer-curve-v1`: linear,
// parabolic, cubic and quartic gains, the two tangent speeds, the pointer
// resolution (counts/inch) and report rate (Hz) when the agent is ready,
// and again if it changed when Underlay becomes active. No fields: no
// trackpad curve, and the guest keeps its built-in one.
import Foundation
import IOKit

struct PointerCurve: Equatable {
    var linear = 0.0, parabolic = 0.0, cubic = 0.0, quartic = 0.0
    var tangent = 0.0, root = 0.0
    var resolution = 0.0, rate = 0.0

    var fields: [String] {
        [linear, parabolic, cubic, quartic, tangent, root, resolution, rate].map { String($0) }
    }

    /// IOHIDParametricAcceleration::CreateWithParameters: the last curve at
    /// or below `speed`, interpolated toward the next one. Values are 16.16
    /// fixed point, as the registry holds them.
    static func at(_ speed: Double, curves: [[String: Any]], resolution: Double, rate: Double) -> PointerCurve? {
        let keys = ["HIDAccelGainLinear", "HIDAccelGainParabolic", "HIDAccelGainCubic",
                    "HIDAccelGainQuartic", "HIDAccelTangentSpeedLinear",
                    "HIDAccelTangentSpeedParabolicRoot", "HIDAccelIndex"]
        func row(_ c: [String: Any]) -> [Double] {
            keys.map { key -> Double in ((c[key] as? NSNumber)?.doubleValue ?? 0) / 65536 }
        }
        // IOHIDParametricAcceleration skips a curve with no gain.
        let rows = curves.map(row).filter { $0[0..<4].contains { $0 != 0 } }
        guard speed >= 0, resolution > 0, rate > 0, !rows.isEmpty else { return nil }
        let i = rows.lastIndex { speed >= $0[6] } ?? 0
        var v = rows[i]
        if v[6] < speed, i + 1 < rows.count {
            let next = rows[i + 1]
            let ratio = (speed - v[6]) / (next[6] - v[6])
            v = zip(v, next).map { $0 + ratio * ($1 - $0) }
        }
        return PointerCurve(linear: v[0], parabolic: v[1], cubic: v[2], quartic: v[3],
                            tangent: v[4], root: v[5], resolution: resolution, rate: rate)
    }
}

final class MacPointerCurve {
    static let shared = MacPointerCurve()
    static let topic = "pointer-curve-v1"

    private var sent: [String]?

    /// When the guest's agent is ready.
    func send() {
        sent = nil
        check()
    }

    /// When Underlay becomes active, as after moving the Tracking speed
    /// slider: macOS sends no notice of it. The registry follows the slider
    /// some seconds later (about 6 on a Mac16,8), so look again after that.
    func recheck() {
        check()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.check() }
    }

    private func check() {
        let fields = read()?.fields ?? []
        guard fields != sent else { return }
        sent = fields
        Bridge.post(Self.topic, fields)
    }

    private func read() -> PointerCurve? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleMultitouchDevice"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        // The built-in trackpad first, as macOS ships one curve per model.
        var found: [(builtIn: Bool, properties: [String: Any])] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            var unmanaged: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let p = unmanaged?.takeRetainedValue() as? [String: Any], p["HIDAccelCurves"] != nil {
                found.append(((p["MT Built-In"] as? Bool) == true, p))
            }
            IOObjectRelease(service)
        }
        guard let trackpad = found.first(where: { $0.builtIn }) ?? found.first,
              let curves = trackpad.properties["HIDAccelCurves"] as? [[String: Any]],
              let resolution = (trackpad.properties["HIDPointerResolution"] as? NSNumber)?.doubleValue,
              let rate = (trackpad.properties["HIDPointerReportRate"] as? NSNumber)?.doubleValue else { return nil }
        return PointerCurve.at(trackingSpeed(), curves: curves,
                               resolution: resolution / 65536, rate: rate)
    }

    /// The speed the HID event system applies: it copies its parameters,
    /// HIDTrackpadAcceleration among them, into `HIDEventServiceProperties`
    /// on its services, though not on the multitouch device's branch. The
    /// preference only when no service has it; unset everywhere, 0.6875.
    private func trackingSpeed() -> Double {
        let matching = ["IOPropertyExistsMatch": "HIDEventServiceProperties"] as CFDictionary
        var iterator: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                let p = IORegistryEntryCreateCFProperty(service, "HIDEventServiceProperties" as CFString,
                                                        kCFAllocatorDefault, 0)?.takeRetainedValue()
                if let v = (p as? [String: Any])?["HIDTrackpadAcceleration"] as? NSNumber {
                    return v.doubleValue / 65536
                }
            }
        }
        // The standard search list includes the global domain.
        return UserDefaults.standard.object(forKey: "com.apple.trackpad.scaling") as? Double ?? 0.6875
    }
}
