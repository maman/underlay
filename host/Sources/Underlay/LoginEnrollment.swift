// One-time enrollment requested by `underlay --save-login`. The running
// Mac app owns the fields, machine identity and Keychain write; the CLI
// never receives the password.
import AppKit

final class LoginEnrollment {
    let alert = NSAlert()
    let name = NSTextField()
    let password = NSSecureTextField()
    let confirmation = NSSecureTextField()
    private let problem = NSTextField(wrappingLabelWithString: "")
    private var observer: NSObjectProtocol?

    init() {
        alert.messageText = "Save your Linux login password"
        alert.informativeText = "Save it in this Mac’s Keychain for GNOME or Plasma automatic login. " +
            "Underlay releases it only after Touch ID unlocks the encrypted disk. " +
            "Linux root can read it, so use a Linux-only password."
        alert.addButton(withTitle: "Save Password")
        alert.addButton(withTitle: "Cancel")

        let fields = NSStackView()
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 8
        fields.setFrameSize(NSSize(width: 360, height: 252))
        for (title, field) in [("Linux account", name), ("Linux password", password), ("Confirm password", confirmation)] {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 12)
            fields.addArrangedSubview(label)
            field.setAccessibilityLabel(title)
            field.font = .systemFont(ofSize: 13)
            field.translatesAutoresizingMaskIntoConstraints = false
            fields.addArrangedSubview(field)
            field.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        }
        name.nextKeyView = password
        password.nextKeyView = confirmation
        confirmation.nextKeyView = alert.buttons[0]
        problem.font = .systemFont(ofSize: 12)
        problem.textColor = .systemRed
        fields.addArrangedSubview(problem)
        problem.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        let note = NSTextField(wrappingLabelWithString:
            "Use your existing account password, not the disk passphrase. The wallet password must match. " +
            "Underlay checks the account password at the next Touch ID boot; an incorrect password is forgotten. " +
            "This does not unlock the current session.")
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        fields.addArrangedSubview(note)
        note.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        alert.accessoryView = fields
        alert.window.initialFirstResponder = name
        observer = NotificationCenter.default.addObserver(
            forName: NSControl.textDidChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self, let field = notification.object as? NSTextField,
                  field === self.name || field === self.password || field === self.confirmation else { return }
            self.validate()
        }
        validate()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func validate() {
        let message = LoginKey.problem(name: name.stringValue, password: password.stringValue,
                                       confirmation: confirmation.stringValue)
        problem.stringValue = message ?? ""
        alert.buttons[0].isEnabled = message == nil
    }

    func run() {
        guard Machines.current.installed, let volume = Machines.current.encryptedVolume,
              DiskLock.touchAvailable, DiskLock.hasKey(volume) else {
            let unavailable = NSAlert()
            unavailable.messageText = "Saved login is unavailable"
            unavailable.informativeText = "This requires an existing encrypted Linux installation, " +
                "Touch ID and a disk key saved in this Mac’s Keychain. Nothing was changed."
            unavailable.runModal()
            return
        }
        defer {
            password.stringValue = ""
            confirmation.stringValue = ""
        }
        guard alert.runModal() == .alertFirstButtonReturn,
              LoginKey.problem(name: name.stringValue, password: password.stringValue,
                               confirmation: confirmation.stringValue) == nil else { return }
        do {
            guard let id = Machines.loginCredentialID() else { throw CocoaError(.fileWriteUnknown) }
            try LoginKey.save(id, name: name.stringValue, password: password.stringValue)
            password.stringValue = ""
            confirmation.stringValue = ""
            NotificationCenter.default.post(name: LoginKey.changed, object: nil)
            let saved = NSAlert()
            saved.messageText = "Linux password saved"
            saved.informativeText = "At the next start, unlock the disk with Touch ID. " +
                "With automatic login enabled and a matching wallet password, the desktop keyring or wallet can then unlock. " +
                "Your current Linux session has not changed."
            saved.runModal()
        } catch {
            password.stringValue = ""
            confirmation.stringValue = ""
            let failure = NSAlert()
            failure.messageText = "Couldn’t save your Linux password"
            failure.informativeText = "Retry underlay --save-login. You can still unlock the desktop keyring or wallet in Linux."
            failure.runModal()
        }
    }
}
