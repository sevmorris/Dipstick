import Foundation
import Observation

/// The Homebrew window: mrk's Brewfile, sync's drift, and what the window
/// runs. Barkeep's window, as its mrk mode, until Dipstick took it in.
/// StatusModel makes it the first time the window opens, and keeps it.
///
/// What runs where:
/// - sync's check, an ignore, an add or a prune while Commit and Push is off,
///   and check-picker-desc --fix run through the runner mrk Settings uses,
///   one after another in one queue, so two scripts never edit the Brewfile
///   or the description table at once. While sync rewrites the Brewfile,
///   `isWritingBrewfile` holds the window's own writes back.
/// - An add or a prune while Commit and Push is on runs in the console, so
///   the commit, the push and anything sync asks are on screen.
/// - brew itself (install, upgrade, uninstall, tap) runs in the console,
///   where a cask can ask for a password.
/// What the window runs in the console shows on the window's own screen,
/// below its lists, not in a console window. While the console runs, the
/// window waits, as mrk Settings' panes do.
@Observable @MainActor
final class HomebrewModel {
    enum Tab: String, Hashable, Sendable {
        case brewfile = "Brewfile"
        case untracked = "Untracked"
    }

    /// The key of Commit and Push Brewfile Changes in the app's defaults:
    /// Barkeep's key, in Dipstick's domain.
    static let pushKey = "pushBrewfileChanges"
    /// Barkeep's domain, where the setting was kept until Dipstick took it in.
    static let barkeepDomain = "io.github.sevmorris.Barkeep"

    let checkout: MrkCheckout
    let runner: MrkRunner
    let store: UserDefaults
    let brewfile = BrewfileViewModel()
    let untracked = UntrackedViewModel()

    var tab: Tab = .brewfile
    private(set) var candidates: [MrkCandidate] = []
    private(set) var isChecking = false
    /// A decision or check-picker-desc is running through the runner.
    private(set) var isDeciding = false
    private(set) var isWritingBrewfile = false
    /// Why the last check failed, shown in place of the Untracked list.
    private(set) var checkError: String?
    /// What the window's alert says: what sync refused, or what failed.
    var alertMessage: String?
    /// Whether the window's screen shows, below the lists: it opens for each
    /// command the window runs in the console, and stays after the command
    /// exits, until it is hidden.
    var showsConsole = false

    /// Commit and Push Brewfile Changes, on until it is turned off. With it,
    /// an add and a prune pass --push to sync, when the checkout's sync takes
    /// it, and run in the console: sync commits the Brewfile and the table,
    /// and pushes that commit when it is the one commit origin lacks. The
    /// window's other edits are not committed.
    var pushesBrewfileChanges: Bool {
        didSet { store.set(pushesBrewfileChanges, forKey: Self.pushKey) }
    }

    /// The menu bar's model, which runs the console and runs mrk-status
    /// again. A test's model can have none.
    @ObservationIgnored weak var host: StatusModel?
    @ObservationIgnored private var watcher: BrewfileWatcher?
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var fixQueued = false

    /// Whether the window asks Homebrew itself what is outdated, tapped and
    /// installed. Off in a test's model, so no test runs the real brew.
    let asksHomebrew: Bool

    /// `legacyStore` is Barkeep's domain: the first time, Commit and Push
    /// takes the value Barkeep had. nil under tests.
    init(checkout: MrkCheckout, runner: MrkRunner, store: UserDefaults = .app,
         legacyStore: UserDefaults? = nil, asksHomebrew: Bool = true) {
        self.checkout = checkout
        self.runner = runner
        self.store = store
        self.asksHomebrew = asksHomebrew
        brewfile.asksHomebrew = asksHomebrew
        if store.object(forKey: Self.pushKey) == nil,
           let barkeeps = legacyStore?.object(forKey: Self.pushKey) as? Bool {
            store.set(barkeeps, forKey: Self.pushKey)
        }
        pushesBrewfileChanges = store.object(forKey: Self.pushKey) as? Bool ?? true

        brewfile.writeGuard = { [weak self] in
            guard let self else { return nil }
            if isWritingBrewfile { return "mrk's sync is changing the Brewfile. Make the change again when it is done." }
            if isConsoleRunning { return "A command is running in the console. Make the change again when it is done." }
            return nil
        }
        brewfile.onSave = { [weak self] in self?.fixDescriptions() }
    }

    /// Why the window cannot show the Brewfile, or nil.
    var problem: String? {
        checkout.homebrewMissing().map {
            "The Homebrew window needs mrk at \(checkout.root.path), with \($0). "
                + "Set MRK_ROOT for a checkout elsewhere, or run make pull there."
        }
    }

    var isConsoleRunning: Bool { host?.isConsoleRunning ?? false }

    /// Whether the window's actions wait: a decision runs, or the console
    /// runs a command.
    var isBusy: Bool { isDeciding || isConsoleRunning }

    var additions: [MrkCandidate] { candidates.filter { $0.action == .add } }
    var prunes: [MrkCandidate] { candidates.filter { $0.action == .prune } }

