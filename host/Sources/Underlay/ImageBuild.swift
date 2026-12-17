// The app builds a reusable Fedora base disk in a temporary VM. The builder
// boots Underlay's kernel with the image builder's initramfs against a new
// sparse disk, downloads Fedora's signed aarch64 cloud image, writes it as
// it is, and installs the shared guest kit (guest/kit) into it. The kernel
// arguments needed to start the disk directly are kept beside the cached
// base in machine.conf, and on APFS a new disk is just a clone.
//
//   Contents/Resources/builder/Image.lzfse      the kernel, packed
//   Contents/Resources/builder/builder.img      the builder's initramfs
//   Contents/Resources/builder/unlock.img       the encrypted-disk initramfs
//   Contents/Resources/builder/build-image.sh   what the builder runs
//   Contents/Resources/builder/import-image.sh  Fedora cloud image importer
//   Contents/Resources/builder/keys/fedora.asc  Fedora's checksum signing key
//   Contents/Resources/kit/                     shared guest tools and modules
import Foundation

enum ImageBuild {
    private static var dir: URL { Bundled.contents.appendingPathComponent("Resources/builder") }
    private static var kernel: URL { dir.appendingPathComponent("Image.lzfse") }
    private static var initrd: URL { dir.appendingPathComponent("builder.img") }
    static var unlock: URL { dir.appendingPathComponent("unlock.img") }
    private static var script: URL { dir.appendingPathComponent("build-image.sh") }
    private static var importer: URL { dir.appendingPathComponent("import-image.sh") }
    private static var keys: URL { dir.appendingPathComponent("keys") }

