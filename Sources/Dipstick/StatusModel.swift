import AppKit
import Observation

/// What the menu bar shows: the last report, the last failure, and when; the
/// command running in the console; and mrk Settings, the window over mrk's
/// lists, and the Homebrew window, over the Brewfile, once each has opened.
@Observable @MainActor
final class StatusModel {
    typealias EnvironmentProvider = @Sendable () async -> [String: String]

    private(set) var report: StatusReport?
    /// Why the last refresh produced no report. The report before it, if any,
    /// stays on screen under the message.
    private(set) var error: StatusError?
    private(set) var isRefreshing = false
    private(set) var lastRefreshed: Date?
    /// A newer Dipstick, found by the quiet check. The footer offers it.
    private(set) var availableUpdate: AvailableUpdate?
    /// The command in the console, running or exited, until its window closes.
    private(set) var console: ConsoleSession?
    /// Whether `console` runs on the Homebrew window's screen rather than in
    /// a console window of its own: a command that window started.
    private(set) var consoleInHomebrew = false
    /// mrk Settings' model: made the first time the window opens, and kept,
    /// so each pane keeps what it read.
    private(set) var settings: SettingsModel?
    /// The Homebrew window's model: made the first time the window opens,
    /// and kept.
    private(set) var homebrew: HomebrewModel?
    /// Runs mrk's scripts for mrk Settings, and keeps each checkout's
    /// contract.
    @ObservationIgnored private(set) lazy var runner = MrkRunner(environment: { [weak self] in
        await self?.resolvedEnvironment() ?? [:]
    })

    let home: String
    private var environment: [String: String]?
    private let environmentProvider: EnvironmentProvider
    /// Whether a fix in the console gets a window. A test's model has none,
    /// and reads `console`.
    private let opensWindows: Bool
    @ObservationIgnored private var consoleWindow: ConsoleWindowController?
    @ObservationIgnored private var settingsWindow: SettingsWindowController?
    @ObservationIgnored private var homebrewWindow: HomebrewWindowController?
    /// Where the settings window keeps what it stores: the app's own store,
    /// unless a test gives its own.
    private let settingsStore: UserDefaults
    /// Asks before a command of the Commands pane runs, and returns what was
    /// typed ("" with nothing to type), or nil for Cancel: an alert, unless a
    /// test gives its own answer.
    private let confirmCommand: CommandConfirmer
    /// Set when a fix ends while mrk-status runs. That run read mrk as it
    /// was, so it goes round again.
    @ObservationIgnored private var changedDuringRefresh = false
    private var started = false

    /// mrk-status costs about a second, and nothing it checks changes by the
    /// minute: a fetch, a push, a Time Machine backup. A fix run in the
    /// console runs it again as soon as the fix ends.
    static let interval: Duration = .seconds(30 * 60)
    /// Opening the menu refreshes a report older than this.
    static let staleAfter: TimeInterval = 120
    /// The quiet update check runs at launch and then this often. A menu bar
    /// app runs from login to shutdown, so a check at launch alone could be
    /// weeks old. The schedule lives in this process, and needs no throttle
    /// date in UserDefaults.
    static let updateInterval: Duration = .seconds(24 * 60 * 60)

    /// `environment` is what mrk-status and the console run with: the login
    /// shell's, unless a test gives its own.
    init(home: String = NSHomeDirectory(), opensWindows: Bool = true,
         environment: EnvironmentProvider? = nil, settingsStore: UserDefaults = .app,
         confirmCommand: @escaping CommandConfirmer = StatusModel.askToRun) {
        self.home = home
        self.opensWindows = opensWindows
        self.settingsStore = settingsStore
        self.environmentProvider = environment ?? { await Self.loginShellEnvironment(home: home) }
        self.confirmCommand = confirmCommand
    }

    typealias CommandConfirmer = @MainActor (_ command: CommandCatalog.Command, _ directory: String) -> String?

