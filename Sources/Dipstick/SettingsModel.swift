import Foundation
import Observation

/// Where a pane's last load stands.
enum LoadPhase: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case failed(String)

    /// A check printed lines and Dipstick read none of them. By mrk's --check
    /// line contract a later mrk only adds fields and words, so that is an
    /// mrk newer than this Dipstick, not a list with nothing in it.
    static func unreadable(_ command: MrkCommand) -> LoadPhase {
        .failed("Could not read \(command.script) \(command.arguments.joined(separator: " ")): "
                + "this Dipstick is older than mrk's output. Choose Check for Updates… in Dipstick's menu.")
    }
}

enum Pane: String, CaseIterable, Identifiable, Sendable {
    case preferences, defaults, loginItems, dock, defaultApps, commands
    var id: String { rawValue }

    var title: String {
        switch self {
        case .preferences: return "App Preferences"
        case .defaults: return "macOS Defaults"
        case .loginItems: return "Login Items"
        case .dock: return "Dock"
        case .defaultApps: return "Default Apps"
        case .commands: return "Commands"
        }
    }

    var symbol: String {
        switch self {
        case .preferences: return "slider.horizontal.3"
        case .defaults: return "gearshape.2"
        case .loginItems: return "power"
        case .dock: return "dock.rectangle"
        case .defaultApps: return "arrow.up.forward.app"
        case .commands: return "terminal"
        }
    }
}

/// mrk Settings, the window over mrk's lists: the checkout, the runner, and
/// one model for each pane. StatusModel makes it the first time the window
/// opens, keeps it, and runs the panes' console commands for it.
@Observable @MainActor
final class SettingsModel {
    let checkout: MrkCheckout
    let runner: MrkRunner
    let store: UserDefaults
    let prefs: PrefsModel
    let defaults: DefaultsModel
    let loginItems: LoginItemsModel
    let dock: DockModel
    let defaultApps: DefaultAppsModel
    let commands: CommandsModel

    var selection: Pane? {
        didSet { store.set(selection?.rawValue, forKey: "selectedPane") }
    }

    /// The menu bar's model, which runs the console and runs mrk-status
    /// again when a pane changes mrk. A test's model can have none.
    @ObservationIgnored weak var host: StatusModel?

    init(checkout: MrkCheckout, runner: MrkRunner, store: UserDefaults = .app,
         home: String = NSHomeDirectory()) {
        self.checkout = checkout
        self.runner = runner
        self.store = store
        prefs = PrefsModel(checkout: checkout, runner: runner)
        defaults = DefaultsModel(checkout: checkout, runner: runner, store: store)
        loginItems = LoginItemsModel(checkout: checkout, runner: runner)
        dock = DockModel(checkout: checkout, runner: runner, home: home)
        defaultApps = DefaultAppsModel(checkout: checkout, runner: runner)
        commands = CommandsModel(checkout: checkout, runner: runner, store: store)
        selection = store.string(forKey: "selectedPane").flatMap(Pane.init(rawValue:)) ?? .preferences
        // A decision changes what mrk-status reports: the Unrecorded panel's
        // uncommitted files, and the drift the panels count.
        let changed: @MainActor () -> Void = { [weak self] in self?.host?.mrkChanged() }
        defaults.changed = changed
        loginItems.changed = changed
        dock.changed = changed
        defaultApps.changed = changed
    }

    var checkoutProblem: String? {
        checkout.missing().map {
            "Dipstick needs mrk at \(checkout.root.path), with \($0). Set MRK_ROOT for a checkout elsewhere, or run make pull there."
        }
    }

    func load(_ pane: Pane) async {
        switch pane {
        case .preferences: await prefs.load()
        case .defaults: await defaults.load()
        case .loginItems: await loginItems.load()
        case .dock: await dock.load()
        case .defaultApps: await defaultApps.load()
        case .commands: await commands.load()
        }
    }

    /// Whether a switch or a login item decision is running. The menu bar's
    /// fixes wait for it, as the panes wait for the console.
    var isDeciding: Bool { defaults.busy != nil || loginItems.busy != nil || defaultApps.busy }