    static var available: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: kernel.path) && fm.fileExists(atPath: initrd.path)
            && fm.fileExists(atPath: unlock.path)
            && fm.fileExists(atPath: script.path) && fm.fileExists(atPath: importer.path)
            && fm.fileExists(atPath: keys.path) && fm.fileExists(atPath: Bundled.kit.path)
    }

    static var base: URL { Bundled.support.appendingPathComponent("base-fedora.img") }
    private static var conf: URL { base.appendingPathExtension("conf") }

    /// What the builder found on the disk: which system, and what the kernel
    /// has to be told to start it.
    struct Found {
        var distro = "fedora"
        var name = ""
        var arguments = ""

        init?(_ url: URL) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            for line in text.split(separator: "\n") {
                guard let eq = line.firstIndex(of: "=") else { continue }
                let value = String(line[line.index(after: eq)...])
                switch line[..<eq] {
                case "distro": distro = value
                case "name": name = value
                case "arguments": arguments = value
                default: break
                }
            }
            guard !distro.isEmpty,
                  arguments.split(separator: " ").contains(where: { $0.hasPrefix("root=") && $0.count > 5 })
            else { return nil }
        }

        func write(to url: URL) throws {
            try "distro=\(distro)\nname=\(name)\narguments=\(arguments)\n".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// A base this old is made again when a machine is next made.
    private static let fresh: TimeInterval = 30 * 24 * 3600

    /// The size the builder writes into; a machine's disk is grown to its
    /// own size afterwards and the guest grows into it.
    private static let size: UInt64 = 8 << 30

    private static let lock = NSLock()
    private static var children: [Process] = []

    static func cancel() {
        lock.lock()
        let running = children
        lock.unlock()
        for p in running where p.isRunning { p.terminate() }
    }

    /// The installer's console, beside Linux's own.
    static var log: URL { Bundled.consoleLog.deletingLastPathComponent().appendingPathComponent("image-build.log") }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "Underlay", code: 4, userInfo: [NSLocalizedDescriptionKey: text])
    }

    /// A new disk at `disk`: a copy of the cached Fedora base, which is built
    /// first if there is none or it is old. With `encryption`, the base is
    /// copied into a new LUKS2 volume instead. Blocks until done; `progress`
    /// gets how far (0 to 1) and what is happening.
    @discardableResult
    static func make(_ disk: URL, encryption: DiskCreation? = nil, progress: ((Double, String) -> Void)?) throws -> Found {
        let fm = FileManager.default
        try fm.createDirectory(at: Bundled.support, withIntermediateDirectories: true)
        var made = (try? fm.attributesOfItem(atPath: base.path)[.modificationDate]) as? Date
        if (Found(conf)?.distro ?? "") != "fedora" { made = nil }
        if made.map({ Date().timeIntervalSince($0) > fresh }) ?? true {
            let partial = base.appendingPathExtension("partial")
            try? fm.removeItem(at: partial)
            do {
                let found = try build(to: partial) { fraction, status in
                    progress?(encryption == nil ? fraction * 0.9 : fraction * 0.8, status)
                }
                guard found.distro == "fedora" else { throw failure("The installer reported a different distribution.") }
                // A failed refresh must never pair an old root UUID with a new disk.
                made = nil
                if fm.fileExists(atPath: conf.path) { try fm.removeItem(at: conf) }
                if fm.fileExists(atPath: base.path) { try fm.removeItem(at: base) }
                try fm.moveItem(at: partial, to: base)
                try found.write(to: conf)
            } catch {
                try? fm.removeItem(at: partial)
                // An old base still makes a machine, some updates behind.
                guard made != nil else { throw error }
                NSLog("Underlay: no new base image (%@); using the one there is", error.localizedDescription)
            }
        }
        guard var found = Found(conf) else { throw failure("The cached disk is missing its startup information.") }
        if let encryption {
            progress?(0.82, "Creating the encrypted disk")
            try provision(disk, base: base, creation: encryption, bytes: Bundled.diskBytes,
                          helper: Bundled.underlayd, kernel: Bundled.kernel, builder: initrd,
                          console: log, progress: progress)
            found.arguments = encryptedArguments(found.arguments, volume: encryption.volume)
        } else {
            progress?(0.95, "Copying the system")
            try? fm.removeItem(at: disk)
            try fm.copyItem(at: base, to: disk)
        }
        return found
    }

    /// Only the filesystem and security module from the source matter.
    /// The new volume has no cloud image partitions or btrfs subvolumes.
    static func encryptedArguments(_ source: String, volume: String) -> String {
        let security = source.split(separator: " ").filter { $0.hasPrefix("lsm=") }
        return (["root=/dev/mapper/root", "rootfstype=ext4",
                 "cryptdevice=UUID=\(volume):root:allow-discards"] + security.map(String.init)).joined(separator: " ")
    }

    /// The installer sees a blank disk and a read-only copy of the clean
    /// base. No networking, personal shares or installer credentials on disk.
    static func provision(_ disk: URL, base: URL, creation: DiskCreation, bytes: UInt64,
                          helper: URL, kernel: URL, builder: URL, console: URL,
                          progress: ((Double, String) -> Void)?) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("underlay-\(getpid())-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        try fm.copyItem(at: base, to: work.appendingPathComponent("source.img"))
        try fm.createDirectory(at: console.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: console, options: .atomic)
        try Data().write(to: disk, options: .withoutOverwriting)
        var finished = false
        defer { if !finished { try? fm.removeItem(at: disk) } }
        let output = try FileHandle(forWritingTo: disk)
        try output.truncate(atOffset: bytes)
        try output.close()

        let vm = Process()
        vm.executableURL = helper
        vm.arguments = ["--kernel", kernel.path, "--initrd", builder.path, "--disk", disk.path,
                        "--cmdline", "console=hvc0 quiet underlay_encrypt=\(creation.volume)",
                        "--create-volume", creation.volume, "--console", console.path,
                        "--share-ro", "image=\(work.path)", "--cpus", "4", "--memory", "4096"]
        let pipe = Pipe()
        // At most 1,088 bytes. Send before launch so early termination
        // cannot break a write or leave the installer waiting for EOF.
        try pipe.fileHandleForWriting.write(contentsOf: creation.key + creation.passphrase)
        try pipe.fileHandleForWriting.close()
        vm.standardInput = pipe
        vm.standardOutput = FileHandle.nullDevice
        vm.standardError = FileHandle.nullDevice
        try vm.run()
        lock.lock()
        children = [vm]
        lock.unlock()
        defer {
            lock.lock()
            children = []
            lock.unlock()
        }
        let deadline = Date().addingTimeInterval(600)
        var copying = false
        while vm.isRunning {
            if Date() > deadline {
                vm.terminate()
                vm.waitUntilExit()
                throw failure("The disk installer stopped before encryption finished.")
            }
            if !copying, let text = try? String(contentsOf: console, encoding: .utf8),
               text.contains("underlay-encrypt: Copying") {
                copying = true
                progress?(0.95, "Copying Linux to the encrypted disk")
            }
            usleep(250_000)
        }
        let log = String(decoding: try Data(contentsOf: console), as: UTF8.self)
        let input = try FileHandle(forReadingFrom: disk)
        defer { try? input.close() }
        let header = try input.read(upToCount: 208) ?? Data()
        guard vm.terminationStatus == 0, log.contains("underlay-encrypt: done"),
              header.prefix(8) == Data([76, 85, 75, 83, 186, 190, 0, 2]),
              header.dropFirst(168).prefix(36).elementsEqual(creation.volume.utf8) else {
            throw failure("Couldn’t create the encrypted disk. Check the installer log and try again.")
        }
        finished = true
    }

    private static func build(to dst: URL, progress: ((Double, String) -> Void)?) throws -> Found {
        let fm = FileManager.default
        // Named as Bundled.sweepStale expects, so a build the app did not
        // outlive is cleaned up with its gvproxy.
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("underlay-\(getpid())-build")
        try? fm.removeItem(at: work)
        let share = work.appendingPathComponent("share")
        try fm.createDirectory(at: share, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }

        progress?(0, "Getting ready")
        try fm.copyItem(at: script, to: share.appendingPathComponent("build-image.sh"))
        try fm.copyItem(at: importer, to: share.appendingPathComponent("import-image.sh"))
        try fm.copyItem(at: keys, to: share.appendingPathComponent("keys"))
        try fm.copyItem(at: Bundled.kit, to: share.appendingPathComponent("kit"))
        try "DISTRO=fedora\n".write(to: share.appendingPathComponent("image.conf"), atomically: true, encoding: .utf8)
        let image = work.appendingPathComponent("Image")
        try ImagePack.unpack(kernel, to: image)

        let sock = work.appendingPathComponent("net.sock")
        let gvproxy = Process()
        gvproxy.executableURL = Bundled.gvproxy
        gvproxy.arguments = ["-listen-vfkit", "unixgram://\(sock.path)", "-ssh-port", "-1",
                             "-pid-file", work.appendingPathComponent("gvproxy.pid").path]
        gvproxy.standardOutput = FileHandle.nullDevice
        gvproxy.standardError = FileHandle.nullDevice
        try gvproxy.run()
        defer { gvproxy.terminate() }
        for _ in 0..<100 where !fm.fileExists(atPath: sock.path) {
            guard gvproxy.isRunning else { break }
            usleep(20_000)
        }
        guard gvproxy.isRunning, fm.fileExists(atPath: sock.path) else { throw failure("gvproxy did not start") }

        fm.createFile(atPath: dst.path, contents: nil)
        let h = try FileHandle(forWritingTo: dst)
        try h.truncate(atOffset: size)
        try h.close()

        // Kept after the build: it says why one failed.
        let console = log
        try fm.createDirectory(at: console.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: console)
        let vm = Process()
        vm.executableURL = Bundled.underlayd
        vm.arguments = ["--kernel", image.path, "--initrd", initrd.path, "--cmdline", "console=hvc0 quiet",
                        "--disk", dst.path, "--net", sock.path, "--share", "image=\(share.path)",
                        "--console", console.path, "--cpus", String(min(4, Bundled.cpus)), "--memory", "4096",
                        "--icd", Bundled.icd.path]
        vm.standardOutput = FileHandle.nullDevice
        // What underlayd says for itself, for when it stops before the
        // installer has a console to write to.
        let errors = work.appendingPathComponent("underlayd.err")
        fm.createFile(atPath: errors.path, contents: nil)
        vm.standardError = (try? FileHandle(forWritingTo: errors)) ?? FileHandle.nullDevice
        try vm.run()
        lock.lock()
        children = [vm, gvproxy]
        lock.unlock()
        defer {
            lock.lock()
            children = []
            lock.unlock()
        }

        var last = ""
        var state = (fraction: 0.0, text: "Starting the installer")
        func read() -> [String] {
            guard let text = try? String(contentsOf: console, encoding: .utf8) else {
                guard let data = try? Data(contentsOf: console) else { return [] }
                return String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            }
            return text.components(separatedBy: "\n")
        }
        func said(_ lines: [String]) -> [String] {
            lines.compactMap { line in
                line.range(of: "underlay-image: ").map { String(line[$0.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        }
        while vm.isRunning {
            usleep(300_000)
            guard let line = said(read()).last, line != last else { continue }
            last = line
            if let s = stage(line) { state = s }
            progress?(state.fraction, state.text)
        }
        let lines = said(read())
        guard lines.contains("done") else {
            if let why = lines.last(where: { $0.hasPrefix("FAILED: ") }) {
                throw failure(String(why.dropFirst("FAILED: ".count)))
            }
            // underlayd's own words go into the log beside the console's,
            // so the file named is there and says why.
            let own = (try? String(contentsOf: errors, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let how = vm.terminationReason == .uncaughtSignal
                ? "underlayd was stopped by signal \(vm.terminationStatus)"
                : "underlayd left with status \(vm.terminationStatus)"
            let note = "\n--- \(how)\n\(own)\n"
            if let h = try? FileHandle(forWritingTo: console) {
                h.seekToEndOfFile()
                h.write(Data(note.utf8))
                try? h.close()
            } else {
                try? Data(note.utf8).write(to: console)
            }
            let last = own.components(separatedBy: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            throw failure("The installer stopped early (\(last ?? how)); see \(console.path)")
        }
        guard let found = Found(share.appendingPathComponent("machine.conf")) else {
            throw failure("The installer didn't report how the system starts.")
        }
        return found
    }

    /// Where the builder is, from what it last said on the console.
    private static func stage(_ line: String) -> (Double, String)? {
        if line.hasPrefix("partitioning") { return (0.01, "Preparing the disk") }
        if line.hasPrefix("downloading") { return (0.02, "Downloading Fedora 45") }
        if line.hasPrefix("downloaded ") {
            // "downloaded 123 of 456 MiB"
            let n = line.split(separator: " ").compactMap { Double($0) }
            guard n.count == 2 else { return (0.02, "Downloading Fedora 45") }
            // No size from the mirror: the megabytes alone, against what
            // the download has weighed of late.
            guard n[1] > 0 else {
                return (0.02 + 0.48 * min(1, n[0] / 700), "Downloading Fedora 45 · \(Int(n[0])) MB")
            }
            return (0.02 + 0.48 * min(1, n[0] / n[1]), "Downloading Fedora 45 · \(Int(n[0])) of \(Int(n[1])) MB")
        }
        if line.hasPrefix("verifying") { return (0.52, "Checking the download") }
        if line.hasPrefix("writing") { return (0.56, "Writing the disk") }
        if line.hasPrefix("installing Fedora packages") { return (0.68, "Installing Fedora packages") }
        if line.hasPrefix("installing") { return (0.86, "Installing Underlay's tools") }
        if line.hasPrefix("labelling") { return (0.92, "Finishing") }
        if line.hasPrefix("system") { return (0.60, "Setting up the system") }
        if line == "done" { return (0.99, "Finishing") }
        return nil
    }
}
