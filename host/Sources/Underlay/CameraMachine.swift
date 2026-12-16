// The rules of camera sharing as a machine: one event in, the effects to carry
// out back, in order. It decides when the Mac camera runs and when the link to
// the Linux agent is open. It touches neither AVFoundation nor a socket, so
// `Camera` (Camera.swift) carries the effects out, feeds the events back on the
// main queue, and every rule can be run as a list of events. What each event
// and effect means is in CameraTypes.swift.
//
// The rules are numbered as in the contract, and each is marked where it applies.

struct CameraMachine {
    /// The connect attempt, or the link it became, by its number.
    private enum Link: Equatable {
        case none
        /// Connected and greeted, not yet accepted.
        case attempt(CameraLinkID)
        /// Accepted. `requested` while the agent waits for a frame.
        case up(CameraLinkID, requested: Bool)
    }

    /// The agent's last answer, since the configuration was last sent.
    private enum Answer {
        case none
        case listening
        case unavailable(String)
    }

    /// The capture session of the link. It exists only while the link is up.
    private struct Capture {
        /// The number the machine gave it with `startCapture`.
        let number: CameraCaptureID
        /// It delivered a frame since it was last started.
        var delivered = false
        /// It was started again after a failure and has delivered nothing since.
        var restarted = false
    }

    private var running = false
    private var agentReady = false
    private var sharing = false
    private var permission = CameraPermission.undetermined
    private var camera: CameraDevice?
    private var awake = true
    private var session = true
    /// Why the machine gave up. It stands until something leaves it.
    private var failure: String?
    private var answer = Answer.none
    /// The configuration last sent to the agent in this run.
    private var sent: CameraConfig?
    private var link = Link.none
    private var capture: Capture?
    /// Attempts in a row that ended before `accepted`.
    private var attempts = 0
    /// The number of the armed deadline, if one is armed.
    private var deadline: UInt64?
    private var linkCount: CameraLinkID = 0
    private var captureCount: CameraCaptureID = 0
    private var deadlineCount: UInt64 = 0
    private var lastStatus: CameraStatus?

    /// The configuration the agent should have now.
    private var config: CameraConfig {
        guard running, sharing, permission == .granted, let camera else { return .off }
        return .on(camera.name)
    }

    /// Whether the machine wants a link.
    private var wantsLink: Bool {
        config != .off && agentReady && awake && session && failure == nil
    }

    /// Whether the machine wants a link and has neither a link nor an attempt.
    private var awaitsLink: Bool {
        wantsLink && link == .none
    }

    /// What Settings shows (rule 22).
    private var currentStatus: CameraStatus {
        if !sharing { return .off }
        if permission != .granted { return .needsPermission(permission) }
        guard let camera else { return .noCamera }
        if let failure { return .failed(failure) }
        guard running, agentReady else { return .waiting }
        if case .up = link {
            return capture == nil ? .shared(camera.name) : .streaming(camera.name)
        }
        if case .unavailable(let reason) = answer { return .unavailable(reason) }
        return .waiting
    }

