// The optional saved Linux account password for the desktop's keyring or
// wallet. It lives in this Mac's login keychain, tied to the machine's
// explicit credential identity, and is offered to the guest only after the
// disk was unlocked by Touch ID (or created in this run of onboarding).
// Never log it or put it in machine.json, defaults, argv or the environment.
import AppKit
import Security

private struct SavedLogin {
    let name: String
    let password: String
}

enum LoginKey {
    static let changed = Notification.Name("Underlay.loginKeyChanged")
    static let enrollmentRequested = Notification.Name("me.mahardi.underlay.enroll-login")
    private static let service = "me.mahardi.underlay.login"
    private static let label = "Underlay: saved Linux login password"

    private static func query(_ id: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: id,
            kSecAttrSynchronizable: false,
        ]
    }

    private static func valid(name: String, password: String) -> Bool {
        problem(name: name, password: password, confirmation: password) == nil
    }

    static func problem(name: String, password: String, confirmation: String) -> String? {
        if let problem = FirstAccount.nameProblem(name) { return problem }
        if password.isEmpty { return "" }
        if password.utf8.count > 1024 || password.contains(where: \.isNewline) || password.contains("\0") {
            return "Use a single line of up to 1,024 bytes."
        }
        if !password.utf8.elementsEqual(confirmation.utf8) {
            return confirmation.isEmpty ? "" : "The passwords don’t match."
        }
        return nil
    }

    /// The CLI sends only a request. The running app owns both the prompt
    /// and machine metadata, so an enrollment cannot overwrite cached state
    /// from a second process. No credentials travel in notifications.
    static func requestEnrollment() -> Int32 {
        guard Bundled.isBundle,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                .first(where: { $0.processIdentifier != getpid() && $0.bundleURL == Bundle.main.bundleURL }) else {
            FileHandle.standardError.write(Data("underlay: open this copy of Underlay first, then retry --save-login\n".utf8))
            return 1
        }
        DistributedNotificationCenter.default().postNotificationName(
            enrollmentRequested, object: String(app.processIdentifier), userInfo: nil, deliverImmediately: true)
        print("Enrollment requested. Enter your Linux account and password in Underlay’s private dialog.")
        print("Nothing is saved until you choose Save Password. If another dialog is open, close it and retry.")
        return 0
    }

    /// `name`, a NUL separator, then `password`; both must be valid UTF-8.
    private static func encode(_ login: SavedLogin) -> Data {
        var d = Data(login.name.utf8)
        d.append(0)
        d.append(contentsOf: login.password.utf8)
        return d
    }

    private static func decode(_ data: Data) -> SavedLogin? {
        guard let separator = data.firstIndex(of: 0) else { return nil }
        let after = data.index(after: separator)
        guard let name = String(data: data[..<separator], encoding: .utf8),
              let password = String(data: data[after...], encoding: .utf8),
              valid(name: name, password: password) else { return nil }
        return SavedLogin(name: name, password: password)
    }

    static func save(_ id: String, name: String, password: String) throws {
        guard valid(name: name, password: password) else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        let data = encode(SavedLogin(name: name, password: password))
        let q = query(id)
        let update: [CFString: Any] = [kSecValueData: data, kSecAttrLabel: label]
        let changed = SecItemUpdate(q as CFDictionary, update as CFDictionary)
        if changed == errSecItemNotFound {
            var item = q
            item[kSecValueData] = data
            item[kSecAttrLabel] = label
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(added))
            }
        } else if changed != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(changed))
        }
    }

    private static func load(_ id: String) -> SavedLogin? {
        var q = query(id)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return decode(data)
    }

    private static func has(_ id: String) -> Bool {
        SecItemCopyMatching(query(id) as CFDictionary, nil) == errSecSuccess
    }

    static func forget(_ id: String) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func currentHasSaved() -> Bool {
        guard let id = Machines.current.credentialID, !id.isEmpty else { return false }
        return has(id)
    }

    static func forgetCurrent() throws {
        guard let id = Machines.current.credentialID, !id.isEmpty else { return }
        try forget(id)
    }

    /// Offers the saved Linux password after the disk actually opened.
    /// The caller has already established that this boot was authorized by
    /// Touch ID or by the onboarding that created this machine.
    static func releaseAuthorized() {
        guard let id = Machines.current.credentialID, !id.isEmpty,
              Machines.current.encryptedVolume != nil,
              let socket = Bridge.current else { return }
        guard let saved = load(id) else { return }
        socket.send(Proto.login(name: saved.name, password: saved.password))
        NSLog("Underlay: offered the saved Linux login password to the guest")
    }

    /// The guest's answer to `login` (underlay-proto's `LoginStatus`).
    static func receivedResult(_ payload: Data) {
        guard payload.count == 1,
              let status = Proto.LoginResult(rawValue: payload[payload.startIndex]) else {
            NSLog("Underlay: malformed answer about the saved Linux login password")
            return
        }
        switch status {
        case .ok:
            NSLog("Underlay: the guest accepted the saved Linux login password")
        case .mismatch, .notFound:
            NSLog("Underlay: the guest rejected the saved Linux login password (%@); forgetting it",
                  status == .mismatch ? "mismatch" : "no account")
            do {
                try forgetCurrent()
                NotificationCenter.default.post(name: changed, object: nil)
            } catch {
                NSLog("Underlay: couldn’t forget the rejected Linux login password: %@", error.localizedDescription)
            }
        case .unsupported:
            NSLog("Underlay: the guest cannot use a saved Linux login password")
        case .unknown:
            NSLog("Underlay: the guest did not answer the saved Linux login password")
        }
    }
}