    /// Runs a command in Dipstick's console, which reads the command's pane
    /// again, and runs mrk-status again, once it has exited. One at a time:
    /// while one runs, this brings the console to the front instead. Not
    /// while a switch or a login item decision runs: make dock would restart
    /// the Dock while a switch's defaults.sh restarts it, and make
    /// snapshot-prefs would export a domain half changed. The panes' buttons
    /// wait for it; this holds a dialog that was open before it began
    /// (sevmorris/mrk audit 22, Z-7).
    func runInConsole(_ command: TerminalCommand) async {
        guard !isDeciding else { return }
        await host?.runInConsole(command.command, pane: command.pane)
    }

    /// Runs one of mrk-menu's commands from the Commands pane, as written
    /// (StatusModel.runCommand). Not while a switch or a login item decision
    /// runs, for the same reason as runInConsole.
    @discardableResult
    func run(_ command: CommandCatalog.Command) -> Task<Void, Never>? {
        guard !isDeciding else { return nil }
        return host?.runCommand(command)
    }
}

// MARK: - Commands

/// mrk-menu's commands, from `mrk-menu --json`, for the Commands pane. The
/// pane runs each one exactly as it is written, as mrk-menu does, and never
/// opens a pane or the Homebrew window in its place as a fix does: a row does
/// what its label says.
///
/// A command can be pinned: the pane shows it again at the top, and the menu
/// bar's Commands menu lists it. A pin is the command's name alone, looked up
/// in the list each time it is read, never a copy of its line: when mrk
/// changes what a command runs, its pin runs the new line, and when mrk drops
/// a command, its pin shows nowhere until mrk lists it again.
@Observable @MainActor
final class CommandsModel {
    /// Where the pins are kept, in the app's domain, so snapshot-prefs takes
    /// them to the next Mac with the rest of it.
    static let pinsKey = "pinnedCommands"
    /// What is pinned until the first pin or unpin: the two that a person
    /// keeping the repositories tidy runs most, the cleanups that lose no
    /// work and the look at which deployments would go.
    static let defaultPins = ["tidy-projects --apply ff,refs,worktrees,branches", "prune-deployments --dry-run"]

    let checkout: MrkCheckout
    let runner: MrkRunner
    let store: UserDefaults
    var phase: LoadPhase = .idle
    var categories: [CommandCatalog.Category] = []
    var search = ""
    /// When the list was last read, for the menu bar to read it again when
    /// it is old.
    private(set) var loadedAt: Date?
    /// The pinned commands' names, in the order they were pinned.
    private(set) var pins: [String] {
        didSet { store.set(pins, forKey: Self.pinsKey) }
    }

    init(checkout: MrkCheckout, runner: MrkRunner, store: UserDefaults = .app) {
        self.checkout = checkout
        self.runner = runner
        self.store = store
        pins = store.stringArray(forKey: Self.pinsKey) ?? Self.defaultPins
    }

    func isPinned(_ command: CommandCatalog.Command) -> Bool { pins.contains(command.name) }

    func togglePin(_ command: CommandCatalog.Command) {
        if let index = pins.firstIndex(of: command.name) {
            pins.remove(at: index)
        } else {
            pins.append(command.name)
        }
    }

    /// The pinned commands that mrk-menu lists, in its order.
    var pinned: [CommandCatalog.Command] {
        categories.flatMap(\.commands).filter(isPinned)
    }

    /// The pinned commands the search leaves, for the pane's Pinned section.
    var shownPinned: [CommandCatalog.Command] {
        shown.flatMap(\.commands).filter(isPinned)
    }

    var count: Int { categories.reduce(0) { $0 + $1.commands.count } }

    /// What the pane's title bar says under its title.
    var subtitle: String { "\(count) commands in \(categories.count) groups" }

    /// The categories, with the search applied.
    var shown: [CommandCatalog.Category] { CommandCatalog.filter(categories, search) }

    /// Reads the list. mrk-menu is built, not checked out, so a checkout that
    /// has not run make build-tools has none; one built before
    /// 2026-11-05 refuses --json, and MrkRunner says this mrk is older.
    ///
    /// `quietly` keeps a list already read on screen while it reads again,
    /// as the menu bar does each time it opens over a list that is old.
    func load(quietly: Bool = false) async {
        if !(quietly && phase == .loaded) { phase = .loading }
        defer { loadedAt = Date() }
        let tool = checkout.file(MrkCommand.menuList.script)
        guard FileManager.default.isExecutableFile(atPath: tool.path) else {
            categories = []
            phase = .failed("mrk-menu is not built in \(checkout.root.path). Run make build-tools there.")
            return
        }
        do {
            let result = try await runner.run(.menuList, in: checkout)
            switch CommandCatalog.read(result.stdout) {
            case .success(let catalog):
                categories = catalog.categories
                phase = .loaded
            case .failure(let failure):
                categories = []
                phase = .failed(failure.localizedDescription)
            }
        } catch {
            categories = []
            phase = .failed(error.localizedDescription)
        }
    }
}

