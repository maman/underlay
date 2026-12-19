// Passkeys on a phone (FIDO hybrid) for Linux's browsers. The phone shows
// it is nearby with a BLE advertisement and the rest goes over the
// internet, so Linux needs only to hear that advertisement. While Linux's
// Bluetooth controller scans (the agent's `bluetooth`), the Mac scans and
// forwards the hybrid service data, and nothing else it hears.
import CoreBluetooth

/// Which advertisements go to Linux, and how often: the scan reports every
/// advertisement, and a phone repeats the same one many times a second.
struct HybridAdverts {
    /// FIDO hybrid's assigned UUID and Google's earlier caBLE one.
    static let services = [CBUUID(string: "FFF9"), CBUUID(string: "FDE2")]
    /// What a legacy advertisement leaves room for in the agent's report:
    /// the 20 bytes of a hybrid advertisement.
    static let maxData = 20
    private var sent = [String: (data: Data, at: TimeInterval)]()

    /// `bluetooth-v1` fields for each hybrid advertisement worth sending.
    mutating func fields(from peer: UUID, serviceData: [CBUUID: Data], rssi: Int, at now: TimeInterval) -> [[String]] {
        HybridAdverts.services.compactMap { uuid in
            guard let data = serviceData[uuid], !data.isEmpty, data.count <= HybridAdverts.maxData else { return nil }
            let key = "\(peer.uuidString) \(uuid.uuidString)"
            if let last = sent[key], last.data == data, now - last.at < 1 { return nil }
            sent[key] = (data, now)
            // CoreBluetooth hides the phone's address: the agent makes one
            // from the Mac's name for the phone.
            let address = withUnsafeBytes(of: peer.uuid) { Data($0.prefix(6)) }
            return ["adv", Self.hex(address), uuid.uuidString.lowercased(), Self.hex(data),
                    String(max(-128, min(20, rssi)))]
        }
    }

    mutating func forget() { sent.removeAll() }

    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
}

final class Bluetooth: NSObject, CBCentralManagerDelegate {
    static let shared = Bluetooth()
    static let topic = "bluetooth-v1"

    private let queue = DispatchQueue(label: "underlay.bluetooth")
    /// Created on Linux's first scan, which is when macOS asks for access.
    private var central: CBCentralManager?
    // On `queue`.
    private var scanning = false
    private var adverts = HybridAdverts()
    // On main.
    private var stopping: DispatchWorkItem?

    /// The agent makes its controller once the app says it can scan.
    func ready() {
        Bridge.post(Self.topic, ["on"])
    }

    func end() {
        stopping?.cancel()
        stopping = nil
        queue.async { self.set(false) }
    }

    /// The agent's `scan`, `on` or `off`.
    func linuxSaid(_ f: [String]) {
        guard f.count == 2, f[0] == "scan" else { return }
        stopping?.cancel()
        stopping = nil
        if f[1] == "on" {
            queue.async { self.set(true) }
        } else {
            // BlueZ restarts discovery every ten seconds or so: keep the
            // radio scanning across the gap.
            let stop = DispatchWorkItem { [weak self] in self?.queue.async { self?.set(false) } }
            stopping = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: stop)
        }
    }

    private func set(_ on: Bool) {
        scanning = on
        guard let central else {
            if on { central = CBCentralManager(delegate: self, queue: queue) }
            return
        }
        apply(central)
    }

    private func apply(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { return }
        if scanning, !central.isScanning {
            adverts.forget()
            // Without a service filter: phones put the hybrid UUID only in
            // their service data, which the filter does not match.
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else if !scanning, central.isScanning {
            central.stopScan()
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .unauthorized {
            NSLog("Underlay: Bluetooth access is off; Linux cannot use passkeys on a phone")
        }
        apply(central)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard scanning, let data = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] else { return }
        let messages = adverts.fields(from: peripheral.identifier, serviceData: data, rssi: rssi.intValue,
                                      at: ProcessInfo.processInfo.systemUptime)
        guard !messages.isEmpty else { return }
        DispatchQueue.main.async {
            for fields in messages { Bridge.post(Self.topic, fields) }
        }
    }
}