    /// What a terminal window on this Mac has, or Dipstick's own environment
    /// with the usual PATH when the shell cannot be asked.
    nonisolated static func loginShellEnvironment(home: String) async -> [String: String] {
        let own = ProcessInfo.processInfo.environment
        var env = await ShellEnvironment.capture()
            ?? ShellEnvironment.fallback(base: own, home: home)
        // Dipstick's own launch environment can name a test build.
        if let override = own["DIPSTICK_MRK_STATUS"] {
            env["DIPSTICK_MRK_STATUS"] = override
        }
        return env
    }

    /// The checkout mrk-status reports on, where a fix runs, and the one mrk
    /// Settings reads: MRK_ROOT as the login shell sets it, or ~/mrk.
    var checkout: MrkCheckout { .resolve(environment: environment ?? [:], home: home) }

    var repoRoot: String { checkout.root.path }

    /// The menu bar icon. A report that could not be read is its own state,
    /// apart from a report that says something is wrong.
    var symbolName: String { symbolName(for: report?.severity) }

    /// The icon in the menu bar itself, which outdated Homebrew packages alone
    /// do not turn into a warning (`StatusReport.menuBarSeverity`).
    var menuBarSymbolName: String { symbolName(for: report?.menuBarSeverity) }

    private func symbolName(for severity: Severity?) -> String {
        if error != nil, report == nil { return "questionmark.circle" }
        switch severity {
        case nil: return "gauge.with.dots.needle.bottom.50percent"
        case .ok, .info: return "checkmark.circle"
        case .warn: return "exclamationmark.triangle"
        case .error: return "xmark.octagon"
        }
    }

    func start() {
        guard !started else { return }
        started = true
        Task {
            while true {
                await refresh()
                try? await Task.sleep(for: Self.interval)
            }
        }
        Task {
            while true {
                await checkForUpdates(quietly: true)
                try? await Task.sleep(for: Self.updateInterval)
            }
        }
    }

    func refreshIfStale() {
        if let lastRefreshed, Date().timeIntervalSince(lastRefreshed) < Self.staleAfter { return }
        Task { await refresh() }
    }

