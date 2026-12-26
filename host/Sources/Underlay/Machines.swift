// The Linux installation the app keeps, in one folder:
//
//   Application Support/Underlay/machines/linux/machine.json  name, processors,
//                                                             memory, disk size,
//                                                             shared folders
//   Application Support/Underlay/machines/linux/disk.img      its disk
//
// What is not the machine's own (the clipboard, what follows the Mac, the
// keys) is the app's, and so is the cache of compiled shaders.
//
// An install from before the machine folder had its disk at
// Underlay/disk.img and its settings in the defaults; `adopt` makes that
// the machine.
import Foundation

struct Machine: Codable, Equatable, Identifiable {
    /// The folder's name; never changes.
    var id: String
    var name: String
    /// 0: the app's default for this Mac.
    var cpus = 0
    var memoryMiB = 0
    /// The Mac interface the bundled vmnet bridge joins (underlay-netd);
    /// nil shares the Mac's network through gvproxy.
    var nativeBridgeInterface: String?
    var diskGiB = 0
    var shares: [SharedFolder] = []
    /// Whether Linux may use the Mac's camera. Optional so a machine.json
    /// written before the switch existed still decodes: nil is off.
    var camera: Bool?
    /// The Mesa the agent last reported, for the host's old-Mesa note.
    var mesa: String?
    /// What the kernel's command line needs to find and start this disk
    /// (root=, rootfstype=, rootflags=, lsm=), as the image builder found it.
    var kernelArguments: String?
    /// A LUKS UUID only. Neither disk credential belongs in machine.json.
    var encryptedVolume: String?
    /// The explicit identity for this machine's saved Linux login in the
    /// Mac's keychain. Optional so an earlier machine.json still decodes.
    var credentialID: String?
    var created = Date()

    var folder: URL { Machines.root.appendingPathComponent(id) }
    var disk: URL { folder.appendingPathComponent("disk.img") }
    var installed: Bool { FileManager.default.fileExists(atPath: disk.path) }

    /// The blocks the disk has on the Mac, not its length. A copy shares
    /// its blocks with what it was copied from until either changes them,
    /// and both count them.
    var diskUsedBytes: UInt64 {
        var st = stat()
        guard stat(disk.path, &st) == 0 else { return 0 }
        return UInt64(st.st_blocks) * 512
    }

    /// A host name from the machine's: letters, digits and hyphens.
    var hostName: String {
        let mapped = name.lowercased().unicodeScalars.map { s -> Character in
            ("a"..."z").contains(s) || ("0"..."9").contains(s) ? Character(s) : "-"
        }
        let parts = String(mapped).split(separator: "-", omittingEmptySubsequences: true)
        let host = String(parts.joined(separator: "-").prefix(63))
        return host.isEmpty ? "underlay" : host
    }
}

enum Machines {
    static var root: URL { Bundled.support.appendingPathComponent("machines") }
    private static let fm = FileManager.default
    private static var cached: Machine?
    /// A development run (underlayd and its disk named on the command line)
    /// has one machine that is nowhere on disk, and leaves the app's alone.
    private static let kept = Bundled.isBundle

    private static func file() -> URL { root.appendingPathComponent("linux").appendingPathComponent("machine.json") }

    private static func load() -> Machine? {
        guard let data = try? Data(contentsOf: file()), var m = try? decoder.decode(Machine.self, from: data) else { return nil }
        m.id = "linux"
        return m
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    static func save(_ m: Machine) {
        if cached?.id == m.id { cached = m }
        guard kept else { return }
        do {
            try fm.createDirectory(at: m.folder, withIntermediateDirectories: true)
            try encoder.encode(m).write(to: file(), options: .atomic)
        } catch {
            NSLog("Underlay: machine %@ not saved: %@", m.id, error.localizedDescription)
        }
    }

    /// The machine this run of the app is for.
    static var current: Machine {
        if let cached { return cached }
        guard kept else {
            let m = Machine(id: "development", name: "Linux")
            cached = m
            return m
        }
        adopt()
        let m = load() ?? {
            let m = Machine(id: "linux", name: "Linux")
            save(m)
            return m
        }()
        cached = m
        return m
    }

    /// Changes the running machine's own settings.
    static func update(_ change: (inout Machine) -> Void) {
        var m = current
        change(&m)
        guard m != current else { return }
        save(m)
    }

    /// This machine's stable keychain identity for a saved Linux login,
    /// made and remembered the first time it is needed.
    static func loginCredentialID() -> String? {
        guard kept else { return nil }
        if let id = current.credentialID, !id.isEmpty { return id }
        let id = UUID().uuidString.lowercased()
        update { $0.credentialID = id }
        return current.credentialID == id ? id : nil
    }

    /// An install from before the machine folder: its disk and its settings
    /// become the machine's.
    private static func adopt() {
        let old = Bundled.support.appendingPathComponent("disk.img")
        guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: file().path) else { return }
        let d = UserDefaults.standard
        var m = Machine(id: "linux", name: "Linux")
        m.cpus = d.integer(forKey: "cpus")
        m.memoryMiB = d.integer(forKey: "memoryMiB")
        m.diskGiB = d.integer(forKey: "diskGiB")
        if let data = d.data(forKey: "shares") {
            m.shares = (try? JSONDecoder().decode([SharedFolder].self, from: data)) ?? []
        }
        if let made = (try? fm.attributesOfItem(atPath: old.path))?[.creationDate] as? Date { m.created = made }
        do {
            try fm.createDirectory(at: m.folder, withIntermediateDirectories: true)
            try fm.moveItem(at: old, to: m.disk)
            save(m)
            NSLog("Underlay: the disk is now the machine \"Linux\"'s, at %@", m.disk.path)
        } catch {
            NSLog("Underlay: the earlier disk was not taken over: %@", error.localizedDescription)
        }
    }
}
