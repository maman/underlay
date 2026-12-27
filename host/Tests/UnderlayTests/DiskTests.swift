import Foundation
import Testing
@testable import Underlay

@Test func recoveryPassphraseRequiresExactBytes() throws {
    #expect(DiskCreation.problem("short", "short") != nil)
    #expect(DiskCreation.problem("1234567é", "1234567e\u{301}") != nil)
    #expect(DiskCreation.problem("12345678\n", "12345678\n") != nil)
    #expect(DiskCreation.problem("abcdefgh", "abcdefgh") == nil)
    let one = try DiskCreation(passphrase: "abcdefgh", remember: false)
    let two = try DiskCreation(passphrase: "abcdefgh", remember: false)
    #expect(one.key.count == 64)
    #expect(one.key != two.key)
    #expect(one.volume != two.volume)
}

@Test func savedLoginFrameMatchesAgentProtocol() {
    let frame = Array(Proto.login(name: "ada", password: "pw"))
    #expect(Proto.version == 11)
    #expect(frame == [8, 0, 0, 0, 16, 0, 0, 0, 3, 2, 0, 97, 100, 97, 112, 119])
    #expect(Proto.LoginResult(rawValue: 0) == .ok)
    #expect(Proto.LoginResult(rawValue: 4) == .unknown)
    #expect(Proto.LoginResult(rawValue: 5) == nil)
}

@Test func savedLoginRequiresValidAccountAndMatchingPasswordBytes() {
    #expect(LoginKey.problem(name: "ada", password: "a Linux-only password", confirmation: "a Linux-only password") == nil)
    #expect(LoginKey.problem(name: "root", password: "pw", confirmation: "pw") != nil)
    #expect(LoginKey.problem(name: "", password: "pw", confirmation: "pw") != nil)
    #expect(LoginKey.problem(name: "ada", password: "", confirmation: "") != nil)
    #expect(LoginKey.problem(name: "ada", password: "pw", confirmation: "different") != nil)
    #expect(LoginKey.problem(name: "ada", password: "é", confirmation: "e\u{301}") != nil)
    for password in ["pw\n", "pw\0", String(repeating: "é", count: 513)] {
        #expect(LoginKey.problem(name: "ada", password: password, confirmation: password) != nil)
        #expect(throws: Error.self) { try LoginKey.save(UUID().uuidString, name: "ada", password: password) }
    }
    let maximum = String(repeating: "é", count: 512)
    #expect(LoginKey.problem(name: "ada", password: maximum, confirmation: maximum) == nil)
}

@Test func encryptedRootDropsCloudLayoutAndRetainsSecurityModule() {
    let source = "root=PARTUUID=old rootfstype=btrfs rootflags=subvol=root lsm=landlock,yama,selinux"
    #expect(ImageBuild.encryptedArguments(source, volume: "new") ==
            "root=/dev/mapper/root rootfstype=ext4 cryptdevice=UUID=new:root:allow-discards lsm=landlock,yama,selinux")
}

// Opt in with an absolute path to a disposable test fixture directory
// containing underlayd, Image, builder.img and a clean base-fedora.img.
@Test(.enabled(if: ProcessInfo.processInfo.environment["UNDERLAY_DISK_FIXTURE"] != nil))
func installOnEncryptedDisk() throws {
    let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["UNDERLAY_DISK_FIXTURE"]))
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let disk = tmp.appendingPathComponent("disk")
    let keys = try DiskCreation(passphrase: UUID().uuidString, remember: false)
    let log = tmp.appendingPathComponent("installer.log")
    func install() throws {
        try ImageBuild.provision(disk, base: dir.appendingPathComponent("base-fedora.img"), creation: keys,
                                 bytes: 16 << 30, helper: dir.appendingPathComponent("underlayd"),
                                 kernel: dir.appendingPathComponent("Image"), builder: dir.appendingPathComponent("builder.img"),
                                 console: log, progress: nil)
    }
    try install()
    let output = try Data(contentsOf: log)
    #expect(output.range(of: keys.passphrase) == nil)
    #expect(output.range(of: keys.key) == nil)
    #expect(throws: Error.self) { try install() }
    #expect(FileManager.default.fileExists(atPath: disk.path))
}