    func candidate(_ action: MrkCandidate.Action, name: String, kind: PackageKind) -> MrkCandidate? {
        candidates.first { $0.action == action && $0.name == name && $0.kind == kind }
    }

    // MARK: - Reading

    /// Reads the Brewfile and sync's drift, and watches the Brewfile for
    /// changes made elsewhere.
    func load() async {
        guard problem == nil else { return }
        if watcher == nil {
            watcher = BrewfileWatcher { [weak self] in self?.reloadBrewfile() }
        }
        watcher?.start(url: checkout.brewfile)
        reloadBrewfile()
        await refreshDrift()
    }

    /// Stops watching the Brewfile: the window has closed.
    func stopWatching() {
        watcher?.stop()
    }

    func reloadBrewfile() {
        guard problem == nil else { return }
        brewfile.load(from: checkout.brewfile)
    }

    /// Reads sync's drift again with `sync --check --details`.
    func refreshDrift() async {
        await enqueue { await self.check() }
    }

    /// Reads everything again: after a command in the console, which can
    /// have changed anything the window shows, and for Refresh.
    func reloadAll() async {
        reloadBrewfile()
        await refreshDrift()
        guard asksHomebrew else { return }
        await BrewRunner.shared.invalidateAllCache()
        if let entry = brewfile.selectedEntry {
            await brewfile.loadDetail(for: entry)
        }
        if let package = untracked.selectedPackage {
            await untracked.loadDetail(for: package)
        }
    }

    // MARK: - sync's decisions

    /// Runs sync's decisions, one after another: an add, an ignore or a
    /// prune each. While Commit and Push is on, a batch of adds or prunes
    /// runs in the console with --push, when the checkout's sync takes it;
    /// the rest run through the runner. A refusal does not stop the rest,
    /// and the alert lists what sync said.
    func decide(_ commands: [MrkCommand]) async {
        guard !isBusy, !commands.isEmpty, problem == nil else { return }
        let contract = await runner.contract(for: checkout)
        let canPush = pushesBrewfileChanges
            && contract?.scripts["scripts/sync"]?.options.contains("--push") == true
        let pushing = canPush ? commands.map(Self.pushing) : commands
        if pushing.contains(where: \.writesBrewfile), canPush {
            await decideInConsole(pushing, contract: contract)
            return
        }
        isDeciding = true
        var failures: [String] = []
        await enqueue {
            for command in pushing {
                if let failure = await self.execute(command) { failures.append(failure) }
            }
            await self.check()
        }
        isDeciding = false
        if !failures.isEmpty { alertMessage = failures.joined(separator: "\n") }
        host?.mrkChanged()
    }

    /// COMMAND with --push, when it is an add or a prune.
    nonisolated static func pushing(_ command: MrkCommand) -> MrkCommand {
        switch command {
        case .syncAdd(let name, let kind, let section, _): return .syncAdd(name: name, kind: kind, section: section, push: true)
        case .syncPrune(let name, let kind, _): return .syncPrune(name: name, kind: kind, push: true)
        default: return command
        }
    }

    /// The console line for COMMANDS: each in turn, the next whatever the one
    /// before said, as the runner runs them.
    nonisolated static func consoleLine(_ commands: [MrkCommand]) -> String {
        commands.map(\.shellLine).joined(separator: "; ")
    }

    private func decideInConsole(_ commands: [MrkCommand], contract: MrkContract?) async {
        if let contract {
            let missing = Set(commands.flatMap { contract.missing($0) ?? [] }).sorted()
            if !missing.isEmpty {
                let options = missing.joined(separator: " ")
                alertMessage = contract.isNewer
                    ? "scripts/sync does not take \(options): this Dipstick is older than mrk. Choose Check for Updates… in Dipstick's menu."
                    : MrkRunner.olderMrk("scripts/sync", options, checkout)
                return
            }
        }
        await settle()
        await host?.runInConsole(Self.consoleLine(commands), inHomebrew: true)
    }

    /// Remove from Brewfile: an entry whose package is not installed is
    /// pruned by sync; any other is removed by the window itself, and the
    /// save that follows runs check-picker-desc --fix.
    func remove(_ entries: [BrewfileEntry]) async {
        let stale = entries.filter { candidate(.prune, name: $0.name, kind: $0.kind) != nil }
        let staleIDs = Set(stale.map(\.id))
        let rest = entries.filter { !staleIDs.contains($0.id) }
        if !rest.isEmpty { brewfile.remove(entries: rest, brewfileURL: checkout.brewfile) }
        if !stale.isEmpty {
            await decide(stale.map { .syncPrune(name: $0.name, kind: $0.kind, push: false) })
        }
    }

    /// After an edit the window made to the Brewfile itself: describe what
    /// has no description, delete what no entry uses, and read the drift
    /// again. A run already waiting in the queue covers every edit before it
    /// starts, so a burst of edits queues one run, not one each.
    func fixDescriptions() {
        guard !fixQueued else { return }
        fixQueued = true
        schedule {
            self.fixQueued = false
            if let failure = await self.execute(.pickerDescFix) { self.alertMessage = failure }
            await self.check()
            self.host?.mrkChanged()
        }
    }

    // MARK: - brew, in the console

