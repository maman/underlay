// A fresh disk has an independent recovery passphrase and a random key.
// Only a user who requests Touch ID keeps the random key after setup.
// The volume has two LUKS keys: the recovery passphrase and the random key
// in this Mac's keychain. Either opens the disk; the keychain key is this
// Mac's convenience and can be forgotten.
//
// The requests come from underlayd as `disk` bridge messages (a number,
// the verb, the volume, the attempt) and are answered with `disk-keys`
// (the number, then the key in hex). The initramfs sends `opened` once the
// mapping is up, so the lock screen can close.
import AppKit
import LocalAuthentication
import Security

struct DiskCreation {
    let volume = UUID().uuidString.lowercased()
    let key: Data
    let passphrase: Data
    let remember: Bool

    static func problem(_ first: String, _ second: String) -> String? {
        if first.isEmpty { return "" }
        if first.count < 8 { return "Use at least eight characters." }
        if first.utf8.count > 1024 || first.contains("\0") || first.contains(where: \.isNewline) {
            return "Use a single line of up to 1,024 bytes."
        }
        if !first.utf8.elementsEqual(second.utf8) { return second.isEmpty ? "" : "The passphrases don’t match." }
        return nil
    }

    init(passphrase: String, remember: Bool) throws {
        guard DiskCreation.problem(passphrase, passphrase) == nil else { throw CocoaError(.validationMissingMandatoryProperty) }
        var bytes = Data(count: 64)
        let result = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 64, $0.baseAddress!) }
        guard result == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
        self.key = bytes
        self.passphrase = Data(passphrase.utf8)
        self.remember = remember
    }
}

/// How the disk key for this attempt was chosen. Only Touch ID and the
/// onboarding that created this machine authorize releasing the separately
/// saved Linux login password.
enum DiskUnlockMethod: Equatable {
    case biometric, passphrase, onboarding
}

final class DiskLock {
    static let shared = DiskLock()
    private static let service = "me.mahardi.underlay.disk"
    private enum Authentication {
        case approved, recover, cancel

        static func outcome(success: Bool, error: LAError.Code?) -> Self {
            switch error {
            case .userCancel, .appCancel, .systemCancel: return .cancel
            case nil where success: return .approved
            default: return .recover
            }
        }
    }

