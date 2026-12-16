// Running from the app bundle with no arguments: everything underlayd needs
// is in the bundle, the guest's disk lives in Application Support, and the
// network comes from the bundled gvproxy.
//
//   Contents/Helpers/underlayd, gvproxy
//   Contents/Helpers/underlay             the command for the Mac's terminal
//                                         (crates/underlay-cli)
//   Contents/Frameworks/*.dylib
//   Contents/Resources/vulkan/kosmickrisp_icd.json
//   Contents/Resources/disk.img.lzfse     the image, packed by --pack-image,
//                                         or, in its place,
//   Contents/Resources/builder/           what builds one on first run
//                                         (ImageBuild.swift)
//   Contents/Resources/repo/              our guest packages, shared read-only
//                                         as underlay-repo (dist/repo.py)
//   Contents/Resources/shaders/           Metal shader sources compiled at
//                                         start, so a new install's first
//                                         frames find them cached
//
// The machine's own settings (processors, memory, disk size, shared
// folders) are in its machine.json (Machines.swift), which the settings
// window writes. The disk only ever grows. For development, UNDERLAY_SSH_PORT
// forwards that port on 127.0.0.1 to the guest's SSH.
import Compression
import Foundation

enum Bundled {
    static var contents: URL { Bundle.main.bundleURL.appendingPathComponent("Contents") }