    /// Runs brew commands in the console, one after another, the next whatever
    /// the one before did. Returns the last one's exit status, or nil when
    /// nothing ran. The console's exit reads the window again
    /// (`reloadAll`).
    @discardableResult
    func runBrew(_ commands: [[String]]) async -> Int32? {
        guard !isBusy, !commands.isEmpty, let host else { return nil }
        await settle()
        let line = commands.map { ShellQuote.line(["brew"] + $0) }.joined(separator: "; ")
        return await host.runInConsole(line, inHomebrew: true)
    }

    /// Adopt: try --adopt first; when the versions differ, install with
    /// --force, which then manages the app.
    func adopt(cask name: String) async {
        guard !isBusy, let host else { return }
        await settle()
        let adopt = ShellQuote.line(["brew", "install", "--adopt", "--cask", name])
        let force = ShellQuote.line(["brew", "install", "--force", "--cask", name])
        await host.runInConsole("\(adopt) || \(force)", inHomebrew: true)
    }

    nonisolated static func uninstallArguments(name: String, kind: PackageKind) -> [String] {
        kind == .cask ? ["uninstall", "--cask", name] : ["uninstall", name]
    }

    /// Uninstalls each package, the next whatever the one before did; then,
    /// with `removeFromBrewfile`, removes the entries of the ones Homebrew no
    /// longer has. A package that is still installed keeps its entry.
    func uninstall(_ packages: [(name: String, kind: PackageKind)], removeFromBrewfile: Bool) async {
        guard !packages.isEmpty else { return }
        guard await runBrew(packages.map { Self.uninstallArguments(name: $0.name, kind: $0.kind) }) != nil
        else { return }
        guard removeFromBrewfile, let prefix = try? BrewRunner.shared.prefix() else { return }
        let gone = packages.filter { !HomebrewRecord.isInstalled(name: $0.name, kind: $0.kind, prefix: prefix) }
        if gone.count < packages.count {
            let kept = packages.count - gone.count
            alertMessage = "Homebrew still has \(kept) of them installed, so \(kept == 1 ? "its entry stays" : "their entries stay") in the Brewfile."
        }
        brewfile.remove(packages: gone, brewfileURL: checkout.brewfile)
    }

    /// Remove and Keep the App Outside Homebrew: Homebrew forgets each cask
    /// (HomebrewRecord.forget), its entry goes, and the app stays where it
    /// is. A cask Homebrew could not forget keeps its entry.
    func forget(_ entries: [BrewfileEntry]) async {
        guard !isBusy else { return }
        var forgotten: [(name: String, kind: PackageKind)] = []
        var failures: [String] = []
        do {
            let caskroom = try BrewRunner.shared.prefix().appendingPathComponent("Caskroom", isDirectory: true)
            for entry in entries {
                do {
                    try HomebrewRecord.forget(cask: entry.name, caskroom: caskroom)
                    await BrewRunner.shared.invalidateCache(names: [entry.name])
                    forgotten.append((entry.name, entry.kind))
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
        } catch {
            failures.append(error.localizedDescription)
        }
        if !forgotten.isEmpty {
            brewfile.remove(packages: forgotten, brewfileURL: checkout.brewfile)
        }
        await brewfile.refreshOutdated()
        if !failures.isEmpty { alertMessage = failures.joined(separator: "\n") }
    }

    // MARK: - The queue

    /// Waits until every queued run is done.
    func settle() async {
        while let current = tail {
            await current.value
            if tail == current { break }
        }
    }

    /// Puts an operation at the end of the queue, at once: it starts when
    /// everything queued before it is done.
    @discardableResult
    private func schedule(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        tail = task
        return task
    }

    private func enqueue(_ operation: @escaping @MainActor () async -> Void) async {
        await schedule(operation).value
    }

    /// What sync would offer. By mrk's --check line contract a later sync
    /// only adds fields and words, so output with lines and not one that
    /// Dipstick reads is a sync newer than this Dipstick, not a Brewfile with
    /// nothing untracked: the Untracked list says so rather than show itself
    /// empty.
    private func check() async {
        guard problem == nil else { return }
        isChecking = true
        if untracked.formulae.isEmpty && untracked.casks.isEmpty && untracked.notInstalled.isEmpty {
            untracked.isLoading = true
        }
        defer { isChecking = false }
        do {
            let result = try await runner.run(.syncCheck, in: checkout)
            let parsed = MrkCandidate.parse(result.stdoutText)
            if parsed.isEmpty && MrkText.hasLines(result.stdoutText) {
                if case .failed(let message) = LoadPhase.unreadable(.syncCheck) { checkError = message }
            } else {
                candidates = parsed
                checkError = nil
            }
        } catch {
            checkError = error.localizedDescription
        }
        untracked.load(candidates: candidates, error: checkError)
    }

    /// Runs one command through the runner. Returns why it failed, or nil.
    private func execute(_ command: MrkCommand) async -> String? {
        isWritingBrewfile = command.writesBrewfile
        defer {
            if command.writesBrewfile { reloadBrewfile() }
            isWritingBrewfile = false
        }
        do {
            _ = try await runner.run(command, in: checkout)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
