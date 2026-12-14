// The Mac's camera in Linux: the one object that owns camera sharing in the
// app. It feeds the rules (CameraMachine.swift) one event at a time on the
// main queue and carries their effects out with the parts that touch the
// world: the cameras macOS has (CameraDevices), the capture session and the
// frame file (CameraCapture), the link to the guest's agent (CameraLink),
// the bridge, and one timer. It watches sleep, the login session and the
// permission itself, so the rest of the app tells it only that the machine
// started or exited, what the agent said, and what the person chose.
//
// Only the bundled app has a camera: `arguments` is called from Bundled, and
// without a call of `machineStarted` nothing here ever connects or captures.
import AppKit

/// Camera sharing. Every method and property is for the main queue.
final class Camera {
    static let shared = Camera()

    /// The Mac's cameras and the pin, for the selector in Settings. Setting
    /// `devices.pin` is all a selector does: the change comes back here.
    let devices = CameraDevices()

    /// Where sharing stands, for Settings, which reads it once a second
    /// while its window shows.
    private(set) var status = CameraStatus.off

    /// The rules. Fed only by `feed`.
    private var machine = CameraMachine()
    /// Set by `shutdown`: no event is fed and no effect is carried out after it.
    private var shutDown = false
    /// underlayd's pid, from `machineStarted`, which the link checks.
    private var underlaydPID: pid_t = 0
    /// Set when the frame file could not be made, so that it is tried once.
    private var noFrames = false
    /// The frame file and the capture on it, made by the first `arguments`.
    private var frames: CameraFrameFile?
    private var capture: CameraCapture?
    private var socketPath = ""
    /// The one link, open or not yet accepted. The machine never has two.
    private var link: CameraLink?
    /// The one deadline the machine armed.
    private var timer: DispatchWorkItem?
    /// The sleep, session and permission observers, for the life of the app.
    private var observers: [NSObjectProtocol] = []

    private init() {}

    /// The arguments that give underlayd a camera, for a machine about to
    /// start: `--camera` with a socket path and `--camera-share` with the
    /// folder of the frame file, both inside `directory`, the app's own
    /// folder of this run (where `exec.sock` is). The first call makes the
    /// frame file, which then lasts until `shutdown`; later calls, for a
    /// machine started again, return the same arguments. Empty when the
    /// frame file cannot be made: the machine then starts without a camera,
    /// and `machineStarted` must not be called for it.
    func arguments(in directory: URL) -> [String] {
        if frames == nil && !noFrames { makeFrames(in: directory) }
        guard !shutDown, let frames else { return [] }
        return ["--camera", socketPath, "--camera-share", frames.directory.path]
    }

    /// underlayd runs, as this process, started with `arguments`.
    func machineStarted(underlayd: pid_t) {
        underlaydPID = underlayd
        feed(.machineStarted)
    }

    /// underlayd is gone, for whatever reason. Harmless when no machine was
    /// started.
    func machineExited() {
        feed(.machineExited)
    }

    /// The bridge's `ready`: the agent connected, at boot or after it
    /// restarted.
    func agentReady() {
        feed(.agentReady)
    }

    /// The longest reason of `unavailable` the app keeps, in Unicode scalars.
    private static let reasonScalars = 120

    /// The fields of a bridge frame with the topic `Proto.Camera.topic`. The
    /// reason of `unavailable` is the guest's text, so only its first
    /// `reasonScalars` Unicode scalars are kept: the rest is cut.
    func agentSaid(_ fields: [String]) {
        if fields == [Proto.Camera.listening] {
            feed(.agentListening)
        } else if fields.count == 2, fields[0] == Proto.Camera.unavailable {
            feed(.agentUnavailable(String(fields[1].unicodeScalars.prefix(Self.reasonScalars))))
        }
    }

    /// The sharing switch of the running machine: at start, before
    /// `machineStarted`, and at each change.
    func setSharing(_ on: Bool) {
        feed(.sharing(on))
    }

    /// macOS's answer about the camera may have changed: read it again.
    func permissionChanged() {
        feed(.permission(CameraDevices.permission))
    }

