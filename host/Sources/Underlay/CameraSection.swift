import AVFoundation
import SwiftUI

protocol WebcamRouting: AnyObject {
    func useEndpoint(_ endpoint: WebcamEndpoint?, onProblem: ((String?) -> Void)?)
}

/// Consent gates the shared-memory camera; pixels never use the legacy relay.
final class SharedMemoryCameraRouting: WebcamRouting {
    func useEndpoint(_ endpoint: WebcamEndpoint?, onProblem: ((String?) -> Void)?) {
        Camera.shared.permissionChanged()
        Camera.shared.setSharing(endpoint != nil)
    }
}

/// Sharing is a Mac preference for a particular installation. A live
/// connection is always scoped to one verified helper process.
final class CameraSharing: ObservableObject {
    static let shared = CameraSharing()
    private let webcam: WebcamRouting
    private let defaults: UserDefaults
    private let authorized: () -> Bool
    private var accessTimer: Timer?
    private var endpoint: WebcamEndpoint?
    private(set) var machine: Machine?
    @Published private(set) var enabled = false
    @Published private(set) var problem: String?
    private var request = UUID()

    var sleeping = false { didSet { reconcile() } }
    var sessionActive = true { didSet { reconcile() } }
    var suspended = false { didSet { reconcile() } }

    init(webcam: WebcamRouting = SharedMemoryCameraRouting(), defaults: UserDefaults = .standard,
         authorized: @escaping () -> Bool = { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }) {
        self.webcam = webcam
        self.defaults = defaults
        self.authorized = authorized
    }

    deinit { accessTimer?.invalidate() }

    // IDs can be reused. Include the installation date at machine.json's
    // resolution, and scope the preference to this app's support directory.
    private func key(_ id: String) -> String { "cameraSharing/" + Machines.root.appendingPathComponent(id).path }

    func shares(_ target: Machine) -> Bool {
        defaults.object(forKey: key(target.id)) as? Int == Int(target.created.timeIntervalSince1970)
    }

    func setSharing(_ on: Bool, for target: Machine) {
        if !on { forget(target.id); return }
        guard authorized() else { return }
        objectWillChange.send()
        defaults.set(Int(target.created.timeIntervalSince1970), forKey: key(target.id))
        if machine?.id == target.id { reconcile() }
    }

    func forget(_ id: String) {
        objectWillChange.send()
        defaults.removeObject(forKey: key(id))
        if machine?.id == id { stop() }
    }

    func attach(machine: Machine, endpoint: WebcamEndpoint) {
        detach()
        self.endpoint = endpoint
        self.machine = machine
        reconcile()
    }

    func detach() {
        stop()
        endpoint = nil
        machine = nil
        suspended = false
    }

    private func stop() {
        accessTimer?.invalidate()
        accessTimer = nil
        request = UUID()
        enabled = false
        problem = nil
        webcam.useEndpoint(nil, onProblem: nil)
    }

    // Setup owns permission prompts. Never prompt in the background or
    // reopen the relay after a detected revocation without a new opt-in.
    private func reconcile() {
        guard let machine, let endpoint else { return }
        guard endpoint.process.isRunning else { detach(); return }
        guard shares(machine), sessionActive, !sleeping, !suspended else {
            if enabled { stop() }
            return
        }
        guard authorized() else { forget(machine.id); return }
        guard !enabled else { return }
        enabled = true
        let token = request
        accessTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshAccess()
        }
        webcam.useEndpoint(endpoint) { [weak self] problem in
            guard let self, self.request == token else { return }
            self.problem = problem
        }
    }

    @discardableResult
    func refreshAccess() -> Bool {
        guard enabled else { return false }
        reconcile()
        return enabled
    }
}

struct CameraControl: View {
    let machine: Machine
    let allowed: Bool
    @ObservedObject private var camera = CameraSharing.shared
    @State private var devices = Camera.shared.devices.all
    @State private var pin = Camera.shared.devices.pin
    @State private var status = Camera.shared.status

    var body: some View {
        Toggle(isOn: Binding(
            get: { camera.shares(machine) },
            set: { camera.setSharing($0, for: machine) }
        )) {
            Text("Share the Mac's camera")
            Text(allowed ? "Linux apps can use the camera whenever this machine runs."
                         : "Allow camera access in Permissions.")
        }
        .disabled(!allowed && !camera.shares(machine))
        if camera.machine?.id == machine.id, let problem = camera.problem {
            Text(problem).foregroundStyle(.secondary)
        }
        if camera.shares(machine) {
            Picker("Camera", selection: $pin) {
                Text("Automatic").tag(String?.none)
                ForEach(devices, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                if let pin, !devices.contains(where: { $0.id == pin }) {
                    Text("Pinned camera (not connected)").tag(Optional(pin))
                }
            }
            .onChange(of: pin) { _, value in Camera.shared.devices.pin = value }
            .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
                devices = Camera.shared.devices.all
                pin = Camera.shared.devices.pin
                status = Camera.shared.status
            }
            if camera.machine?.id == machine.id, let note {
                Text(note).foregroundStyle(.secondary)
            }
        }
    }

    private var note: String? {
        switch status {
        case .off, .needsPermission: nil
        case .noCamera: "The Mac has no camera to share."
        case .waiting: "Waiting for Linux."
        case .shared(let name): "Linux has “\(name)”. No Linux app is using it."
        case .streaming(let name): "A Linux app is using “\(name)”."
        case .unavailable(let reason): "Linux cannot share the camera: \(reason)."
        case .failed(let reason): "Sharing stopped: \(reason). Turn it off and on to try again."
        }
    }
}
