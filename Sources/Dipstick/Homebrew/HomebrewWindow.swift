import AppKit
import SwiftUI

/// The Homebrew window: mrk's Brewfile and sync's drift, which was Barkeep's
/// window before Dipstick took it in.
///
/// An AppKit window, as mrk Settings' and the console's are, rather than a
/// SwiftUI scene: a scene's window and its split view write their frames
/// into the app's real defaults domain as the window opens, and
/// snapshot-prefs exports that domain. This one remembers no frame, and
/// opens centred. StatusModel gives Dipstick a Dock icon while it is open.
@MainActor
final class HomebrewWindowController: NSWindowController, NSWindowDelegate {
    private let closed: () -> Void
    private weak var status: StatusModel?

    /// Wide enough for 80 columns on the screen below the lists
    /// (HomebrewConsoleView.minimumWidth), and tall enough for the lists and
    /// the screen together.
    static let minimumSize = NSSize(width: 920, height: 640)

    /// `closed` is told once the window has gone.
    init(homebrew: HomebrewModel, status: StatusModel, closed: @escaping () -> Void) {
        self.closed = closed
        self.status = status
        let host = NSHostingController(rootView: HomebrewView(homebrew: homebrew, status: status)
            .frame(minWidth: Self.minimumSize.width, maxWidth: .infinity,
                   minHeight: Self.minimumSize.height, maxHeight: .infinity))
        host.sceneBridgingOptions = .all
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.title = "Homebrew"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.setContentSize(NSSize(width: 1120, height: 860))
        window.contentMinSize = Self.minimumSize
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    func show() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// While a command runs on the window's screen, the window stays, as
    /// the console's window does, so nothing hangs a command up half way,
    /// between a commit and its push.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let status, status.consoleInHomebrew, status.isConsoleRunning else { return true }
        status.showConsole()
        NSSound.beep()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        closed()
    }
}