    private static func query(_ volume: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: volume]
    }

    private static func key(for volume: String) -> Data? {
        var q = query(volume)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    static var touchAvailable: Bool {
        let context = LAContext()
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    static func hasKey(_ volume: String) -> Bool {
        SecItemCopyMatching(query(volume) as CFDictionary, nil) == errSecSuccess
    }

    static func forget(_ volume: String) throws {
        let status = SecItemDelete(query(volume) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    private weak var process: Process?
    private var firstBoot: (volume: String, key: Data)?
    private var volume: String?
    private var firstKey: Data?
    private var nextAttempt = 0
    private var pendingAttempt: Int?
    private var releaseMethod: DiskUnlockMethod?
    private var prompted = false
    private var context: LAContext?
    private weak var dialog: NSWindow?

    /// Remembers the fresh key for the first start of a new encrypted machine.
    func created(_ creation: DiskCreation) {
        firstBoot = (creation.volume, creation.key)
        guard creation.remember else { return }
        var q = DiskLock.query(creation.volume)
        q[kSecValueData] = creation.key
        q[kSecAttrLabel] = "Underlay: the key of Linux's disk"
        if SecItemAdd(q as CFDictionary, nil) != errSecSuccess {
            let alert = NSAlert()
            alert.messageText = "Couldn’t save the disk key"
            alert.informativeText = "Your disk is encrypted. Use your disk passphrase at the next start."
            alert.runModal()
        }
    }

    /// Starts one boot's unlock session, or ends it with nil.
    func begin(_ vm: Process?) {
        pendingAttempt = nil
        releaseMethod = nil
        prompted = false
        nextAttempt = 0
        process = vm
        context?.invalidate()
        context = nil
        if let dialog, NSApp.modalWindow === dialog { NSApp.abortModal() }
        dialog = nil
        defer { firstBoot = nil }
        guard vm != nil, let volume = Machines.current.encryptedVolume else {
            self.volume = nil
            firstKey = nil
            return
        }
        self.volume = volume
        firstKey = firstBoot?.volume == volume ? firstBoot?.key : nil
        nextAttempt = 1
    }

    /// The initramfs asks for a key, from underlayd.
    func asked(_ fields: [String], from control: Control) {
        // Runs before this call returns, so it keeps strong references: Swift
        // 6.3.3 (Xcode 26.6) destroyed a weak capture of a parameter at once,
        // making the liveness check fail and leaving the lock screen up.
        let current = {
            guard let vm = self.process, vm.isRunning, Bridge.current === control,
                  control.connected(to: vm.processIdentifier) else { return false }
            return self.volume != nil && self.volume == Machines.current.encryptedVolume
        }
        if fields.count >= 3, fields[1] == "opened" {
            if current(), let volume, fields[2] == volume {
                LockScreen.current?.opened()
                if let method = releaseMethod {
                    releaseMethod = nil
                    if method == .biometric || method == .onboarding {
                        LoginKey.releaseAuthorized()
                    }
                }
            }
            return
        }
        guard let vm = process, vm.isRunning, Bridge.current === control,
              control.connected(to: vm.processIdentifier),
              let volume, fields.count == 4, let id = UInt32(fields[0]), id > 0,
              fields[1] == "unlock", fields[2] == volume,
              let attempt = Int(fields[3]), (1...5).contains(attempt),
              attempt == nextAttempt, pendingAttempt == nil else { return }
        let stillActive = { [weak self, weak vm, weak control] in
            guard let self, self.pendingAttempt == attempt, let vm, let control,
                  vm.isRunning, Bridge.current === control,
                  control.connected(to: vm.processIdentifier),
                  self.volume == volume else { return false }
            return true
        }
        pendingAttempt = attempt
        let answer: ([Data], DiskUnlockMethod?) -> Void = { [weak self] keys, method in
            guard let self, self.pendingAttempt == attempt, stillActive() else { return }
            self.pendingAttempt = nil
            self.nextAttempt = keys.isEmpty ? 0 : attempt + 1
            self.releaseMethod = keys.isEmpty ? nil : method
            Bridge.post("disk-keys", [fields[0]] + keys.map(DiskLock.hex))
        }
        // The key made with a new encrypted disk opens its first start
        // without a prompt; later starts use the keychain through Touch ID.
        if attempt == 1, let key = firstKey {
            firstKey = nil
            answer([key], .onboarding)
            return
        }
        let hasStoredKey = attempt == 1 && DiskLock.hasKey(volume)
        if let lock = LockScreen.show(name: Machines.current.name) {
            lock.ask(attempt: attempt, hasKey: hasStoredKey, key: { [weak self] in
                guard let self, self.pendingAttempt == attempt, stillActive() else { return nil }
                return DiskLock.key(for: volume).flatMap { $0.count == 64 ? $0 : nil }
            }, answer: answer)
        } else if hasStoredKey {
            touch { [weak self] result in
                guard let self, self.pendingAttempt == attempt, stillActive() else { return }
                switch result {
                case .approved:
                    guard let key = DiskLock.key(for: volume).flatMap({ $0.count == 64 ? $0 : nil }) else {
                        self.prompted = true
                        self.passphrase(again: false, remaining: 6 - attempt) { pass in
                            answer(pass.map { [$0] } ?? [], .passphrase)
                        }
                        return
                    }
                    answer([key], .biometric)
                case .cancel:
                    answer([], nil)
                case .recover:
                    self.prompted = true
                    self.passphrase(again: false, remaining: 6 - attempt) { pass in
                        answer(pass.map { [$0] } ?? [], .passphrase)
                    }
                }
            }
        } else {
            prompted = true
            passphrase(again: attempt > 1 && prompted, remaining: 6 - attempt) { pass in
                answer(pass.map { [$0] } ?? [], .passphrase)
            }
        }
    }

    /// A finger, for the keychain's key.
    private func touch(_ done: @escaping (Authentication) -> Void) {
        let context = LAContext()
        context.localizedFallbackTitle = "Use Disk Passphrase"
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return done(.recover) }
        self.context = context
        NSApp.activate(ignoringOtherApps: true)
        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "unlock Linux's disk") { [weak self] ok, error in
            DispatchQueue.main.async {
                guard let self, self.context === context else { return }
                self.context = nil
                done(.outcome(success: ok, error: (error as? LAError)?.code))
            }
        }
    }

    private func passphrase(again: Bool, remaining: Int, done: @escaping (Data?) -> Void) {
        let alert = NSAlert()
        alert.messageText = again ? "Wrong passphrase" : "The disk is locked"
        alert.informativeText = "Enter the disk passphrase for “\(Machines.current.name)”. " +
            (remaining == 1 ? "Last attempt before this machine shuts down." : "\(remaining) attempts remaining.")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        alert.accessoryView = field
        let unlock = alert.addButton(withTitle: "Unlock")
        unlock.isEnabled = false
        alert.addButton(withTitle: "Cancel")
        let observer = NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: field, queue: nil) { _ in
            unlock.isEnabled = !field.stringValue.isEmpty && field.stringValue.utf8.count <= 1024
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            field.stringValue = ""
            dialog = nil
        }
        alert.window.initialFirstResponder = field
        dialog = alert.window
        NSApp.activate(ignoringOtherApps: true)
        let ok = alert.runModal() == .alertFirstButtonReturn && unlock.isEnabled
        done(ok ? Data(field.stringValue.utf8) : nil)
    }
}
