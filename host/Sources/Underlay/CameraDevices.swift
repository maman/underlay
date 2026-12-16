// The Mac's cameras, as macOS has them now, and the one to share from them.
// macOS prefers one camera and changes its mind when one is unplugged, the
// lid closes or an iPhone is put on a stand. Underlay shares the one macOS
// prefers unless the person pinned another in Settings, so it follows those
// changes as they happen and tells `Camera` (Camera.swift) when they do. The
// pin belongs to the Mac, not to a machine, so it is kept once for the app.
// Camera use is macOS's permission: this file reads it, asks for it and
// opens the list in System Settings.
import AppKit
import AVFoundation

/// The Mac's cameras. Used on the main queue.
final class CameraDevices: NSObject {
    /// Called on the main queue when the cameras, the preferred camera, the
    /// pin or a camera's suspension changes, also when `active` is still the
    /// same camera. Read `all` and `active` again.
    var onChange: () -> Void = {}

    private static let pinKey = "cameraPin"

    /// Built-in and external cameras, and an iPhone used as a camera. Desk
    /// View is not among them.
    private let session = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
        mediaType: .video, position: .unspecified)
    private var started = false
    private var devicesWatch: NSKeyValueObservation?
    /// One per camera in the list. Rebuilt when the list changes.
    private var suspensionWatches: [NSKeyValueObservation] = []
    /// Whether a call of `onChange` is already on its way to the main queue.
    private var queued = false

    /// The cameras the Mac has now, for a selector.
    var all: [CameraDevice] {
        session.devices.map { CameraDevice(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// The `id` of the camera the person pinned, or nil for Automatic. Pinning
    /// a camera that is there also makes it macOS's preferred camera, which
    /// Apple asks of every app with a camera choice. A pin to a camera that
    /// is away is kept, and used again when the camera comes back.
    var pin: String? {
        get { UserDefaults.standard.string(forKey: Self.pinKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.pinKey)
            if let id = newValue, let camera = device(id) {
                AVCaptureDevice.userPreferredCamera = camera
            }
            changed()
        }
    }

    /// The camera to share now: the pinned one while it is there and not
    /// suspended, otherwise the one macOS prefers if that is not suspended,
    /// otherwise nil. A suspended camera is one the Mac cannot take pictures
    /// from right now, such as a built-in camera under a closed lid.
    var active: CameraDevice? {
        if let id = pin, let camera = device(id), !camera.isSuspended {
            return CameraDevice(id: camera.uniqueID, name: camera.localizedName)
        }
        guard let preferred = AVCaptureDevice.systemPreferredCamera, !preferred.isSuspended else { return nil }
        return CameraDevice(id: preferred.uniqueID, name: preferred.localizedName)
    }

    /// The camera with this `id`, for the capture session: from the list,
    /// or else any camera macOS knows by it, since nothing says the camera
    /// macOS prefers is always of a kind the list asks for.
    func device(_ id: String) -> AVCaptureDevice? {
        session.devices.first { $0.uniqueID == id } ?? AVCaptureDevice(uniqueID: id)
    }

    /// Starts watching what macOS reports, and calls `onChange` once. Call
    /// it once: nothing is watched before.
    func start() {
        started = true
        // The preferred camera is a class property, so it is watched on the
        // class, where Apple's documentation says to key-value observe it.
        (AVCaptureDevice.self as AnyObject).addObserver(self, forKeyPath: "systemPreferredCamera",
                                                        options: [], context: nil)
        devicesWatch = session.observe(\.devices) { [weak self] _, _ in
            DispatchQueue.main.async { self?.listChanged() }
        }
        watchSuspension()
        changed()
    }

    deinit {
        if started { (AVCaptureDevice.self as AnyObject).removeObserver(self, forKeyPath: "systemPreferredCamera") }
    }

    /// The class property changed. KVO calls this on the thread that changed
    /// it, so it hands over to the main queue.
    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        DispatchQueue.main.async { self.changed() }
    }

    /// Main queue: the list of cameras changed, so each camera in it is
    /// watched for suspension again.
    private func listChanged() {
        watchSuspension()
        changed()
    }

    private func watchSuspension() {
        suspensionWatches = session.devices.map { camera in
            camera.observe(\.isSuspended) { [weak self] _, _ in
                DispatchQueue.main.async { self?.changed() }
            }
        }
    }

    /// Main queue. One unplug moves several observers at once, and a new pin
    /// moves the preferred camera too, so the changes that arrive before
    /// `onChange` runs give one call of it.
    private func changed() {
        guard !queued else { return }
        queued = true
        DispatchQueue.main.async {
            self.queued = false
            self.onChange()
        }
    }

    /// macOS's answer about the camera. Restricted counts as denied: the
    /// person cannot allow it either, so asking again would do nothing.
    static var permission: CameraPermission {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: return .undetermined
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    /// Asks macOS for the camera, which shows its question once. `done` runs
    /// on the main queue after the answer.
    static func askPermission(_ done: @escaping () -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { _ in
            DispatchQueue.main.async(execute: done)
        }
    }

    /// Opens System Settings at the list of apps that may use the camera.
    static func openSettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }
}