    /// The app is about to exit: capture ends, the link closes, and the
    /// frame file is cleared and removed. Nothing here is used afterwards.
    func shutdown() {
        shutDown = true
        timer?.cancel()
        timer = nil
        link?.close()
        link = nil
        capture?.stopAndWait()
        frames?.remove()
    }

    /// Makes the frame file, the capture on it and the observers, and feeds
    /// the machine the login session's state and the permission. Once per run. When the file cannot be made,
    /// it logs that once and no machine can start.
    private func makeFrames(in directory: URL) {
        do {
            let file = try CameraFrameFile(directory: directory.appendingPathComponent("camera", isDirectory: true))
            frames = file
            socketPath = directory.appendingPathComponent("camera.sock").path
            let made = CameraCapture(file: file, device: { id in self.devices.device(id) })
            made.onFailed = { self.feed(.captureFailed) }
            capture = made
        } catch {
            noFrames = true
            NSLog("Underlay: the camera's frame file could not be made, so the Mac camera is not shared: %@",
                  error.localizedDescription)
            return
        }
        devices.onChange = { self.feed(.camera(self.devices.active)) }
        observe()
        // The notices say only when the session changes, so the state it has now is read once.
        feed(.session(Self.sessionOnConsole()))
        feed(.permission(CameraDevices.permission))
        devices.start()
    }

    /// Whether this login session is on the console, read from the window
    /// server. Nil, or no value, counts as on the console: the bundled app runs
    /// in a window server session, and the session notices then govern.
    private static func sessionOnConsole() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return info[kCGSessionOnConsoleKey as String] as? Bool ?? true
    }

    /// The sleep, login session and permission notices, on the main queue.
    private func observe() {
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil,
                                               queue: .main) { _ in self.feed(.awake(false)) })
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                               queue: .main) { _ in self.feed(.awake(true)) })
        observers.append(workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification,
                                               object: nil, queue: .main) { _ in self.feed(.session(false)) })
        observers.append(workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification,
                                               object: nil, queue: .main) { _ in self.feed(.session(true)) })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { _ in
            self.permissionChanged()
        })
    }

    /// Feeds the machine one event and carries out its effects in order. No
    /// effect feeds the machine back on the spot (see `carry`), so the effects
    /// of one event are all carried out before the next event arrives.
    private func feed(_ event: CameraEvent) {
        guard !shutDown else { return }
        for effect in machine.handle(event) { carry(effect) }
    }

    /// Carries out one effect. None of them gives the machine an event on the
    /// spot: the link and the capture report later, on the main queue.
    private func carry(_ effect: CameraEffect) {
        switch effect {
        case .send(let config):
            switch config {
            case .off: Bridge.post(Proto.Camera.topic, [Proto.Camera.off])
            case .on(let name): Bridge.post(Proto.Camera.topic, [Proto.Camera.on, name])
            }
        case .connect(let id):
            link = CameraLink(id: id, path: socketPath, underlayd: underlaydPID,
                              onAccepted: { self.feed(.accepted(id)) },
                              onRequested: { self.feed(.requested(id)) },
                              onWritten: { session in self.feed(.written(id, session)) },
                              onEnded: { self.feed(.ended(id)) })
        case .close(let id):
            guard link?.id == id else { return }
            link?.close()
            link = nil
        case .startCapture(let device, let id):
            capture?.start(device, id: id)
        case .stopCapture:
            capture?.stop()
        case .answer(let id):
            // The answer goes out on the link that asked, even if another link
            // comes later: the capture reports the frame to this object.
            guard let link, link.id == id else { return }
            capture?.answer(id) { sequence, session in link.sendWritten(sequence, capture: session) }
        case .arm(let seconds, let number):
            arm(seconds, number)
        case .disarm:
            timer?.cancel()
            timer = nil
        case .status(let now):
            status = now
        }
    }

    /// Arms the one deadline under `number`, in place of the one armed before.
    private func arm(_ seconds: Int, _ number: UInt64) {
        timer?.cancel()
        let item = DispatchWorkItem { self.feed(.deadline(number)) }
        timer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: item)
    }
}