    /// Takes one event and returns the effects to carry out, in the order the
    /// contract gives them.
    mutating func handle(_ event: CameraEvent) -> [CameraEffect] {
        let awaitedBefore = awaitsLink
        var fx: [CameraEffect] = []
        var forceSend = false

        switch event {
        case .machineStarted:
            running = true
            agentReady = false
            leaveFailure()

        case .machineExited:
            running = false
            agentReady = false
            failure = nil
            attempts = 0
            answer = .none
            sent = nil

        case .agentReady:
            // Rule 1: the agent knows nothing, so the attempt, the link, the
            // capture and the deadline go, and the configuration is sent even
            // when it is `off`.
            agentReady = true
            dropLink(&fx)
            endCapture(&fx)
            disarm(&fx)
            attempts = 0
            answer = .none
            forceSend = true

        case .agentListening:
            // Rule 7. The answer is remembered only when it leads to a link.
            if awaitsLink {
                answer = .listening
                linkCount += 1
                link = .attempt(linkCount)
                fx.append(.connect(linkCount))
                arm(&fx, seconds: 5)
            }

        case .agentUnavailable(let reason):
            answer = .unavailable(reason)

        case .sharing(let on):
            sharing = on
            leaveFailure()

        case .permission(let value):
            permission = value

        case .camera(let device):
            // Rule 18: another camera takes over a running capture session.
            let previous = camera
            camera = device
            leaveFailure()
            if capture != nil, let device, device.id != previous?.id, config != .off {
                beginCapture(device, &fx)
                if case .up(_, requested: true) = link { arm(&fx, seconds: 10) }
            }

        case .awake(let on):
            awake = on
            if on { leaveFailure() }

        case .session(let on):
            session = on
            if on { leaveFailure() }

        case .accepted(let n):
            // Rule 9.
            if link == .attempt(n) {
                link = .up(n, requested: false)
                disarm(&fx)
                attempts = 0
            }

        case .requested(let n):
            if link == .up(n, requested: true) {
                // Rule 12: the agent asked again before the frame came. The link
                // ends by the machine's hand, and does not count as an attempt.
                endCapture(&fx)
                dropLink(&fx)
                disarm(&fx)
            } else if link == .up(n, requested: false) {
                // Rule 11.
                if capture == nil, let camera {
                    beginCapture(camera, &fx)
                }
                link = .up(n, requested: true)
                fx.append(.answer(n))
                arm(&fx, seconds: capture?.delivered == true ? 2 : 10)
            }

        case .written(let n, let session):
            // Rule 13. A picture of a session that was replaced settles the
            // request, but says nothing of the session that runs now.
            if link == .up(n, requested: true) {
                link = .up(n, requested: false)
                if capture?.number == session {
                    capture?.delivered = true
                    capture?.restarted = false
                }
                arm(&fx, seconds: 2)
            }

        case .ended(let n):
            if link == .attempt(n) {
                // Rule 10. The other end closed the attempt, so nothing is closed.
                link = .none
                attemptEnded(&fx)
            } else if case .up(let current, requested: _) = link, current == n {
                // Rule 16.
                endCapture(&fx)
                disarm(&fx)
                link = .none
            }

        case .captureFailed:
            // Rule 17. A session that is not running has nothing to fail.
            if let current = capture {
                if current.restarted {
                    endCapture(&fx)
                    dropLink(&fx)
                    disarm(&fx)
                    failure = "the camera stopped working"
                } else {
                    if let camera { beginCapture(camera, restarted: true, &fx) }
                    if case .up(_, requested: true) = link { arm(&fx, seconds: 10) }
                }
            }

        case .deadline(let number):
            // A deadline that fires is no longer armed, so it is cleared here
            // and no `disarm` follows it.
            if number == deadline {
                deadline = nil
                switch link {
                case .none:
                    break
                case .attempt:
                    // Rule 10: the attempt is closed first.
                    dropLink(&fx)
                    attemptEnded(&fx)
                case .up(_, requested: true):
                    // Rule 15.
                    endCapture(&fx)
                    dropLink(&fx)
                    failure = "the camera delivered no picture"
                case .up(_, requested: false):
                    // Rule 14: the link stays.
                    endCapture(&fx)
                }
            }
        }

        // Rule 6: without a wanted link there is no link, no capture and no deadline.
        if !wantsLink {
            dropLink(&fx)
            endCapture(&fx)
            disarm(&fx)
        }
        // Rules 1 to 5: at most one send. It goes out when the configuration
        // differs from the one last sent, when the agent is new, or when the
        // machine came to want a link it does not have. A failure stops only
        // the last of these, through `wantsLink`.
        if running, agentReady, forceSend || config != sent || (awaitsLink && !awaitedBefore) {
            sent = config
            answer = .none
            fx.append(.send(config))
        }
        let now = currentStatus
        if now != lastStatus {
            lastStatus = now
            fx.append(.status(now))
        }
        return fx.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    /// Ends the attempt or the link, if there is one, and closes its number.
    private mutating func dropLink(_ fx: inout [CameraEffect]) {
        switch link {
        case .none:
            return
        case .attempt(let n), .up(let n, requested: _):
            fx.append(.close(n))
        }
        link = .none
    }

    /// Ends the capture session, if there is one.
    private mutating func endCapture(_ fx: inout [CameraEffect]) {
        guard capture != nil else { return }
        capture = nil
        fx.append(.stopCapture)
    }

    /// Starts a capture session on `device` under a number this run has not
    /// used before. A session that runs is replaced.
    private mutating func beginCapture(_ device: CameraDevice, restarted: Bool = false, _ fx: inout [CameraEffect]) {
        captureCount += 1
        capture = Capture(number: captureCount, restarted: restarted)
        fx.append(.startCapture(device, captureCount))
    }

    /// Disarms the deadline, if one is armed.
    private mutating func disarm(_ fx: inout [CameraEffect]) {
        guard deadline != nil else { return }
        deadline = nil
        fx.append(.disarm)
    }

    /// Arms the one deadline, under a new number.
    private mutating func arm(_ fx: inout [CameraEffect], seconds: Int) {
        deadlineCount += 1
        deadline = deadlineCount
        fx.append(.arm(seconds: seconds, deadlineCount))
    }

    /// An attempt ended before `accepted` (rule 10). The second one in a row
    /// fails the machine.
    private mutating func attemptEnded(_ fx: inout [CameraEffect]) {
        attempts += 1
        disarm(&fx)
        if attempts >= 2 { failure = "the machine's camera could not be reached" }
    }

    /// Leaves a failure, with the attempts that led to it (rule 19).
    private mutating func leaveFailure() {
        guard failure != nil else { return }
        failure = nil
        attempts = 0
    }

    /// The place of an effect in the order of one event's effects (rule 23).
    private func rank(_ effect: CameraEffect) -> Int {
        switch effect {
        case .stopCapture: return 0
        case .close: return 1
        case .disarm: return 2
        case .send: return 3
        case .connect: return 4
        case .startCapture: return 5
        case .answer: return 6
        case .arm: return 7
        case .status: return 8
        }
    }
}
