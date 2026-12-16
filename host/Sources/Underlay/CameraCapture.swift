// The Mac's camera as frames for the guest. The guest's agent asks for a
// frame, the app writes the newest picture the camera gave it into the frame
// file (I420 at offset 0, the sequence number right after it), and the caller
// is told the number to send the agent. Pixels never cross the link: the guest
// maps the file read-only through a shared folder, and the agent checks the
// number before and after its copy, so a frame that changed under it is
// dropped.
//
// Pictures are taken, packed and written on one serial queue, so two writers
// never touch the file at once. Sessions are configured, started and stopped
// on a second serial queue, because startRunning and stopRunning block; the
// main queue only says which session is wanted and gets the answers back.
import AVFoundation
import CMach
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import VideoToolbox

/// The frame file: one 2 MiB file in its own directory, mapped shared and
/// writable here and read-only by the guest. It is made once per run of the
/// machine and never replaced, because the guest keeps the mapping it made.
final class CameraFrameFile {
    let directory: URL
    private let path: String
    private let base: UnsafeMutableRawPointer

    /// The frame's bytes, the first `Proto.Camera.frameLength` of the file.
    var frame: UnsafeMutableRawPointer { base }

    init(directory: URL) throws {
        self.directory = directory
        path = directory.appendingPathComponent(Proto.Camera.fileName).path
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        defer { close(fd) }
        // The mode and size are set on the descriptor, not left to the umask or to a file that was already there.
        guard fchmod(fd, 0o600) == 0, ftruncate(fd, off_t(Proto.Camera.fileLength)) == 0 else { throw Self.posixError() }
        guard let base = mmap(nil, Proto.Camera.fileLength, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              base != MAP_FAILED else { throw Self.posixError() }
        self.base = base
    }

    /// Leaves no picture: the number is set to none first, then the frame's
    /// bytes are zeroed, with a full memory barrier between the two.
    func clear() {
        underlay_clear_sequence(base + Proto.Camera.sequenceOffset)
        memset(base, 0, Proto.Camera.frameLength)
    }

    /// Makes the frame in the file the one numbered `sequence`. Its bytes
    /// must be written first.
    func publish(_ sequence: UInt64) {
        underlay_publish_sequence(base + Proto.Camera.sequenceOffset, sequence)
    }

    /// Unmaps and deletes the file, and its directory if nothing else is in
    /// it. Nothing may write the frame afterwards.
    func remove() {
        munmap(base, Proto.Camera.fileLength)
        unlink(path)
        rmdir(directory.path)
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// Holds a camera to 30 pictures a second. A picture is kept when its time
/// has reached the next due time less a tolerance of 1/160 s (6.25 ms), so a
/// picture that comes early with a camera's jitter is not skipped; the
/// tolerance is below the 8.33 ms spacing of a 120 a second camera's pictures.
/// The first kept picture is the anchor, and the due time is the anchor's
/// time plus n/30 s, where n counts the kept pictures since, computed exactly
/// with CMTime, so rounding never builds up. A picture more than 1/30 s after
/// the due time starts a new schedule at that picture, and so does a time
/// before the anchor (a clock that went back). It runs for every session, also
/// one whose camera was set to 30 a second (`limitRate`): that setting has not
/// run on a real camera, so this limiter is what guarantees the 30.
struct CameraLimiter {
    static let rate: Int32 = 30
    static let tolerance = CMTime(value: 1, timescale: 160)
    private var anchor: CMTime?
    /// The number of intervals from the anchor to the next due time.
    private var steps: Int64 = 0

    mutating func keep(_ time: CMTime) -> Bool {
        guard let anchor else {
            start(at: time)
            return true
        }
        let due = CMTimeAdd(anchor, CMTimeMake(value: steps, timescale: Self.rate))
        let limit = CMTimeAdd(anchor, CMTimeMake(value: steps + 1, timescale: Self.rate))
        if CMTimeCompare(time, anchor) < 0 || CMTimeCompare(time, limit) > 0 {
            start(at: time)
            return true
        }
        guard CMTimeCompare(time, CMTimeSubtract(due, Self.tolerance)) >= 0 else { return false }
        steps += 1
        return true
    }

    private mutating func start(at time: CMTime) {
        anchor = time
        steps = 1
    }
}

/// What packing one picture cost, in seconds: the transfer's thread CPU time
/// and elapsed time, and the luma copy and chroma split's thread CPU time.
struct PackCost {
    var transferCPU = 0.0
    var transferWall = 0.0
    var splitCPU = 0.0
}

/// Packs camera pictures into the frame's I420 bytes. VideoToolbox scales and
/// letterboxes a picture into one 1280x720 full-range NV12 buffer with BT.601
/// colours. Then one pass copies its luma rows and splits its interleaved
/// chroma into the U and V planes, straight into the frame file. Frame queue
/// only.
final class CameraPacker {
    private let transfer: VTPixelTransferSession
    private let scratch: CVPixelBuffer

    init?() {
        var transfer: VTPixelTransferSession?
        var scratch: CVPixelBuffer?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr,
              let transfer,
              VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode,
                                   value: kVTScalingMode_Letterbox) == noErr,
              VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                                   value: kCVImageBufferYCbCrMatrix_ITU_R_601_4) == noErr,
              CVPixelBufferCreate(nil, Proto.Camera.width, Proto.Camera.height,
                                  kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &scratch) == kCVReturnSuccess,
              let scratch else { return nil }
        self.transfer = transfer
        self.scratch = scratch
    }

    /// Packs `pixels` into the frame of `file` and reports what it cost, when
    /// `measure` is set. Nil if VideoToolbox or the buffer's lock refuses.
    func pack(_ pixels: CVPixelBuffer, into file: CameraFrameFile, measure: Bool) -> PackCost? {
        var cost = PackCost()
        let wall = measure ? DispatchTime.now().uptimeNanoseconds : 0
        let cpu = measure ? threadCPU() : 0
        guard VTPixelTransferSessionTransferImage(transfer, from: pixels, to: scratch) == noErr else { return nil }
        if measure {
            cost.transferCPU = threadCPU() - cpu
            cost.transferWall = Double(DispatchTime.now().uptimeNanoseconds - wall) / 1e9
        }

        let split = measure ? threadCPU() : 0
        guard CVPixelBufferLockBaseAddress(scratch, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(scratch, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(scratch, 0)?.assumingMemoryBound(to: UInt8.self),
              let cbcr = CVPixelBufferGetBaseAddressOfPlane(scratch, 1)?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        let width = Proto.Camera.width
        let height = Proto.Camera.height
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(scratch, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(scratch, 1)
        let frame = file.frame.assumingMemoryBound(to: UInt8.self)
        let u = frame + width * height
        let v = u + (width / 2) * (height / 2)
        for row in 0..<height {
            (frame + row * width).update(from: y + row * lumaStride, count: width)
        }
        for row in 0..<(height / 2) {
            let interleaved = cbcr + row * chromaStride
            let uRow = u + row * (width / 2)
            let vRow = v + row * (width / 2)
            for x in 0..<(width / 2) {
                uRow[x] = interleaved[2 * x]
                vRow[x] = interleaved[2 * x + 1]
            }
        }
        if measure { cost.splitCPU = threadCPU() - split }
        return cost
    }
}

/// The calling thread's CPU time, in seconds.
private func threadCPU() -> Double {
    var time = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
    return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
}

/// A four-character code, as Apple names pixel formats (such as "420f").
private func fourCC(_ code: OSType) -> String {
    String(bytes: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, encoding: .ascii) ?? "\(code)"
}

/// Count, total and worst of a time per picture, in seconds.
private struct Timing {
    private var count = 0
    private var total = 0.0
    private var worst = 0.0

    mutating func add(_ seconds: Double) {
        count += 1
        total += seconds
        worst = max(worst, seconds)
    }

    var text: String {
        count == 0 ? "none" : String(format: "mean %.2f ms, worst %.2f ms", total / Double(count) * 1000, worst * 1000)
    }
}

/// What one session did, counted only with UNDERLAY_CAMERA_LOG=1 and logged
/// when the session ends. Every count, gap and time covers one window: from the
/// first successful send to the last. Counts start from zero at the first send
/// and are copied at each successful send, and the log reports the last copy.
/// So, exactly:
/// - At the first send, pictures that arrived before it are not counted. The
///   picture sent first arrived before the window opened, so it is sent but
///   not delivered in the window. The first kept gap starts at the first kept
///   picture after that send.
/// - At the last send, pictures that arrive after it are not counted.
/// A dropped picture the output marks as a discontinuity is one after which an
/// unknown number of pictures were lost.
private struct Tally {
    var delivered = 0
    var reported = 0
    var discontinuities = 0
    var limited = 0
    var sent = 0
    private var lastKept: CMTime?
    private var keptGap = 0.0
    private var firstSend: UInt64?
    private var lastSend: UInt64?
    private var sendGap: UInt64 = 0
    private var transferCPU = Timing()
    private var splitCPU = Timing()
    private var transferWall = Timing()

    mutating func dropped(discontinuity: Bool) {
        reported += 1
        if discontinuity { discontinuities += 1 }
    }

    mutating func keep(_ time: CMTime) {
        if let lastKept { keptGap = max(keptGap, CMTimeGetSeconds(CMTimeSubtract(time, lastKept))) }
        lastKept = time
    }

    mutating func sent(_ cost: PackCost) {
        let now = DispatchTime.now().uptimeNanoseconds
        if let lastSend { sendGap = max(sendGap, now - lastSend) }
        firstSend = firstSend ?? now
        lastSend = now
        sent += 1
        transferCPU.add(cost.transferCPU)
        splitCPU.add(cost.splitCPU)
        transferWall.add(cost.transferWall)
    }

    func summary(_ session: CameraCaptureID, format: String, pixels: String) -> String {
        let span = firstSend.flatMap { first in lastSend.map { Double($0 - first) / 1e9 } } ?? 0
        return "Underlay: camera session \(session) ended. Format \(format); pixels \(pixels). "
            + "Counts cover the first to the last successful send. "
            + "Delivered \(delivered); reported dropped \(reported), \(discontinuities) of them discontinuities; "
            + "limited \(limited); sent \(sent). "
            + String(format: "Longest gap: kept pictures %.1f ms, sends %.1f ms. ", keptGap * 1000, Double(sendGap) / 1e6)
            + String(format: "First to last send %.2f s. ", span)
            + "Per frame: transfer CPU \(transferCPU.text), split CPU \(splitCPU.text), transfer elapsed \(transferWall.text)."
    }
}

/// One capture session, as the session queue keeps it. The output holds its
/// delegate weakly, so the session keeps the feed.
private struct Session {
    let capture: AVCaptureSession
    let output: AVCaptureVideoDataOutput
    let feed: SampleFeed
    let observers: [NSObjectProtocol]
}

/// AVFoundation's callbacks for one session. They run on the frame queue and
/// name the session they come from, so the frame queue ignores a session that
/// was stopped or replaced.
private final class SampleFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let number: CameraCaptureID
    weak var capture: CameraCapture?

    init(number: CameraCaptureID, capture: CameraCapture) {
        self.number = number
        self.capture = capture
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        capture?.sampleArrived(sampleBuffer, from: number)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        capture?.sampleDropped(sampleBuffer, from: number)
    }
}

/// Takes pictures from one camera at a time and writes the ones the agent asks
/// for into the frame file. Call the methods on the main queue.
final class CameraCapture {
    /// UNDERLAY_CAMERA_LOG=1 counts each session and logs the counts when it
    /// ends. Nothing is counted otherwise.
    private static let logging = ProcessInfo.processInfo.environment["UNDERLAY_CAMERA_LOG"] == "1"
    private static let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

    /// The session of the latest `start` failed, or could not start. It is over
    /// until the next start; an answer asked for stays asked for. Only that
    /// session reports this, and none does after `stop`.
    var onFailed: () -> Void = {}

    private let file: CameraFrameFile
    private let findDevice: (String) -> AVCaptureDevice?
    private let packer: CameraPacker?

    // Main queue.
    /// The session that is meant to run, 0 once it failed or was stopped. The
    /// machine never numbers a session 0, so 0 means no session.
    private var alive: CameraCaptureID = 0

    // Session queue. Only this queue reads or writes `running`.
    private let sessionQueue = DispatchQueue(label: "underlay.camera.session", qos: .userInitiated)
    private var running: Session?

    // Frame queue. Only this queue reads or writes what follows.
    private let queue = DispatchQueue(label: "underlay.camera.frames", qos: .userInitiated)
    /// The session whose pictures are taken; 0 for none.
    private var live: CameraCaptureID = 0
    /// What the session counts, when logging; nil otherwise.
    private var tally: Tally?
    /// The counts at the last successful send: what the log reports.
    private var window: Tally?
    /// The session's format and the pixel format of its pictures, for the log.
    private var loggedFormat = "none"
    private var loggedPixels = "none"
    private var limiter = CameraLimiter()
    /// The newest picture kept and not sent yet, with the session it was kept in.
    private var held: (picture: CMSampleBuffer, session: CameraCaptureID)?
    /// The agent waiting for a frame, and how to answer it.
    private var waiting: (link: CameraLinkID, send: (UInt64, CameraCaptureID) -> Bool)?
    private var lastLink: CameraLinkID?
    private var sequence: UInt64 = 0

    init(file: CameraFrameFile, device: @escaping (String) -> AVCaptureDevice?) {
        self.file = file
        findDevice = device
        packer = CameraPacker()
    }

    /// Starts session `id` on `camera`, replacing the one that runs. The machine
    /// numbers its sessions: `id` is never 0 and never used again, and every
    /// frame sent carries the number of the session that took its picture. The
    /// camera is looked up here, on the main queue. The frame queue ends the old
    /// session (its picture is forgotten and the file cleared) and takes the new
    /// one's pictures as they come. An answer not yet given stays asked for.
    func start(_ camera: CameraDevice, id: CameraCaptureID) {
        alive = id
        let device = findDevice(camera.id)
        queue.async {
            self.end()
            self.begin(id)
        }
        sessionQueue.async {
            self.release()
            guard let device, let made = self.makeSession(id, device) else {
                DispatchQueue.main.async { self.failed(id) }
                return
            }
            self.running = made
            made.capture.startRunning()
            if !made.capture.isRunning {
                DispatchQueue.main.async { self.failed(id) }
                return
            }
            if Self.logging {
                let format = self.describe(device)
                self.queue.async { self.describeFormat(id, format) }
            }
        }
    }

    /// Ends the session, discards the picture it kept, forgets an answer not
    /// yet given, and leaves the frame file with no picture. Harmless without
    /// a session. The frame queue's part runs before any later start or answer
    /// from the main queue; `stopAndWait` returns once it has run.
    func stop() {
        alive = 0
        sessionQueue.async { self.release() }
        queue.async {
            self.waiting = nil
            self.end()
        }
    }

    /// `stop`, and returns once the frame queue has cleared the frame file, so
    /// the file can then be removed. Main queue.
    func stopAndWait() {
        stop()
        queue.sync {}
    }

    /// The agent on `link` waits for a frame. The newest picture not sent yet
    /// is written into the frame file and its number is passed to `send`, at
    /// once if one is held and otherwise when the next arrives. `send` also gets
    /// the session the picture was kept in, which is the session that took it
    /// even if the main queue has started another since. `send` runs on the
    /// frame queue, puts the answer on the link, and returns false when the link
    /// is gone. The link reports the frame as written, not this class.
    func answer(_ link: CameraLinkID, send: @escaping (UInt64, CameraCaptureID) -> Bool) {
        queue.async {
            if link != self.lastLink {
                self.lastLink = link
                self.sequence = 0
            }
            self.waiting = (link: link, send: send)
            self.serve()
        }
    }

    /// Session queue: the session that runs, if any, stops, its notices and
    /// callbacks end, and it is forgotten.
    private func release() {
        guard let old = running else { return }
        running = nil
        old.observers.forEach { NotificationCenter.default.removeObserver($0) }
        old.output.setSampleBufferDelegate(nil, queue: nil)
        old.capture.stopRunning()
    }

    /// Session `number` failed. It ends and the caller is told once, unless it
    /// was stopped or replaced first. Its observers stay registered until
    /// `start` or `stop` removes them; a later notice from it is ignored.
    /// Main queue.
    private func failed(_ number: CameraCaptureID) {
        guard alive == number else { return }
        alive = 0
        NSLog("Underlay: the camera session failed")
        sessionQueue.async { self.running?.capture.stopRunning() }
        queue.async { self.end() }
        onFailed()
    }

    /// The session for `device`, configured and not started, with its
    /// observers. Nil when the device, its input or its output is refused.
    /// Session queue.
    private func makeSession(_ number: CameraCaptureID, _ device: AVCaptureDevice) -> Session? {
        guard packer != nil, let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        let capture = AVCaptureSession()
        guard capture.canAddInput(input) else { return nil }
        capture.addInput(input)
        // The preset comes before the rate, because choosing a preset resets it.
        if capture.canSetSessionPreset(.hd1280x720) { capture.sessionPreset = .hd1280x720 }
        let output = AVCaptureVideoDataOutput()
        guard capture.canAddOutput(output) else { return nil }
        capture.addOutput(output)
        if output.availableVideoPixelFormatTypes.contains(Self.nv12) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Self.nv12]
        }
        output.alwaysDiscardsLateVideoFrames = true
        limitRate(device)
        let feed = SampleFeed(number: number, capture: self)
        output.setSampleBufferDelegate(feed, queue: queue)
        return Session(capture: capture, output: output, feed: feed, observers: observe(number, capture))
    }

    /// Sets the camera to 30 pictures a second, when its active format admits
    /// that. Session queue.
    private func limitRate(_ device: AVCaptureDevice) {
        let thirtieth = CMTime(value: 1, timescale: 30)
        do {
            try device.lockForConfiguration()
        } catch {
            NSLog("Underlay: the camera's frame rate is not set: %@", error.localizedDescription)
            return
        }
        defer { device.unlockForConfiguration() }
        // The format is tested under the lock, so another app cannot change it between this test and the
        // assignment, which raises an exception.
        guard device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            CMTimeCompare($0.minFrameDuration, thirtieth) <= 0 && CMTimeCompare(thirtieth, $0.maxFrameDuration) <= 0
        }) else { return }
        // Setting the rate throws while the camera sets its own, which another app may have left on.
        if device.isAutoVideoFrameRateEnabled { device.isAutoVideoFrameRateEnabled = false }
        device.activeVideoMinFrameDuration = thirtieth
    }

    /// The session's notices, on the main queue. A runtime error or an
    /// interruption fails the session that runs, and the caller hears of it
    /// once (see `failed`).
    private func observe(_ number: CameraCaptureID, _ capture: AVCaptureSession) -> [NSObjectProtocol] {
        let center = NotificationCenter.default
        let failure: (Notification) -> Void = { [weak self] _ in
            self?.failed(number)
        }
        return [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: capture, queue: .main,
                               using: failure),
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: capture, queue: .main,
                               using: failure),
        ]
    }

    /// A description of the device's active format, for the log.
    private func describe(_ device: AVCaptureDevice) -> String {
        let format = device.activeFormat
        let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let rates = format.videoSupportedFrameRateRanges
            .map { "\($0.minFrameRate)-\($0.maxFrameRate)" }.joined(separator: ",")
        return "\(size.width)x\(size.height) \(fourCC(CMFormatDescriptionGetMediaSubType(format.formatDescription))) "
            + "at \(rates) fps"
    }

    // MARK: Frame queue

    /// A picture AVFoundation delivered in session `number`. Frame queue.
    fileprivate func sampleArrived(_ buffer: CMSampleBuffer, from number: CameraCaptureID) {
        guard number == live else { return }
        tally?.delivered += 1
        let time = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard limiter.keep(time) else {
            tally?.limited += 1
            return
        }
        tally?.keep(time)
        if tally != nil, loggedPixels == "none", let image = CMSampleBufferGetImageBuffer(buffer) {
            loggedPixels = fourCC(CVPixelBufferGetPixelFormatType(image))
        }
        held = (buffer, number)
        serve()
    }

    /// A picture AVFoundation reported dropped in session `number`. Frame queue.
    fileprivate func sampleDropped(_ buffer: CMSampleBuffer, from number: CameraCaptureID) {
        guard number == live else { return }
        tally?.dropped(discontinuity: Self.isDiscontinuity(buffer))
    }

    /// Whether AVFoundation marked a dropped picture as a discontinuity, after
    /// which an unknown number of pictures were lost (CMSampleBuffer.h).
    private static func isDiscontinuity(_ buffer: CMSampleBuffer) -> Bool {
        let reason = CMGetAttachment(buffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil)
        return reason as? String == kCMSampleBufferDroppedFrameReason_Discontinuity as String
    }

    /// If the agent waits and a picture is held, packs the picture into the
    /// frame file, publishes its number and sends it. Frame queue.
    private func serve() {
        guard let packer, let answer = waiting, let held,
              let pixels = CMSampleBufferGetImageBuffer(held.picture) else { return }
        self.held = nil
        guard let cost = packer.pack(pixels, into: file, measure: tally != nil) else {
            NSLog("Underlay: a camera picture could not be packed")
            return
        }
        waiting = nil
        sequence += 1
        file.publish(sequence)
        guard answer.send(sequence, held.session) else { return }
        // The first successful send opens the window: its counts start from zero.
        if tally?.sent == 0 { tally = Tally() }
        tally?.sent(cost)
        window = tally
    }

    /// Session `number` takes pictures from now on. Frame queue.
    private func begin(_ number: CameraCaptureID) {
        live = number
        limiter = CameraLimiter()
        held = nil
        tally = Self.logging ? Tally() : nil
        window = nil
        loggedFormat = "none"
        loggedPixels = "none"
    }

    /// The format the session queue found for session `number`, for the log.
    /// Frame queue; ignored unless that session takes pictures.
    private func describeFormat(_ number: CameraCaptureID, _ format: String) {
        guard number == live else { return }
        loggedFormat = format
    }

    /// No session takes pictures now: the log line goes, the held picture is
    /// forgotten and the frame file is cleared. Frame queue.
    private func end() {
        if live != 0, tally != nil {
            if let window {
                NSLog("%@", window.summary(live, format: loggedFormat, pixels: loggedPixels))
            } else {
                NSLog("Underlay: camera session %llu ended. No frame was sent.", live)
            }
        }
        live = 0
        tally = nil
        window = nil
        held = nil
        file.clear()
    }
}