// MARK: - App preferences

@Observable @MainActor
final class PrefsModel {
    let checkout: MrkCheckout
    let runner: MrkRunner
    var phase: LoadPhase = .idle
    var groups: [PrefGroup] = []
    /// What snapshot-prefs --check wrote to stderr: its progress, what it
    /// left out, and an unpushed commit when there is one.
    var log = ""

    init(checkout: MrkCheckout, runner: MrkRunner) {
        self.checkout = checkout
        self.runner = runner
    }

    var changeCount: Int { groups.reduce(0) { $0 + $1.changes.filter { $0.kind != .unread }.count } }
    var unreadCount: Int { groups.reduce(0) { $0 + $1.changes.filter { $0.kind == .unread }.count } }

    /// What the pane's title bar says under its title.
    var subtitle: String {
        var text = "\(changeCount) change(s) in \(groups.count) app(s)"
        if unreadCount > 0 { text += ", \(unreadCount) not read" }
        return text
    }

    /// What the pane says over the list, for COUNT files the run could not
    /// read. Full Disk Access holds the narrower permission to get the data
    /// of other apps, and is the one that System Settings lists.
    static func unreadMessage(_ count: Int) -> String {
        let files = count == 1 ? "1 file" : "\(count) files"
        return "snapshot-prefs could not read \(files), so a change in them is not known, and the snapshot keeps the saved copy. "
            + "Its export failed, or macOS did not let Dipstick read the app's container: "
            + "turn Dipstick on under Full Disk Access, and let macOS quit and reopen it."
    }

    func load() async {
        phase = .loading
        do {
            let result = try await runner.run(.prefsCheck, in: checkout)
            let table = AppPrefsTable.parse((try? String(contentsOf: checkout.appPrefs, encoding: .utf8)) ?? "")
            let changes = PrefChange.parse(result.stdoutText)
            groups = PrefGroup.group(changes, table: table)
            log = result.stderrText
            phase = changes.isEmpty && MrkText.hasLines(result.stdoutText) ? .unreadable(.prefsCheck) : .loaded
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}

// MARK: - macOS defaults

@Observable @MainActor
final class DefaultsModel {
    enum Filter: String, CaseIterable, Identifiable, Sendable {
        case all, unset, off
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "All keys"
            case .unset: return "Not set"
            case .off: return "Off"
            }
        }

        /// A key that is off is not "not set": make defaults leaves it as
        /// it is, on purpose.
        func shows(_ state: DefaultCheck.State) -> Bool {
            switch self {
            case .all: return true
            case .unset: return state != .set && state != .skipped
            case .off: return state == .skipped
            }
        }
    }

    let checkout: MrkCheckout
    let runner: MrkRunner
    let store: UserDefaults
    var phase: LoadPhase = .idle
    var sections: [DefaultsSection] = []
    var selectedID: String?
    /// The checkout has no docs/defaults/descriptions.tsv: an mrk from before it.
    var descriptionsMissing = false
    /// The checkout has no config/defaults-skip.tsv: an mrk from before
    /// sevmorris/mrk#130, whose defaults.sh has no options of one key.
    var skipListMissing = false
    /// The entry a switch or Apply is running for.
    var busy: String?
    var decisionError: String?
    /// Told after each switch or Apply: SettingsModel passes it on to the menu bar.
    @ObservationIgnored var changed: @MainActor () -> Void = {}

    var withTrackpad: Bool {
        didSet { store.set(withTrackpad, forKey: "defaultsWithTrackpad") }
    }
    var filter: Filter {
        didSet { store.set(filter.rawValue, forKey: "defaultsFilter") }
    }
    var search = ""

    init(checkout: MrkCheckout, runner: MrkRunner, store: UserDefaults) {
        self.checkout = checkout
        self.runner = runner
        self.store = store
        withTrackpad = store.bool(forKey: "defaultsWithTrackpad")
        filter = store.string(forKey: "defaultsFilter").flatMap(Filter.init(rawValue:)) ?? .all
    }