    static var isBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && FileManager.default.isExecutableFile(atPath: underlayd.path)
    }

    static var underlayd: URL { contents.appendingPathComponent("Helpers/underlayd") }
    static var gvproxy: URL { contents.appendingPathComponent("Helpers/gvproxy") }
    // A copied USB command must not work after switching machines.
    private(set) static var usbSocket: URL?
    static weak var usbProcess: Process?
    static var usbHelper: URL { contents.appendingPathComponent("Helpers/underlay-usb") }
    static var command: URL { contents.appendingPathComponent("Helpers/underlay") }
    static var icd: URL { contents.appendingPathComponent("Resources/vulkan/kosmickrisp_icd.json") }
    static var shaderSeeds: URL { contents.appendingPathComponent("Resources/shaders") }

    static var support: URL {
        // For trying a bundle beside an installed one.
        if let dir = ProcessInfo.processInfo.environment["UNDERLAY_SUPPORT"] { return URL(fileURLWithPath: dir) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Underlay")
    }

    static var disk: URL { Machines.current.disk }

    /// The guest's serial console, for when the screen shows nothing useful.
    static var consoleLog: URL {
        if ProcessInfo.processInfo.environment["UNDERLAY_SUPPORT"] != nil {
            return support.appendingPathComponent("Logs/console.log")
        }
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Logs/Underlay/console.log")
    }

    /// What underlayd logged in its last run.
    static var underlaydLog: URL { consoleLog.deletingLastPathComponent().appendingPathComponent("underlayd.log") }

    static var cpus: Int { Machines.current.effectiveCPUs }
    static var memoryMiB: Int { Machines.current.effectiveMemoryMiB }
    static var diskBytes: UInt64 { UInt64(Machines.current.effectiveDiskGB) << 30 }

    /// Publish a disk only after its boot metadata is safely on disk.
    static func prepareDisk(encryption: DiskCreation? = nil, progress: ((Double, String) -> Void)? = nil) throws {
        let fm = FileManager.default
        try prepareKernel()
        if encryption != nil || Machines.current.encryptedVolume != nil {
            guard fm.isReadableFile(atPath: ImageBuild.unlock.path) else {
                throw NSError(domain: "Underlay", code: 6, userInfo: [
                    NSLocalizedDescriptionKey: "The disk unlock image is missing. Reinstall Underlay."
                ])
            }
        }
        try fm.createDirectory(at: disk.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: disk.path) {
            let machine = Machines.current
            let partial = disk.appendingPathExtension("partial")
            try? fm.removeItem(at: partial)
            if fm.fileExists(atPath: packedImage.path) {
                NSLog("Underlay: unpacking the image to %@", disk.path)
                try ImagePack.unpack(packedImage, to: partial) { f in
                    progress?(f, "Unpacking the disk · \(Int(f * 100))%")
                }
            } else if ImageBuild.available {
                NSLog("Underlay: building the system for %@", disk.path)
                try ImageBuild.make(partial, progress: progress)
            } else {
                found = try ImageBuild.make(partial, distro: machine.kind ?? .arch, encryption: encryption, progress: progress)
            }
            _ = try Machines.edit(machine.id) {
                $0.distro = found.distro
                $0.system = found.name
                $0.kernelArguments = found.arguments
                $0.encryptedVolume = encryption?.volume
            }
            try fm.moveItem(at: partial, to: disk)
            if machine.importing != nil { Machines.update { $0.importing = nil } }
        }
        guard let arguments = Machines.current.kernelArguments, !arguments.isEmpty else {
            throw NSError(domain: "Underlay", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "This disk has no direct boot information. Create a new machine or open this disk with the version of Underlay that made it."
            ])
        }
        let size = (try fm.attributesOfItem(atPath: disk.path)[.size] as? NSNumber)?.uint64Value ?? 0
        if size < diskBytes {
            let h = try FileHandle(forWritingTo: disk)
            try h.truncate(atOffset: diskBytes)
            try h.close()
        }
    }

    static func networkPath() throws -> URL {
        sweepStale()
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("underlay-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("net.sock")
    }

    /// The socket stays at the same path across proxy restarts.
    static func startNetwork() throws -> (Process, URL) {
        let sock = try networkPath()
        let dir = sock.deletingLastPathComponent()
        let api = dir.appendingPathComponent("api.sock")
        unlink(api.path)
        unlink(sock.path)
        let p = Process()
        p.executableURL = gvproxy
        let ssh = ProcessInfo.processInfo.environment["UNDERLAY_SSH_PORT"] ?? "-1"
        // Its API socket is for underlayd, which forwards the Mac's
        // localhost to the guest's ports through it.
        p.arguments = ["-listen-vfkit", "unixgram://\(sock.path)", "-ssh-port", ssh,
                       "-listen", "unix://\(api.path)",
                       "-pid-file", dir.appendingPathComponent("gvproxy.pid").path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        func ready() -> Bool {
            FileManager.default.fileExists(atPath: sock.path) && FileManager.default.fileExists(atPath: api.path)
        }
        for _ in 0..<100 where !ready() {
            guard p.isRunning else { break }
            usleep(20_000)
        }
        guard p.isRunning, ready() else {
            if p.isRunning { p.terminate() }
            throw NSError(domain: "Underlay", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "gvproxy did not start"])
        }
        return (p, sock)
    }

    /// Cleans up after app processes that ended without doing so (killed,
    /// or crashed): stops their gvproxy and removes their sockets. underlayd
    /// stops by itself when the app goes away; gvproxy does not.
    static func sweepStale() {
        let tmp = NSTemporaryDirectory()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: tmp) else { return }
        for name in names where name.hasPrefix("underlay-") {
            let rest = name.dropFirst("underlay-".count)
            guard let pid = Int32(rest.prefix { $0.isNumber }), pid != getpid(),
                  kill(pid, 0) != 0, errno == ESRCH else { continue }
            let path = (tmp as NSString).appendingPathComponent(name)
            let pidFile = (path as NSString).appendingPathComponent("gvproxy.pid")
            if let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
               let gv = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), isGvproxy(gv) {
                kill(gv, SIGTERM)
            }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    static let terminal = TerminalCommand(executable: command, link: URL(fileURLWithPath: "/usr/local/bin/underlay"))

    private static func isGvproxy(_ pid: Int32) -> Bool {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
        return (String(cString: buf) as NSString).lastPathComponent == "gvproxy"
    }

    static func underlaydArguments(net: URL, bridge: String? = nil) -> [String] {
        try? FileManager.default.createDirectory(at: consoleLog.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var args = ["--disk", disk.path, bridge == nil ? "--net" : "--bridge-socket", bridge ?? net.path, "--icd", icd.path, "--console", consoleLog.path,
                    "--cpus", String(cpus), "--memory", String(memoryMiB)]
        if FileManager.default.fileExists(atPath: repo.appendingPathComponent("underlay.db").path) {
            args += ["--share-ro", "underlay-repo=\(repo.path)"]
        }
        // The Mac's folders the settings share, for /mnt/mac in the guest.
        args += ["--live-shares"] + Config.shareArguments
        // Beside the network's socket, in the app's own folder: where the
        // `underlay` command finds the machine, and gvproxy's API.
        let dir = net.deletingLastPathComponent()
        args += ["--exec", dir.appendingPathComponent("exec.sock").path]
        let socket = dir.appendingPathComponent("usb-" + UUID().uuidString.prefix(12))
        // Preserve the existing boot path even under a long custom TMPDIR.
        usbProcess = nil
        usbSocket = socket.path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) ? socket : nil
        if let usbSocket { args += ["--usb", usbSocket.path] }
        let camera = dir.appendingPathComponent("cam-" + UUID().uuidString.prefix(12))
        if camera.path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) {
            args += ["--webcam", camera.path]
        }
        if bridge == nil, Config.forwardPorts { args += ["--forward", dir.appendingPathComponent("api.sock").path] }
        if Config.openOnMac {
            args += ["--host-open"]
            if let apps = MacApps.write(to: dir.appendingPathComponent("apps")) { args += ["--mac-apps", apps.path] }
        }
        // Every shader the guest has needed, compiled again at each start.
        args += ["--shader-log", support.appendingPathComponent("shaders").path]
        if FileManager.default.fileExists(atPath: shaderSeeds.path) {
            args += ["--shader-seed", shaderSeeds.path]
        }
        return args
    }
}

