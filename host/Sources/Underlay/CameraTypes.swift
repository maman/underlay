// What the camera's parts say to each other. The rules of camera sharing
// are a machine that takes one event at a time and answers with the effects
// to carry out (CameraMachine.swift); it touches neither AVFoundation nor a
// socket, so every rule can be run against a list of events. `Camera`
// (Camera.swift) feeds it on the main queue and carries the effects out
// with the parts that do touch them: the cameras macOS has (CameraDevices),
// the capture session and the frame file (CameraCapture), and the link to
// the guest's agent (CameraLink).
import Foundation

/// One of the Mac's cameras.
struct CameraDevice: Equatable {
    /// AVCaptureDevice's `uniqueID`.
    var id: String
    /// Its `localizedName`, which the guest's device carries.
    var name: String
}

/// Whether macOS lets Underlay use the camera.
enum CameraPermission: Equatable {
    /// Not asked yet: asking shows macOS's question.
    case undetermined
    /// Refused, or restricted: only System Settings changes it.
    case denied
    case granted
}

/// What the app asks of the agent on the bridge.
enum CameraConfig: Equatable {
    case off
    /// Share the Mac camera with this name.
    case on(String)
}

/// A connect attempt and the link it becomes. Each has a number of its
/// own, never used twice in a run of the app, and an event that carries
/// the number of one that was closed or replaced is ignored.
typealias CameraLinkID = UInt64

/// A capture session, by the number the machine gave it with `startCapture`.
/// Each has a number of its own, never used twice in a run of the app and
/// never 0.
typealias CameraCaptureID = UInt64

/// What happened. Every event reaches the machine on the main queue.
enum CameraEvent: Equatable {
    /// underlayd runs, with a camera socket and the frame file.
    case machineStarted
    /// underlayd is gone. Everything of the run before is over.
    case machineExited
    /// The agent connected to underlayd (the bridge's `ready`), at boot or
    /// after it restarted. It knows nothing of the camera yet.
    case agentReady
    /// The agent's answer to a configuration: it takes a link.
    case agentListening
    /// The agent's answer to a configuration: it cannot share, and why.
    case agentUnavailable(String)

    /// The sharing switch of the running machine, at start and at each
    /// change.
    case sharing(Bool)
    /// macOS's answer about the camera, at start and whenever it is read
    /// again.
    case permission(CameraPermission)
    /// The camera to share now, or none: the pinned one while it is there,
    /// else the one macOS prefers. Sent at start and whenever the cameras,
    /// the preferred camera or the pin change, also when the answer is the
    /// same camera as before.
    case camera(CameraDevice?)
    /// The Mac is about to sleep (false) or woke (true).
    case awake(Bool)
    /// The login session went to the background (false), as with fast
    /// user switching, or came back (true).
    case session(Bool)

    /// The agent answered the greeting of this attempt: it is a link now.
    case accepted(CameraLinkID)
    /// The agent asks for a frame on this link.
    case requested(CameraLinkID)
    /// This attempt or link is over, and not by the machine's `close`: it
    /// was refused, failed, or the other end closed it. The last event
    /// that carries its number.
    case ended(CameraLinkID)

    /// The frame the machine asked for with `answer` is in the frame file
    /// and its `written` goes out on this link. The link reports it, in the
    /// order of the wire: it reaches the machine before any `requested`
    /// that the agent sent after it got that answer. It names the capture
    /// session whose picture the frame is, which can be one the machine has
    /// replaced since: a picture that was being written when `startCapture`
    /// came still goes out. Such a frame answers the request, and is no
    /// sign that the new session delivers.
    case written(CameraLinkID, CameraCaptureID)
    /// The capture session could not start, reported an error, or was
    /// interrupted. It delivers nothing more until it is started again.
    /// Only the session of the latest `startCapture` reports it, and none
    /// does after `stopCapture`: a notice from a session that was replaced
    /// or stopped is dropped where it would be handed over, also one that
    /// was already on its way to the main queue.
    case captureFailed

    /// The deadline armed with this number passed.
    case deadline(UInt64)
}

/// What to do. `Camera` carries the effects of one event out in order
/// before it gives the machine the next event.
enum CameraEffect: Equatable {
    /// Send the configuration to the agent on the bridge.
    case send(CameraConfig)
    /// Connect to underlayd's camera socket, check that the peer is this
    /// run's underlayd, and send the greeting. Answered by `accepted` at
    /// most once, then any number of `requested` and `written`, then
    /// `ended` at most once.
    case connect(CameraLinkID)
    /// Close this attempt or link. No event that carries its number
    /// reaches the machine afterwards.
    case close(CameraLinkID)
    /// Start a capture session on this camera, under this number. A
    /// session that runs is replaced by it, and an `answer` not yet given
    /// stays asked for.
    case startCapture(CameraDevice, CameraCaptureID)
    /// End the capture session: the sample it kept is discarded, an
    /// `answer` not yet given is forgotten, and the frame file holds no
    /// picture (its number set to none first, then zeros). Harmless
    /// without a session.
    case stopCapture
    /// The agent waits for a frame on this link: write the newest sample
    /// not sent yet into the frame file, at once if one waits and
    /// otherwise when the next arrives, and send `written` on the link,
    /// which reports `written` with the number of the session that took
    /// the picture.
    case answer(CameraLinkID)
    /// Arm the one deadline, under this number, in place of any armed
    /// before. Answered by `deadline` with the number unless another `arm`
    /// or a `disarm` comes first.
    case arm(seconds: Int, UInt64)
    /// No deadline is armed.
    case disarm
    /// What Settings shows changed.
    case status(CameraStatus)
}

/// Where camera sharing stands, for Settings.
enum CameraStatus: Equatable {
    /// The switch is off for this machine.
    case off
    /// macOS has not allowed the camera: `undetermined` or `denied`.
    case needsPermission(CameraPermission)
    /// The Mac has no camera to share.
    case noCamera
    /// The configuration is `on` and the agent has not answered it yet,
    /// or Linux is still starting.
    case waiting
    /// Linux has the camera under this name, and no Linux app uses it.
    case shared(String)
    /// A Linux app is getting pictures from the camera of this name.
    case streaming(String)
    /// The agent said it cannot share, and why.
    case unavailable(String)
    /// The app gave up, and why. It tries again when something changes.
    case failed(String)
}