    /// Runs mrk-status. `reloadEnvironment` asks the shell again, for after an
    /// edit to .zshrc or a fix that changed PATH.
    func refresh(reloadEnvironment: Bool = false) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        var reload = reloadEnvironment
        repeat {
            changedDuringRefresh = false
            if environment == nil || reload {
                environment = await environmentProvider()
                await runner.forgetEnvironment()
            }
            switch await StatusRunner.fetch(environment: environment ?? [:], home: home) {
            case .success(let fresh):
                report = fresh
                error = nil
            case .failure(let failure):
                error = failure
            }
            lastRefreshed = Date()
            reload = true
        } while changedDuringRefresh
    }

    /// Runs mrk-status again after a fix, which can change anything it reads,
    /// PATH included. A run already going started before the fix ended, so it
    /// goes round once more instead.
    func refreshAfterFix() async {
        if isRefreshing {
            changedDuringRefresh = true
        } else {
            await refresh(reloadEnvironment: true)
        }
    }

    func resolvedEnvironment() async -> [String: String] {
        if let environment { return environment }
        let env = await environmentProvider()
        environment = env
        return env
    }

    /// Runs `command` in the checkout, as the TUI's `f` does, in Dipstick's
    /// console: the fixes that draw a full screen too, mrk-menu and the
    /// pickers of sync, sync-login-items and brew, since the console is a
    /// terminal that draws one. A fix asks first, as `f` does. A fix that a
    /// pane of mrk Settings makes instead (FixRoute) opens that pane: it
    /// shows what the fix would change, and runs nothing until asked. So does
    /// the fix for a package the Brewfile lacks, `make sync`
    /// (`FixRoute.opensHomebrew`): it opens the Homebrew window's Untracked
    /// list, which adds, adopts or ignores each package with sync.
    func run(_ command: String, confirm: Bool = true) {
        if FixRoute.opensHomebrew(command) {
            openHomebrew(.untracked)
            return
        }
        if let route = FixRoute.route(for: command) {
            openSettings(route.pane, withTrackpad: route.withTrackpad)
            return
        }
        NSApp.activate()
        if confirm {
            let alert = NSAlert()
            alert.messageText = "Run this in Dipstick's console?"
            alert.informativeText = "\(command)\n\nin \(tilde(repoRoot))"
            alert.addButton(withTitle: "Run")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task { await runInConsole(command) }
    }

    /// Runs one of mrk-menu's commands, from the Commands pane, exactly as it
    /// is written, as mrk-menu does, in the console. mrk-menu --json marks
    /// some `terminal`, for a program that cannot draw a full screen; the
    /// console draws one, and runs them all. Unlike `run`, it never opens a
    /// pane or the Homebrew window in its place, so a row does what its label
    /// says. It
    /// asks first, and a command with a word to type runs only when that
    /// word was typed. The task ends when the command has exited.
    @discardableResult
    func runCommand(_ command: CommandCatalog.Command) -> Task<Void, Never>? {
        guard let typed = confirmCommand(command, tilde(repoRoot)) else { return nil }
        guard command.typeToConfirm.isEmpty || typed == command.typeToConfirm else {
            NSSound.beep()
            return nil
        }
        return Task { await runInConsole(command.command) }
    }

    /// The alert before a command of the Commands pane runs: the command,
    /// where it runs, and a field for the word when it has one, as mrk-menu
    /// asks for nuke-mrk. What was typed, or nil for Cancel.
    static func askToRun(_ command: CommandCatalog.Command, directory: String) -> String? {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Run this in Dipstick's console?"
        var info = "\(command.command)\n\nin \(directory)\n\n\(command.description)"
        var field: NSTextField?
        if !command.typeToConfirm.isEmpty {
            alert.alertStyle = .critical
            info += "\n\nType \(command.typeToConfirm) to run it. Anything else cancels."
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            input.placeholderString = command.typeToConfirm
            alert.accessoryView = input
            field = input
        }
        alert.informativeText = info
        alert.addButton(withTitle: "Run")
        alert.addButton(withTitle: "Cancel")
        if let field { alert.window.initialFirstResponder = field }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field?.stringValue ?? ""
    }

    /// Whether a command is running in the console. Dipstick does not quit
    /// then, and the fix buttons that would use the console wait, as do the
    /// panes of mrk Settings.
    var isConsoleRunning: Bool { console?.isRunning == true }

    /// Whether a fix that runs in the console must wait: one is running
    /// there, or a pane or the Homebrew window is running one of its
    /// decisions.
    var isBusy: Bool {
        isConsoleRunning || settings?.isDeciding == true || homebrew?.isDeciding == true
    }

    /// Runs a command in the console, in the checkout, and runs mrk-status
    /// again once it has exited, after reading `pane` again when a pane
    /// started it, and the Homebrew window when it is open. One at a time:
    /// while one runs, this brings it to the front instead. One that has
    /// exited gives way. Returns the command's exit status, or nil when it
    /// did not run or did not exit.
    ///
    /// `inHomebrew`: the Homebrew window started it, and shows it on its own
    /// screen, below its lists, with no console window. A run is on one
    /// screen only, since the terminal is as many characters as the screen
    /// showing it holds.
    @discardableResult
    func runInConsole(_ command: String, pane: Pane? = nil, inHomebrew: Bool = false) async -> Int32? {
        if isConsoleRunning {
            showConsole()
            return nil
        }
        closeConsole()
        let session = ConsoleSession(command: command, pane: pane)
        console = session
        consoleInHomebrew = inHomebrew
        var window: ConsoleWindowController?
        if inHomebrew {
            homebrew?.showsConsole = true
            if opensWindows, let homebrew {
                showHomebrewWindow(homebrew)
                // As for the console's window: the screen says its size once
                // SwiftUI has drawn it, so the command starts at that size.
                await Task.yield()
                homebrewWindow?.window?.layoutIfNeeded()
                await Task.yield()
            }
        } else if opensWindows {
            window = ConsoleWindowController(
                session: session,
                close: { [weak self] in self?.closeConsole() },
                closed: { [weak self, weak session] in
                    if let session { self?.consoleDidClose(session) }
                })
            consoleWindow = window
            window?.show()
            updateDockPresence()
            // The screen says how many characters it holds once it is laid
            // out, on the next turn of the main queue, so the command starts
            // at that size rather than at 80 × 24 and a resize.
            window?.window?.layoutIfNeeded()
            await Task.yield()
        }
        let shell = await resolvedEnvironment()
        await session.run(environment: Self.consoleEnvironment(shell, root: repoRoot), directory: repoRoot)
        window?.commandChanged()
        guard case .exited(let status) = session.state else { return nil }
        // A command can change what any pane shows, so the pane on screen
        // reads mrk again too, and so does the Homebrew window.
        if let settings, let shown = pane ?? (settingsWindow != nil ? settings.selection : nil) {
            await settings.load(shown)
        }
        if let homebrew, homebrewWindow != nil || !opensWindows {
            await homebrew.reloadAll()
        }
        await refreshAfterFix()
        return status
    }

    /// A pane changed mrk: a switch, a login item decision, or an edit of
    /// config/dock.txt. mrk-status reads it again.
    func mrkChanged() {
        Task { await refreshAfterFix() }
    }

    /// Brings the console's window to the front, or the Homebrew window,
    /// with its screen showing, for a run there.
    func showConsole() {
        if consoleInHomebrew, let homebrew {
            homebrew.showsConsole = true
            if opensWindows { showHomebrewWindow(homebrew) }
        } else {
            consoleWindow?.show()
        }
    }

    /// Closes the console once its command has exited.
    func closeConsole() {
        guard let console, !console.isRunning else { return }
        let window = consoleWindow
        consoleWindow = nil
        self.console = nil
        consoleInHomebrew = false
        window?.close()
        updateDockPresence()
    }

    /// The console's window, for `--snapshot` to draw.
    var consoleWindowForSnapshot: NSWindow? { consoleWindow?.window }

    /// The console's window has gone, by Done or by its close button.
    private func consoleDidClose(_ session: ConsoleSession) {
        guard console === session else { return }
        consoleWindow = nil
        console = nil
        consoleInHomebrew = false
        updateDockPresence()
    }

    // MARK: - mrk Settings

    /// mrk Settings' model, made the first time it is asked for, over the
    /// checkout the login shell names. Its scripts run with this model's
    /// environment, and its console commands run in this model's console.
    func settingsModel() async -> SettingsModel {
        if let settings { return settings }
        _ = await resolvedEnvironment()
        // Asked again: another call can have made it while the shell answered.
        if let settings { return settings }
        let made = SettingsModel(checkout: checkout, runner: runner, store: settingsStore, home: home)
        made.host = self
        settings = made
        return made
    }

    /// Opens mrk Settings, at `pane` when given, and reads the pane it shows:
    /// what a pane read when it was last open can be old. `withTrackpad`
    /// turns the Defaults pane's trackpad keys on, for make trackpad's fix.
    /// The task ends once the pane has read mrk.
    @discardableResult
    func openSettings(_ pane: Pane? = nil, withTrackpad: Bool = false) -> Task<Void, Never> {
        Task {
            let settings = await settingsModel()
            if let pane { settings.selection = pane }
            if withTrackpad { settings.defaults.withTrackpad = true }
            if opensWindows { showSettingsWindow(settings) }
            await settings.load(settings.selection ?? .preferences)
        }
    }

    private func showSettingsWindow(_ settings: SettingsModel) {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(
                settings: settings, status: self,
                closed: { [weak self] in self?.settingsDidClose() })
        }
        settingsWindow?.show()
        updateDockPresence()
    }

    // MARK: - Homebrew

    /// The Homebrew window's model, made the first time it is asked for, over
    /// the checkout the login shell names. The first time, Commit and Push
    /// takes Barkeep's value, from Barkeep's domain, unless a test or the
    /// snapshot gives its own store.
    func homebrewModel() async -> HomebrewModel {
        if let homebrew { return homebrew }
        _ = await resolvedEnvironment()
        if let homebrew { return homebrew }
        let legacy = settingsStore === UserDefaults.standard
            ? UserDefaults(suiteName: HomebrewModel.barkeepDomain) : nil
        // A model with no windows is a test's: it never asks the real brew.
        let made = HomebrewModel(checkout: checkout, runner: runner, store: settingsStore,
                                 legacyStore: legacy, asksHomebrew: opensWindows)
        made.host = self
        homebrew = made
        return made
    }

    /// Opens the Homebrew window, at `tab` when given, and reads the Brewfile
    /// and sync's drift: what the window read when it was last open can be
    /// old. The task ends once it has read them.
    @discardableResult
    func openHomebrew(_ tab: HomebrewModel.Tab? = nil) -> Task<Void, Never> {
        Task {
            let homebrew = await homebrewModel()
            if let tab { homebrew.tab = tab }
            if opensWindows { showHomebrewWindow(homebrew) }
            await homebrew.load()
        }
    }

    private func showHomebrewWindow(_ homebrew: HomebrewModel) {
        if homebrewWindow == nil {
            homebrewWindow = HomebrewWindowController(
                homebrew: homebrew, status: self,
                closed: { [weak self] in self?.homebrewDidClose() })
        }
        homebrewWindow?.show()
        updateDockPresence()
    }

    /// The Homebrew window, for `--snapshot` to draw.
    var homebrewWindowForSnapshot: NSWindow? { homebrewWindow?.window }

    func closeHomebrew() {
        homebrewWindow?.close()
    }

    private func homebrewDidClose() {
        homebrewWindow = nil
        homebrew?.stopWatching()
        // A run on its screen has exited, or the window would not have
        // closed; its screen goes with the window.
        if consoleInHomebrew { closeConsole() }
        updateDockPresence()
    }

    // MARK: - Pinned commands

    /// The commands pinned in the Commands pane, for the menu bar's Commands
    /// menu: none until mrk-menu's list has been read.
    var pinnedCommands: [CommandCatalog.Command] { settings?.commands.pinned ?? [] }

    /// Where reading mrk-menu's list stands, for the Commands menu to say why
    /// it lists no pinned command.
    var commandsPhase: LoadPhase { settings?.commands.phase ?? .idle }

    /// Reads mrk-menu's list for the Commands menu when it has not been read
    /// in the last `staleAfter` seconds, as opening the menu bar's window
    /// runs mrk-status: a pin names a command, and the line it runs is
    /// whatever mrk-menu lists for it now. A list already read stays on
    /// screen while it reads again.
    func refreshCommandsIfStale() {
        Task {
            let commands = await settingsModel().commands
            if commands.phase.isLoading { return }
            if let loadedAt = commands.loadedAt, Date().timeIntervalSince(loadedAt) < Self.staleAfter { return }
            await commands.load(quietly: true)
        }
    }

    /// Runs a pinned command from the menu bar, as its row in the Commands
    /// pane runs it.
    @discardableResult
    func runPinned(_ command: CommandCatalog.Command) -> Task<Void, Never>? {
        settings?.run(command)
    }

    /// mrk Settings' window, for `--snapshot` to draw.
    var settingsWindowForSnapshot: NSWindow? { settingsWindow?.window }

    func closeSettings() {
        settingsWindow?.close()
    }

    private func settingsDidClose() {
        settingsWindow = nil
        updateDockPresence()
    }

    /// Refresh, from the menu bar's menu: mrk-status, the pane mrk Settings
    /// shows, and the Homebrew window.
    func refreshAll() async {
        if let settings, settingsWindow != nil {
            await settings.load(settings.selection ?? .preferences)
        }
        if let homebrew, homebrewWindow != nil {
            await homebrew.reloadAll()
        }
        await refresh(reloadEnvironment: true)
    }

    /// Dipstick has a Dock icon while it has a window open, mrk Settings, the
    /// Homebrew window or the console, and none when only its menu bar icon
    /// is left. A window
    /// with no Dock icon is lost behind another app's, and the app menu, with
    /// Check for Updates… and Refresh, shows only for an app in the Dock.
    private func updateDockPresence() {
        guard opensWindows else { return }
        let policy: NSApplication.ActivationPolicy =
            settingsWindow != nil || homebrewWindow != nil || consoleWindow != nil ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if policy == .regular { NSApp.activate() }
    }

    /// The environment of a command in the console: the login shell's, as a
    /// terminal window has it, with MRK_ROOT, on a terminal that draws what
    /// xterm-256color promises (TerminalScreen).
    static func consoleEnvironment(_ shell: [String: String], root: String) -> [String: String] {
        var env = shell
        env["MRK_ROOT"] = root
        env["TERM"] = "xterm-256color"
        // What the login shell knew of a terminal it was started from, if
        // any, is not this terminal.
        for name in ["TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID", "COLORTERM"] {
            env[name] = nil
        }
        // A pager would wait for keys the console does not send.
        env["PAGER"] = "cat"
        env["GIT_PAGER"] = "cat"
        // brew asks before an upgrade, install or reinstall that takes in
        // more than the packages named, and before every upgrade that names
        // none, as make update's does. The click that ran the command was
        // the answer. brew still asks about an untap or a cleanup.
        env["HOMEBREW_NO_ASK"] = "1"
        // The terminal's size is the terminal's to say.
        env["COLUMNS"] = nil
        env["LINES"] = nil
        return env
    }

    /// Asks GitHub for a newer Dipstick. Check for Updates… says what it found
    /// in an alert. The quiet check at launch and each day after says nothing:
    /// it only sets availableUpdate for the footer, since an alert from a menu
    /// bar app at login would land on top of whatever else was opening.
    func checkForUpdates(quietly: Bool = false) async {
        let result = await UpdateChecker.shared.check()

        switch result {
        case .available(let update):
            availableUpdate = update
        case .upToDate, .needsNewerMacOS:
            availableUpdate = nil
        case .error:
            // A failed check says nothing about what was found before.
            break
        }
        guard !quietly else { return }
        if SelfUpdateFlow.bringForward() { return }

        NSApp.activate()
        let alert = NSAlert()
        switch result {
        case .upToDate(let version):
            alert.messageText = "You're up to date"
            alert.informativeText = "Dipstick \(version) is the latest version."
            alert.addButton(withTitle: "OK")
            alert.runModal()

        case .available(let update):
            await SelfUpdateFlow.offer(SelfUpdatePrompt(appName: "Dipstick", version: update.version,
                                                        downloadURL: update.downloadURL, releaseURL: update.releaseURL,
                                                        isBusy: { [self] in isConsoleRunning },
                                                        busyMessage: "Dipstick can update when the console's command has finished."),
                                       silent: false)

        case .needsNewerMacOS(let version, let minimum, let installed):
            alert.messageText = "Dipstick \(version) needs macOS \(minimum)"
            alert.informativeText = "This Mac has macOS \(UpdateChecker.describe(ProcessInfo.processInfo.operatingSystemVersion)), "
                + "so Dipstick \(installed) is the newest version it can run."
            alert.addButton(withTitle: "OK")
            alert.runModal()

        case .error(let message):
            alert.messageText = "Update Check Failed"
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    func tilde(_ path: String) -> String {
        path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