    var entries: [DefaultsEntry] { sections.flatMap(\.entries) }

    var selected: DefaultsEntry? {
        guard let selectedID else { return nil }
        return entries.first { $0.id == selectedID }
    }

    var counts: DefaultsCounts {
        sections.reduce(DefaultsCounts()) { $0 + $1.counts }
    }

    /// The sections, with the filter and the search applied.
    var shown: [DefaultsSection] {
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        return sections.compactMap { section in
            let entries = section.entries.filter { e in
                filter.shows(e.check.state)
                    && (needle.isEmpty || [e.title, e.check.domain, e.check.key, e.description?.category ?? ""]
                        .contains { $0.lowercased().contains(needle) })
            }
            return entries.isEmpty ? nil : DefaultsSection(name: section.name, entries: entries)
        }
    }

    /// Reads the keys. After a switch or Apply the list stays up while it
    /// reads, so it keeps its place: `showingProgress` is false.
    func load(showingProgress: Bool = true) async {
        if showingProgress || phase != .loaded { phase = .loading }
        do {
            let command = MrkCommand.defaultsCheck(withTrackpad: withTrackpad)
            let result = try await runner.run(command, in: checkout)
            let rows = DefaultsRow.parse((try? String(contentsOf: checkout.defaultsTable, encoding: .utf8)) ?? "")
            let descriptionsText = try? String(contentsOf: checkout.defaultsDescriptions, encoding: .utf8)
            descriptionsMissing = descriptionsText == nil
            skipListMissing = !FileManager.default.fileExists(atPath: checkout.defaultsSkip.path)
            let descriptions = DefaultDescription.parse(descriptionsText ?? "")
            let checks = DefaultCheck.parse(result.stdoutText)
            let joined = DefaultsEntry.join(checks: checks, rows: rows, descriptions: descriptions)
            sections = DefaultsSection.group(joined)
            if checks.isEmpty && MrkText.hasLines(result.stdoutText) {
                phase = .unreadable(command)
                return
            }
            if selected == nil {
                selectedID = (joined.first { $0.check.state.isDrift } ?? joined.first { $0.check.state != .set }
                              ?? joined.first)?.id
            }
            phase = .loaded
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Turns the entry's setting off or on, in each of its domains, then
    /// reads the keys again. Off lists them in config/defaults-skip.tsv and
    /// puts back the value each had before mrk; on takes them out and writes
    /// mrk's value. defaults.sh restarts Finder, the Dock and the menu bar
    /// when a key changed.
    func setOn(_ on: Bool, for entry: DefaultsEntry) async {
        await decide(on ? .defaultsOn(entry.keys) : .defaultsOff(entry.keys), for: entry)
    }

    /// Writes mrk's value of the entry's setting, in each of its domains.
    func apply(_ entry: DefaultsEntry) async {
        await decide(.defaultsApply(entry.keys), for: entry)
    }

    private func decide(_ command: MrkCommand, for entry: DefaultsEntry) async {
        guard busy == nil else { return }
        busy = entry.id
        selectedID = entry.id
        defer { busy = nil }
        do {
            _ = try await runner.run(command, in: checkout)
            decisionError = nil
        } catch {
            decisionError = error.localizedDescription
        }
        await load(showingProgress: false)
        changed()
    }
}

// MARK: - Login items

@Observable @MainActor
final class LoginItemsModel {
    enum Decision: Sendable { case add, ignore, remove }

    let checkout: MrkCheckout
    let runner: MrkRunner
    var phase: LoadPhase = .idle
    var rows: [LoginItemRow] = []
    /// The name a decision is running for.
    var busy: String?
    var decisionError: String?
    /// Told after each decision: SettingsModel passes it on to the menu bar.
    @ObservationIgnored var changed: @MainActor () -> Void = {}

    init(checkout: MrkCheckout, runner: MrkRunner) {
        self.checkout = checkout
        self.runner = runner
    }

    /// sync-login-items --check exits 1 with no line when System Events
    /// fails or returns no login items. It refuses rather than show every
    /// tracked app as stale, and Dipstick says why, since the usual cause is
    /// Automation access that Dipstick does not have.
    static func refusalMessage(_ detail: String) -> String {
        var text = "sync-login-items could not read the login items from System Events, so it compared nothing."
        if !detail.isEmpty { text += " It said: \(detail)" }
        text += " Allow Dipstick to control System Events in System Settings → Privacy & Security → Automation,"
            + " then refresh. If this Mac really has no login items, edit config/login-items.txt by hand."
        return text
    }

    func load() async {
        phase = .loading
        do {
            let result = try await runner.run(.loginItemsCheck, in: checkout)
            let tracked = LoginItemRow.tracked(
                in: (try? String(contentsOf: checkout.loginItems, encoding: .utf8)) ?? "")
            let offers = LoginItemOffer.parse(result.stdoutText)
            rows = LoginItemRow.rows(tracked: tracked, offers: offers)
            phase = offers.isEmpty && MrkText.hasLines(result.stdoutText) ? .unreadable(.loginItemsCheck) : .loaded
        } catch let error as MrkError where error.status == 1 {
            rows = []
            if case .failed(_, _, let message) = error {
                // Exit 1 is also a bad line in config/login-items.txt, a file
                // it cannot read, or another run holding the list's lock.
                // Automation is the advice only when System Events failed.
                let systemEvents = message.contains("System Events") || message.contains("osascript")
                phase = .failed(systemEvents ? Self.refusalMessage(message) : message)
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func decide(_ decision: Decision, _ row: LoginItemRow) async {
        let command: MrkCommand
        switch decision {
        case .add: command = .loginItemsAdd(row.name)
        case .ignore: command = .loginItemsIgnore(row.name)
        case .remove: command = .loginItemsRemove(row.name)
        }
        // Set before the first await, as the Defaults pane's decide does: two
        // clicks before the first task ran both reached sync-login-items.
        guard busy == nil else { return }
        busy = row.name
        defer { busy = nil }
        do {
            _ = try await runner.run(command, in: checkout)
            decisionError = nil
        } catch {
            decisionError = error.localizedDescription
        }
        await load()
        changed()
    }
}

// MARK: - Dock

@Observable @MainActor
final class DockModel {
    let checkout: MrkCheckout
    let runner: MrkRunner
    let home: String
    var phase: LoadPhase = .idle
    var list = DockList(header: [], items: [], trailer: [])
    /// line → what dock-setup --check says of it.
    var checks: [String: DockCheck] = [:]
    /// What the Dock has and the list does not, in the Dock's order: make
    /// dock deletes these.
    var unlisted: [UnlistedDockItem] = []
    var editError: String?
    /// Told after each edit of config/dock.txt: SettingsModel passes it on to
    /// the menu bar.
    @ObservationIgnored var changed: @MainActor () -> Void = {}
    /// The file as Dipstick last read or wrote it.
    private var loadedText: String?

    init(checkout: MrkCheckout, runner: MrkRunner, home: String) {
        self.checkout = checkout
        self.runner = runner
        self.home = home
    }

    func load() async {
        phase = .loading
        do {
            let text = try String(contentsOf: checkout.dockList, encoding: .utf8)
            list = DockList.parse(text)
            loadedText = text
        } catch {
            phase = .failed("Could not read config/dock.txt: \(error.localizedDescription)")
            return
        }
        await check()
    }

    /// What dock-setup says of each item, and whether it takes the list.
    func check() async {
        do {
            let result = try await runner.run(.dockCheck, in: checkout)
            // Unlisted lines have no line in the file, so they stay out of
            // the dictionary, which is keyed by it.
            let listed = DockCheck.parse(result.stdoutText)
            checks = Dictionary(listed.map { ($0.line, $0) }, uniquingKeysWith: { first, _ in first })
            unlisted = UnlistedDockItem.parse(result.stdoutText)
            phase = listed.isEmpty && unlisted.isEmpty && MrkText.hasLines(result.stdoutText)
                ? .unreadable(.dockCheck) : .loaded
        } catch let error as MrkError where error.status == 1 {
            checks = [:]
            unlisted = []
            phase = .failed("dock-setup refuses config/dock.txt: \(error.localizedDescription)")
        } catch {
            checks = [:]
            unlisted = []
            phase = .failed(error.localizedDescription)
        }
    }

    func moveApps(fromOffsets source: IndexSet, toOffset destination: Int) async {
        await edit { $0.moveApps(fromOffsets: source, toOffset: destination) }
    }

    func add(_ url: URL) async {
        let line = DockList.line(for: url, home: home)
        await edit { try $0.add(line) }
    }

    /// Lists an item the Dock has, so make dock keeps it.
    func add(_ item: UnlistedDockItem) async {
        await add(URL(fileURLWithPath: item.path))
    }

    func remove(_ line: String) async {
        await edit { $0.remove(line) }
    }

    /// Applies one edit and writes the file. When the file changed on disk
    /// since Dipstick read it, Dipstick reads it again and makes no edit, so
    /// it never writes over a change it has not shown.
    private func edit(_ change: (inout DockList) throws -> Void) async {
        let onDisk = try? String(contentsOf: checkout.dockList, encoding: .utf8)
        guard onDisk == loadedText else {
            editError = "config/dock.txt changed on disk. Dipstick read it again; make the change again."
            await load()
            return
        }
        var next = list
        do {
            try change(&next)
            guard next != list else { return }
            try next.write(to: checkout.dockList)
            list = next
            loadedText = next.text
            editError = nil
        } catch {
            editError = error.localizedDescription
            return
        }
        changed()
        await check()
    }
}

// MARK: - Default apps

/// config/default-apps.tsv, the app that opens each file type and URL scheme,
/// against this Mac, from `default-apps --check`. Snapshot records the types
/// given to an app by hand, through default-apps' own flag; Apply runs
/// `default-apps --apply` in the console, where macOS asks about each type.
@Observable @MainActor
final class DefaultAppsModel {
    let checkout: MrkCheckout
    let runner: MrkRunner
    var phase: LoadPhase = .idle
    var checks: [DefaultAppCheck] = []
    /// Whether default-apps --snapshot is running.
    var busy = false
    var decisionError: String?
    /// What the last snapshot wrote to stderr: each change it made.
    var snapshotLog = ""
    /// Told after each snapshot: SettingsModel passes it on to the menu bar.
    @ObservationIgnored var changed: @MainActor () -> Void = {}

    init(checkout: MrkCheckout, runner: MrkRunner) {
        self.checkout = checkout
        self.runner = runner
    }

    var groups: [DefaultAppGroup] { DefaultAppGroup.group(checks) }
    var counts: DefaultAppCounts { DefaultAppCounts(checks) }

    /// What the pane's title bar says under its title.
    var subtitle: String {
        let c = counts
        var text = "\(c.set) set"
        if c.differs > 0 { text += " · \(c.differs) in another app" }
        if c.none > 0 { text += " · \(c.none) in no app" }
        if c.noApp > 0 { text += " · \(c.noApp) waiting" }
        if c.unknown > 0 { text += " · \(c.unknown) unknown" }
        return text
    }

    /// Reads the types. An mrk from before default-apps has no script, and
    /// the pane says to pull rather than that the script could not start.
    func load() async {
        let command = MrkCommand.defaultAppsCheck
        guard FileManager.default.isExecutableFile(atPath: checkout.file(command.script).path) else {
            checks = []
            phase = .failed("\(command.script) is not in this mrk: it is older than Dipstick. "
                            + "Run make pull in \(checkout.root.path).")
            return
        }
        if phase != .loaded { phase = .loading }
        do {
            let result = try await runner.run(command, in: checkout)
            checks = DefaultAppCheck.parse(result.stdoutText)
            phase = checks.isEmpty && MrkText.hasLines(result.stdoutText) ? .unreadable(command) : .loaded
        } catch let error as MrkError where error.status == 1 {
            checks = []
            phase = .failed("default-apps refuses config/default-apps.tsv: \(error.localizedDescription)")
        } catch {
            checks = []
            phase = .failed(error.localizedDescription)
        }
    }

    /// Records in config/default-apps.tsv each type given to an app by hand,
    /// then reads the types again. It commits nothing; mrk-push does.
    func snapshot() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await runner.run(.defaultAppsSnapshot, in: checkout)
            snapshotLog = Self.changes(in: result.stderrText)
            decisionError = nil
        } catch {
            decisionError = error.localizedDescription
        }
        await load()
        changed()
    }

    /// The lines of a snapshot's stderr that say what it changed, or that it
    /// had nothing to change, with mrk's marks and colours taken off.
    static func changes(in stderr: String) -> String {
        stderr.split(separator: "\n").map { MrkRunner.lastLine(of: String($0)) }
            .filter { $0.hasPrefix("Add: ") || $0.hasPrefix("Change: ") || $0.contains("change(s) in config/default-apps.tsv")
                || $0.hasPrefix("The list has each type") }
            .joined(separator: "\n")
    }
}
