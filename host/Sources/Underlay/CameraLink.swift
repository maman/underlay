// The camera link: the app's end of the socket on which the guest's agent
// asks for frames, one byte per frame, and the app answers each with nine
// bytes naming the frame it wrote (Proto.Camera). The pixels do not cross
// it; they are in the frame file. underlayd makes the socket and forwards
// it into the guest, so before the app says anything it checks that the
// process at the other end is underlayd: any program of the same user could
// otherwise stand in at that path and make the app start the camera.
import Darwin
import Foundation

/// One link to the guest's camera agent. Made on the main queue, it connects
/// off that queue and reports on it: `onAccepted` once, `onRequested` for each
/// frame the agent asks for, `onWritten` with the capture session of each
/// answer as it goes out, and `onEnded` at most once, last, unless `close()`
/// came first. The reports come in the order of the wire: the link queues
/// `onWritten` before it writes an answer, so the agent's next request is
/// always queued behind that report.
final class CameraLink {
    let id: CameraLinkID
    private let path: String
    private let underlayd: pid_t
    private let onAccepted: () -> Void
    private let onRequested: () -> Void
    private let onWritten: (CameraCaptureID) -> Void
    private let onEnded: () -> Void

    /// Main queue only. `close()` sets it, and `deliver` checks it when a
    /// callback comes up, so no callback runs after `close()` returns.
    private var closed = false
    /// Guards `fd` and `over`.
    private let lock = NSLock()
    /// The connected socket, or -1 until it is checked, and again once the
    /// reader has closed it. Only the reader closes it, under `lock`, so
    /// nothing writes to or shuts down a number that is already closed.
    private var fd: Int32 = -1
    /// Set by `close()`, by a failed write, and when the reader ends: no
    /// more writes.
    private var over = false

    init(id: CameraLinkID, path: String, underlayd: pid_t, onAccepted: @escaping () -> Void,
         onRequested: @escaping () -> Void, onWritten: @escaping (CameraCaptureID) -> Void,
         onEnded: @escaping () -> Void) {
        self.id = id
        self.path = path
        self.underlayd = underlayd
        self.onAccepted = onAccepted
        self.onRequested = onRequested
        self.onWritten = onWritten
        self.onEnded = onEnded
        Thread.detachNewThread { [self] in run() }
    }

    /// Writes the answer to the frame that wrote `sequence`, a picture of the
    /// capture session `capture`. Any thread. When the link is open, this queues
    /// `onWritten(capture)` on the main queue and then writes the answer, both
    /// under `lock`, so the agent's next request is always queued behind that
    /// report. The session number is not sent on the wire. When the link is over,
    /// it returns false and reports nothing. A write that fails or is short
    /// returns false and ends the link, after the report already queued: the
    /// agent would read half an answer.
    func sendWritten(_ sequence: UInt64, capture: CameraCaptureID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !over, fd >= 0 else { return false }
        deliver { [onWritten] in onWritten(capture) }
        return writeLocked(Proto.Camera.answer(sequence))
    }

    /// Main queue. Ends the link with no callback for it. The socket is shut
    /// down here, so the agent sees the end at once; the reader thread closes
    /// the descriptor when its read returns.
    func close() {
        closed = true
        lock.lock()
        stopLocked()
        lock.unlock()
    }

    /// The reader thread: connect, greet, then read the agent's bytes until
    /// the link ends.
    private func run() {
        let s = openSocket()
        if s >= 0 {
            lock.lock()
            fd = s
            let greeted = writeLocked(Proto.Camera.greeting)
            lock.unlock()
            if greeted { receive(s) }
        }
        finish()
    }

    /// A connected socket whose peer is underlayd, or -1 with the socket
    /// closed. Nothing has been sent on it.
    private func openSocket() -> Int32 {
        var address = sockaddr_un()
        let name = Array(path.utf8)
        guard name.count < MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: name)
            raw[name.count] = 0
        }
        address.sun_family = sa_family_t(AF_UNIX)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var one: Int32 = 1
        // Nonblocking while it connects, so a full backlog is a refusal and
        // not a wait. Blocking again after, for the reads.
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(fd)
            return -1
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(fd)
            return -1
        }
        _ = fcntl(fd, F_SETFL, 0)

        var peer: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0, peer == underlayd else {
            NSLog("Underlay: the camera socket belongs to another process, not underlayd; the camera link is not used")
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    /// Reads the agent's bytes on `s` until the link ends. The first must be
    /// `accepted`, and each later one `frame`.
    private func receive(_ s: Int32) {
        var isAccepted = false
        while true {
            var byte: UInt8 = 0
            guard read(s, &byte, 1) == 1 else { return }
            if isAccepted {
                guard byte == Proto.Camera.frame else { return }
                deliver(onRequested)
            } else {
                guard byte == Proto.Camera.accepted else {
                    NSLog("Underlay: the camera agent did not accept the greeting; the camera link is not used")
                    return
                }
                isAccepted = true
                deliver(onAccepted)
            }
        }
    }

    /// The link is over, by the peer or by a failure. The reader closes the
    /// socket, then reports the end unless `close()` came first.
    private func finish() {
        lock.lock()
        over = true
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        lock.unlock()
        deliver(onEnded)
    }

    /// Writes all of `bytes` without waiting. Under `lock`.
    private func writeLocked(_ bytes: [UInt8]) -> Bool {
        guard !over, fd >= 0 else { return false }
        let n = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        if n == bytes.count { return true }
        stopLocked()
        return false
    }

    /// No more writes, and the socket is shut down both ways, which wakes
    /// the reader so it can close the descriptor. Under `lock`.
    private func stopLocked() {
        over = true
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
    }

    /// Runs a callback on the main queue unless `close()` has run by then.
    private func deliver(_ callback: @escaping () -> Void) {
        DispatchQueue.main.async { [self] in
            if !closed { callback() }
        }
    }
}
