import AppKit

/// One bounded attempt per explicit return. Queued work from a previous
/// return must never bring Linux back after the user has left it.
struct DesktopReturn {
    enum Action { case finish, retry, window, release }
    private var attempt: UUID?

    mutating func begin() -> UUID {
        let id = UUID()
        attempt = id
        return id
    }

    mutating func cancel() { attempt = nil }

    mutating func check(_ id: UUID, step: Int, eligible: Bool, visible: Bool, windowed: Bool) -> Action {
        guard id == attempt else { return .finish }
        guard eligible, !visible else {
            cancel()
            return .finish
        }
        if step == 0 { return .retry }
        if step == 1, !windowed { return .window }
        cancel()
        return .release
    }
}

extension App {
    func verifyReturn() {
        let id = desktopReturn.begin()
        checkReturn(id, step: 0)
    }

    private func checkReturn(_ id: UUID, step: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (step == 0 ? 0.4 : 0.8)) { [weak self] in
            guard let self else { return }
            let eligible = self.launched && !self.options.background && self.guestVisible &&
                !self.stopping && !self.restarting && NSApp.isActive && !NSApp.isHidden &&
                self.settings?.isVisible != true && !self.windows.isEmpty &&
                !self.windows.values.contains { $0.isMiniaturized } && NSApp.modalWindow == nil &&
                (NSApp.keyWindow == nil || NSApp.keyWindow is ScreenWindow)
            let visible = (NSApp.keyWindow as? ScreenWindow)?.presentedOnCurrentDesktop == true
            // This fork has no runtime window-mode toggle, so a failed return
            // parks instead of trying a titled window.
            switch self.desktopReturn.check(id, step: step, eligible: eligible, visible: visible, windowed: true) {
            case .finish:
                return
            case .retry:
                self.recordDesktop(.retry)
                self.releasePointer()
                self.activateGuest(recovering: true)
            case .window, .release:
                self.recordDesktop(.unavailable)
                self.parkGuest()
                return
            }
            self.checkReturn(id, step: step + 1)
        }
    }
}

extension ScreenWindow {
    /// Move only a failed windowed return. Ordinary windowed switches
    /// should respect the user's placement on a different desktop.
    func recoverOnCurrentSpace() {
        let previous = collectionBehavior
        orderOut(nil)
        collectionBehavior.insert(.moveToActiveSpace)
        makeKeyAndOrderFront(nil)
        collectionBehavior = previous
    }
}
