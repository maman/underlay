// Running from the app bundle with no arguments: everything underlayd needs
// is in the bundle, the guest's disk lives in Application Support, and the
// network comes from the bundled gvproxy.
//
//   Contents/Helpers/underlayd, gvproxy
//   Contents/Helpers/underlay-netd        an opt-in vmnet bridge to the LAN
//   Contents/Helpers/underlay             the command for the Mac's terminal
//                                         (crates/underlay-cli)
//   Contents/Frameworks/*.dylib
//   Contents/Resources/vulkan/kosmickrisp_icd.json
//   Contents/Resources/builder/           kernel, installer and Fedora key
//   Contents/Resources/kit/               shared guest tools and kernel modules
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
import Hypervisor

enum Bundled {
    static var contents: URL { Bundle.main.bundleURL.appendingPathComponent("Contents") }

    static var isBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && FileManager.default.isExecutableFile(atPath: underlayd.path)
    }

    static var underlayd: URL { contents.appendingPathComponent("Helpers/underlayd") }
    private(set) static var usbSocket: URL?
    static weak var usbProcess: Process?
    static var usbHelper: URL { contents.appendingPathComponent("Helpers/underlay-usb") }
    static var gvproxy: URL { contents.appendingPathComponent("Helpers/gvproxy") }
    static var bridgeHelper: URL { contents.appendingPathComponent("Helpers/underlay-netd") }
    static var command: URL { contents.appendingPathComponent("Helpers/underlay") }
    static var icd: URL { contents.appendingPathComponent("Resources/vulkan/kosmickrisp_icd.json") }
    static var kit: URL { contents.appendingPathComponent("Resources/kit") }
    static var shaderSeeds: URL { contents.appendingPathComponent("Resources/shaders") }
    static var packedKernel: URL { contents.appendingPathComponent("Resources/builder/Image.lzfse") }

    /// The app's kernel, unpacked: shared by every machine.
    static var kernel: URL { support.appendingPathComponent("kernel/Image") }

    /// Unpacks the bundle's kernel beside the machines, once for each
    /// kernel a bundle has brought.
    static func prepareKernel() throws {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: packedKernel.path)
        let mark = "\(attributes[.size] ?? 0) \((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        let stamp = kernel.appendingPathExtension("from")
        if fm.fileExists(atPath: kernel.path), (try? String(contentsOf: stamp, encoding: .utf8)) == mark { return }
        try fm.createDirectory(at: kernel.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = kernel.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)
        try ImagePack.unpack(packedKernel, to: partial)
        try? fm.removeItem(at: kernel)
        try fm.moveItem(at: partial, to: kernel)
        try mark.write(to: stamp, atomically: true, encoding: .utf8)
    }

    static var support: URL {
        // For trying a bundle beside an installed one.
        if let dir = ProcessInfo.processInfo.environment["UNDERLAY_SUPPORT"] { return URL(fileURLWithPath: dir) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Underlay")
    }

    static var disk: URL { Machines.current.disk }

    /// The guest's serial console, for when the screen shows nothing useful.
    static var consoleLog: URL {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Logs/Underlay/console.log")
    }

    /// What underlayd logged in its last run.
    static var underlaydLog: URL { consoleLog.deletingLastPathComponent().appendingPathComponent("underlayd.log") }

    static var cpus: Int {
        let n = Machines.current.cpus
        // Leave two cores to macOS and the app.
        return n > 0 ? n : max(2, ProcessInfo.processInfo.activeProcessorCount - 2)
    }

    static var memoryMiB: Int {
        let n = Machines.current.memoryMiB
        return n > 0 ? n : Int(ProcessInfo.processInfo.physicalMemory / 2 / (1 << 20))
    }

    /// Whether this Mac's processor lets a guest run virtual machines of
    /// its own: an M3 or later.
    static let nestedSupported: Bool = {
        var supported = false
        return hv_vm_config_get_el2_supported(&supported) == HV_SUCCESS && supported
    }()

    static var diskBytes: UInt64 {
        let n = Machines.current.diskGiB
        return UInt64(n > 0 ? n : 128) << 30
    }

    /// Makes the disk on first run from the Fedora cloud image built by the
    /// bundle's builder, keeping the root arguments in machine.json, and
    /// grows it to its set size; the guest grows its root filesystem into it.
    /// With `encryption`, the base is copied into a new LUKS2 volume instead.
    /// `progress` gets how far (0 to 1) and what is being done.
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
            defer { try? fm.removeItem(at: partial) }
            guard machine.encryptedVolume == nil || machine.encryptedVolume == encryption?.volume else {
                throw NSError(domain: "Underlay", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: "This machine has an encrypted disk that is missing."
                ])
            }
            guard ImageBuild.available else {
                throw NSError(domain: "Underlay", code: 5,
                              userInfo: [NSLocalizedDescriptionKey: "the app has no Fedora image builder"])
            }
            NSLog("Underlay: building the system for %@", disk.path)
            let found = try ImageBuild.make(partial, encryption: encryption, progress: progress)
            Machines.update { [found, encryption] in
                $0.kernelArguments = found.arguments
                $0.encryptedVolume = encryption?.volume
            }
            try fm.moveItem(at: partial, to: disk)
        } else if let encryption, Machines.current.encryptedVolume != encryption.volume {
            throw NSError(domain: "Underlay", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "This machine already has a disk; create a new machine to choose encryption."
            ])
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

    /// The network's socket, `net.sock` in a directory of the app's own:
    /// the same path each time, so a restarted helper is found by the VM's
    /// network device again.
    static func networkPath() throws -> URL {
        sweepStale()
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("underlay-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("net.sock")
    }

    /// Starts gvproxy listening at the network's socket. No port forwards
    /// unless asked for: nothing on the Mac reaches into the guest.
    static func startNetwork() throws -> (Process, URL) {
        let sock = try networkPath()
        let dir = sock.deletingLastPathComponent()
        unlink(sock.path)
        let p = Process()
        p.executableURL = gvproxy
        let ssh = ProcessInfo.processInfo.environment["UNDERLAY_SSH_PORT"] ?? "-1"
        // Its API socket is for underlayd, which forwards the Mac's
        // localhost to the guest's ports through it.
        p.arguments = ["-listen-vfkit", "unixgram://\(sock.path)", "-ssh-port", ssh,
                       "-listen", "unix://\(dir.appendingPathComponent("api.sock").path)",
                       "-pid-file", dir.appendingPathComponent("gvproxy.pid").path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: sock.path) {
            guard p.isRunning else { break }
            usleep(20_000)
        }
        guard p.isRunning, FileManager.default.fileExists(atPath: sock.path) else {
            throw NSError(domain: "Underlay", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "gvproxy did not start"])
        }
        return (p, sock)
    }

    /// Starts the bundled vmnet bridge (underlay-netd) on the Mac's
    /// `interface`, listening at the network's socket. The guest then has
    /// an address on the local network and no forwarded ports.
    static func startBridge(_ interface: String) throws -> (Process, URL) {
        guard LAN.hostInterfaces.contains(interface) else {
            throw NSError(domain: "Underlay", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The interface \(interface) is unavailable for bridging."
            ])
        }
        let sock = try networkPath()
        let log = consoleLog.deletingLastPathComponent().appendingPathComponent("network.log")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        try output.truncate(atOffset: 0)
        let p = Process()
        p.executableURL = bridgeHelper
        p.arguments = ["--socket", sock.path, "--interface", interface]
        p.standardOutput = output
        p.standardError = output
        unlink(sock.path)
        try p.run()
        for _ in 0..<1750 where !FileManager.default.fileExists(atPath: sock.path) {
            guard p.isRunning else { break }
            usleep(20_000)
        }
        guard p.isRunning, FileManager.default.fileExists(atPath: sock.path) else {
            if p.isRunning { p.terminate() }
            throw NSError(domain: "Underlay", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The bridge helper did not start. See \(log.path)."
            ])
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

    /// Where the `underlay` command is linked for the terminal to find.
    static let commandLink = URL(fileURLWithPath: "/usr/local/bin/underlay")

    static var commandInstalled: Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: commandLink.path)) == command.path
    }

    /// Links the command into /usr/local/bin, which is on every shell's
    /// path; with an administrator's password where the folder is not the
    /// user's to write. Returns what went wrong, if anything.
    static func installCommand() -> String? {
        let fm = FileManager.default
        let dir = commandLink.deletingLastPathComponent()
        if fm.isWritableFile(atPath: dir.path) {
            try? fm.removeItem(at: commandLink)
            do { try fm.createSymbolicLink(at: commandLink, withDestinationURL: command) } catch {
                return error.localizedDescription
            }
            return nil
        }
        // Paths in single quotes for the shell, the whole in double for AppleScript.
        let quote = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shell = "mkdir -p \(quote(dir.path)) && ln -sfn \(quote(command.path)) \(quote(commandLink.path))"
        let source = "do shell script \"\(shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        var failure: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&failure)
        guard let failure else { return nil }
        // Cancelled at the password: not a failure to report.
        if (failure[NSAppleScript.errorNumber] as? Int) == -128 { return nil }
        return failure[NSAppleScript.errorMessage] as? String ?? "the link could not be made"
    }

    private static func isGvproxy(_ pid: Int32) -> Bool {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
        return (String(cString: buf) as NSString).lastPathComponent == "gvproxy"
    }

    /// With `bridge`, the guest's network is that bridge's socket in place
    /// of gvproxy's, and there is no gvproxy API to forward ports through.
    static func underlaydArguments(net: URL, bridge: String? = nil) -> [String] {
        try? FileManager.default.createDirectory(at: consoleLog.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var args = ["--disk", disk.path, bridge == nil ? "--net" : "--bridge-socket", bridge ?? net.path, "--icd", icd.path, "--console", consoleLog.path,
                    "--cpus", String(cpus), "--memory", String(memoryMiB)]
        if Config.reclaimMemory { args.append("--reclaim-memory") }
        if nestedSupported { args.append("--nested") }
        let machine = Machines.current
        args += ["--kernel", kernel.path,
                 "--cmdline", "console=hvc0 \(machine.kernelArguments ?? "") rw quiet TERM=dumb fbcon=font:TER16x32 systemd.firstboot=off plymouth.enable=0",
                 "--share-ro", "underlay-kit=\(kit.path)"]
        if let volume = machine.encryptedVolume {
            args += ["--initrd", ImageBuild.unlock.path, "--unlock-volume", volume]
        }
        // The Mac's folders the settings share, for /mnt/mac in the guest.
        args += Config.shareArguments
        // The Mac's fonts, for /usr/share/fonts/macos in the guest.
        args += Config.fontShareArguments
        // Beside the network's socket, in the app's own folder: where the
        // `underlay` command finds the machine, and gvproxy's API.
        let dir = net.deletingLastPathComponent()
        args += ["--exec", dir.appendingPathComponent("exec.sock").path]
        let socket = dir.appendingPathComponent("usb-" + UUID().uuidString.prefix(12))
        usbProcess = nil
        usbSocket = socket.path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) ? socket : nil
        if let usbSocket { args += ["--usb", usbSocket.path] }
        args += Camera.shared.arguments(in: dir)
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