/// The image in the bundle: a header (magic, size) and the raw disk as one
/// LZFSE stream. Zeros cost almost nothing in the stream and are skipped
/// when unpacking, so the disk comes out sparse.
enum ImagePack {
    static let magic = Array("ULIMAGE1".utf8)
    static let chunk = 1 << 20

    static func pack(_ src: URL, to dst: URL) throws {
        let input = try FileHandle(forReadingFrom: src)
        let size = try input.seekToEnd()
        try input.seek(toOffset: 0)
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        var header = Data(magic)
        withUnsafeBytes(of: size.littleEndian) { header.append(contentsOf: $0) }
        try out.write(contentsOf: header)
        let filter = try OutputFilter(.compress, using: .lzfse) { data in
            if let data { try out.write(contentsOf: data) }
        }
        while let data = try input.read(upToCount: chunk), !data.isEmpty {
            try filter.write(data)
        }
        try filter.finalize()
        try out.close()
    }

    static func unpack(_ src: URL, to dst: URL, progress: ((Double) -> Void)? = nil) throws {
        let input = try FileHandle(forReadingFrom: src)
        guard let header = try input.read(upToCount: 16), header.count == 16,
              Array(header.prefix(8)) == magic
        else {
            throw NSError(domain: "Underlay", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "\(src.path) is not a packed image"])
        }
        let size = header.suffix(8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        let filter = try InputFilter(.decompress, using: .lzfse) { length in
            try input.read(upToCount: length)
        }
        var offset: UInt64 = 0
        while let data = try filter.readData(ofLength: chunk), !data.isEmpty {
            if data.contains(where: { $0 != 0 }) {
                try out.seek(toOffset: offset)
                try out.write(contentsOf: data)
            }
            offset += UInt64(data.count)
            progress?(size > 0 ? Double(offset) / Double(size) : 1)
        }
        guard offset == size else {
            throw NSError(domain: "Underlay", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "image ended at \(offset) of \(size) bytes"])
        }
        try out.truncate(atOffset: size)
        try out.close()
    }
}
