import Foundation

// mrk Settings and the Homebrew window, Dipstick's windows, are windows over
// mrk's own scripts. They read the lists in config/ and the Brewfile, and ask
// the scripts' check modes what they find, and every decision goes back
// through a script's own flag: sync-login-items --add, --remove and --ignore,
// defaults.sh --skip, --unskip, --key and --revert, default-apps --snapshot,
// and sync --add, --ignore and --prune. Two files Dipstick writes itself:
// config/dock.txt, the plain list dock-setup reads, and the Brewfile, for the
// edits sync has no option for (moving an entry, a section's name, removing
// an installed package), each followed by check-picker-desc --fix. What
// changes the Mac (make defaults, make dock, default-apps --apply, brew) or
// commits and pushes (make snapshot-prefs, sync --push) runs in Dipstick's
// console, on a terminal of its own, with its own prompts and output in view.
// Dipstick commits nothing itself: sync --push, which the Homebrew window's
// Commit and Push setting passes, commits with sync's own gates, and
// otherwise mrk-push and pushall do it, with their secret scan, while the
// Unrecorded panel shows what is waiting. mrk Settings was Gearbox, and the
// Homebrew window Barkeep, each an app of its own until Dipstick took it in.

/// An mrk checkout: ~/mrk, or the one MRK_ROOT names, as mrk-status reads it.
struct MrkCheckout: Equatable, Sendable {
    let root: URL

    static func resolve(environment: [String: String], home: String) -> MrkCheckout {
        if let root = environment["MRK_ROOT"], !root.isEmpty {
            return MrkCheckout(root: URL(fileURLWithPath: root, isDirectory: true))
        }
        return MrkCheckout(root: URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("mrk", isDirectory: true))
    }

    func file(_ path: String) -> URL { root.appendingPathComponent(path) }

    var defaultsTable: URL        { file("config/defaults.tsv") }
    var defaultsDescriptions: URL { file("docs/defaults/descriptions.tsv") }
    var defaultsSkip: URL         { file("config/defaults-skip.tsv") }
    var appPrefs: URL             { file("config/app-prefs.tsv") }
    var loginItems: URL           { file("config/login-items.txt") }
    var dockList: URL             { file("config/dock.txt") }
    var defaultApps: URL          { file("config/default-apps.tsv") }

    /// The scripts the panes run. A checkout without them is too old for
    /// Dipstick, or no checkout at all. scripts/default-apps is not one: it
    /// came with mrk on 2026-11-25 (sevmorris/mrk#175), and an mrk from before
    /// it keeps every other pane; the Default Apps pane says to pull.
    static let scripts = ["scripts/snapshot-prefs", "scripts/defaults.sh",
                          "scripts/sync-login-items", "scripts/dock-setup"]

    /// The first script the panes run and cannot find, or nil. A file a pane
    /// reads is that pane's concern: an mrk older than Dipstick lacks some,
    /// and the other panes still work.
    func missing(fileManager: FileManager = .default) -> String? {
        Self.scripts.first { !fileManager.isExecutableFile(atPath: file($0).path) }
    }
}

/// One run of one of mrk's scripts, in the checkout, that changes nothing but
/// what its flag asks for. Each is a check mode or a decision documented in
/// BIN-1 (docs/bin/mrk-usage.html).
enum MrkCommand: Equatable, Sendable {
    /// The commit a snapshot would make: FILE, KEY, added|deleted|changed.
    case prefsCheck
    /// Each key of config/defaults.tsv against this Mac.
    case defaultsCheck(withTrackpad: Bool)
    /// Turn keys off: list them in config/defaults-skip.tsv, so make defaults
    /// passes them over, and put back the value each had before mrk wrote it.
    case defaultsOff([DefaultsKey])
    /// Turn keys on: take them out of config/defaults-skip.tsv, and write
    /// mrk's value.
    case defaultsOn([DefaultsKey])
    /// Write mrk's value of keys that are on.
    case defaultsApply([DefaultsKey])
    /// The login items an interactive run would offer.
    case loginItemsCheck
    /// Track a login item in config/login-items.txt.
    case loginItemsAdd(String)
    /// Add a login item to ~/.mrk/login-items-ignore.
    case loginItemsIgnore(String)
    /// Stop tracking an app in config/login-items.txt.
    case loginItemsRemove(String)
    /// Each item of config/dock.txt: app or folder, line, path, state, and
    /// whether it is docked; then each unlisted item the Dock has.
    case dockCheck
    /// mrk-menu's commands, as JSON: the Commands pane's list. mrk-menu is a
    /// Go binary that make build-tools writes into bin/.
    case menuList
    /// Each type of config/default-apps.tsv: the type, the listed app, the
    /// app that opens it now, and set|differs|none|noapp|unknown.
    case defaultAppsCheck
    /// Record in config/default-apps.tsv each type given to an app by hand,
    /// from Launch Services' choices. It commits nothing.
    case defaultAppsSnapshot
    /// The Brewfile's drift: each installed package sync would add, with the
    /// section it files a cask under, and each entry it would prune, with the
    /// descriptions the table holds.
    case syncCheck
    /// Add a package to the Brewfile and its description to the table. A
    /// formula needs the section it goes in. With `push`, sync commits both
    /// and pushes that commit when it is the one commit origin lacks.
    case syncAdd(name: String, kind: PackageKind, section: String?, push: Bool)
    /// Add a package's name to ~/.mrk/sync-ignore.
    case syncIgnore(name: String, kind: PackageKind)
    /// Delete the Brewfile entry of a package that is not installed, and its
    /// description; with `push`, commit and push as for an add.
    case syncPrune(name: String, kind: PackageKind, push: Bool)
    /// Describe each package the table lacks and delete each description no
    /// entry uses: after an edit Dipstick made to the Brewfile itself.
    case pickerDescFix

    var script: String {
        switch self {
        case .prefsCheck: return "scripts/snapshot-prefs"
        case .defaultsCheck, .defaultsOff, .defaultsOn, .defaultsApply: return "scripts/defaults.sh"
        case .loginItemsCheck, .loginItemsAdd, .loginItemsIgnore, .loginItemsRemove:
            return "scripts/sync-login-items"
        case .dockCheck: return "scripts/dock-setup"
        case .menuList: return "bin/mrk-menu"
        case .defaultAppsCheck, .defaultAppsSnapshot: return "scripts/default-apps"
        case .syncCheck, .syncAdd, .syncIgnore, .syncPrune: return "scripts/sync"
        case .pickerDescFix: return "scripts/check-picker-desc"
        }
    }

    var arguments: [String] {
        switch self {
        case .prefsCheck: return ["--check"]
        case .defaultsCheck(let trackpad): return trackpad ? ["--check", "--with-trackpad"] : ["--check"]
        case .defaultsOff(let keys): return keys.flatMap { ["--skip", $0.domain, $0.key, "--revert", $0.domain, $0.key] }
        case .defaultsOn(let keys): return keys.flatMap { ["--unskip", $0.domain, $0.key, "--key", $0.domain, $0.key] }
        case .defaultsApply(let keys): return keys.flatMap { ["--key", $0.domain, $0.key] }
        case .loginItemsCheck: return ["--check"]
        case .loginItemsAdd(let name): return Self.decision("--add", name)
        case .loginItemsIgnore(let name): return Self.decision("--ignore", name)
        case .loginItemsRemove(let name): return Self.decision("--remove", name)
        case .dockCheck: return ["--check"]
        case .menuList: return ["--json"]
        case .defaultAppsCheck: return ["--check"]
        case .defaultAppsSnapshot: return ["--snapshot"]
        case .syncCheck: return ["--check", "--details"]
        case .syncAdd(let name, let kind, let section, let push):
            var args = ["--add", name, Self.kindFlag(kind)]
            if kind == .formula, let section { args += ["--section", "## \(section)"] }
            return args + (push ? ["--push"] : [])
        case .syncIgnore(let name, let kind): return ["--ignore", name, Self.kindFlag(kind)]
        case .syncPrune(let name, let kind, let push):
            return ["--prune", name, Self.kindFlag(kind)] + (push ? ["--push"] : [])
        case .pickerDescFix: return ["--fix"]
        }
    }

    /// sync's kind, always given, so a name that is both a formula and a cask
    /// is never left to sync to refuse.
    private static func kindFlag(_ kind: PackageKind) -> String {
        kind == .cask ? "--cask" : "--formula"
    }

    /// Whether the command rewrites the Brewfile. The Homebrew window holds
    /// its own writes back while one runs, so neither undoes the other.
    var writesBrewfile: Bool {
        switch self {
        case .syncAdd, .syncPrune: return true
        default: return false
        }
    }

    /// A login item decision: the option and the name as two arguments, or as
    /// OPTION=NAME for a name that starts with a dash, which sync-login-items
    /// would otherwise take for an option. That form came with mrk from
    /// 2026-10-28 (sevmorris/mrk#135); for an older mrk the pane says to run
    /// make pull.
    private static func decision(_ option: String, _ name: String) -> [String] {
        name.hasPrefix("-") ? ["\(option)=\(name)"] : [option, name]
    }

    /// The options the command gives, by name, as mrk-contract lists them,
    /// and whether each takes its value after an equals sign. MrkRunner checks
    /// them against the checkout's contract before it runs the command.
    var options: [(name: String, equals: Bool)] {
        func plain(_ names: String...) -> [(name: String, equals: Bool)] { names.map { ($0, false) } }
        func decision(_ option: String, _ name: String) -> [(name: String, equals: Bool)] {
            [(option, name.hasPrefix("-"))]
        }
        switch self {
        case .prefsCheck, .loginItemsCheck, .dockCheck, .defaultAppsCheck: return plain("--check")
        case .defaultAppsSnapshot: return plain("--snapshot")
        case .menuList: return plain("--json")
        case .defaultsCheck(let trackpad): return trackpad ? plain("--check", "--with-trackpad") : plain("--check")
        case .defaultsOff: return plain("--skip", "--revert")
        case .defaultsOn: return plain("--unskip", "--key")
        case .defaultsApply: return plain("--key")
        case .loginItemsAdd(let name): return decision("--add", name)
        case .loginItemsIgnore(let name): return decision("--ignore", name)
        case .loginItemsRemove(let name): return decision("--remove", name)
        // sync takes no OPTION=NAME form, and no Homebrew name starts with a
        // dash; its options are the arguments that start with one.
        case .syncCheck, .syncAdd, .syncIgnore, .syncPrune, .pickerDescFix:
            return arguments.filter { $0.hasPrefix("-") }.map { ($0, false) }
        }
    }

    /// The command as a pane shows it.
    var displayLine: String {
        "$ " + ([script] + arguments.map { $0.contains(" ") ? "\"\($0)\"" : $0 }).joined(separator: " ")
    }

    /// The command as zsh runs it in the console, in the checkout: each
    /// argument quoted as the shell needs it.
    var shellLine: String {
        ([script] + arguments).map(ShellQuote.quote).joined(separator: " ")
    }

    /// snapshot-prefs --check exports every app into a scratch clone, about
    /// 4 s on this Mac. sync asks brew what is installed, and a decision can
    /// wait 30 s for another run's lock; the others answer in under a second.
    var timeout: Duration {
        switch self {
        case .prefsCheck: return .seconds(180)
        case .syncCheck, .syncAdd, .syncIgnore, .syncPrune, .pickerDescFix: return .seconds(300)
        default: return .seconds(60)
        }
    }
}

/// What a pane runs in Dipstick's console, on a terminal: the commands that
/// change the Mac, or that commit and push, so their prompts and their output
/// stay in view. The console runs each as a fix from the menu bar runs,
/// `make <target>` under zsh in the checkout, with the login shell's
/// environment.
enum TerminalCommand: Equatable, Sendable {
    case snapshotPrefs
    case applyDefaults(withTrackpad: Bool)
    case applyDock
    /// macOS asks to confirm each type in a dialog, so it runs where its
    /// output says which type it is on. mrk has no Make target for it.
    case applyDefaultApps

    var command: String {
        switch self {
        case .snapshotPrefs: return "make snapshot-prefs"
        case .applyDefaults(let trackpad): return trackpad ? "make trackpad" : "make defaults"
        case .applyDock: return "make dock"
        case .applyDefaultApps: return "scripts/default-apps --apply"
        }
    }

    /// The pane that reads mrk again when the command has exited.
    var pane: Pane {
        switch self {
        case .snapshotPrefs: return .preferences
        case .applyDefaults: return .defaults
        case .applyDock: return .dock
        case .applyDefaultApps: return .defaultApps
        }
    }
}

enum MrkError: LocalizedError, Equatable {
    case failed(command: String, status: Int32, message: String)
    case timedOut(command: String)
    case notStarted(command: String, message: String)
    /// The checkout's mrk-contract does not list an option of the command,
    /// so Dipstick did not run it.
    case notTaken(command: String, message: String)

    var errorDescription: String? {
        switch self {
        case .failed(let command, let status, let message):
            return message.isEmpty ? "\(command) exited with status \(status)." : message
        case .timedOut(let command):
            return "\(command) did not finish, and Dipstick stopped it."
        case .notStarted(let command, let message):
            return "\(command) could not start: \(message)"
        case .notTaken(_, let message):
            return message
        }
    }

    var status: Int32? {
        if case .failed(_, let status, _) = self { return status }
        return nil
    }
}

/// Runs mrk's scripts with the environment of an interactive login zsh, asked
/// for once and kept, in the checkout. In the app the environment is
/// StatusModel's, the one mrk-status and the console run with.
actor MrkRunner {
    typealias EnvironmentProvider = @Sendable () async -> [String: String]

    private let environmentProvider: EnvironmentProvider
    private var environment: [String: String]?
    /// The contract of each checkout, by its root's path, with the
    /// modification date that scripts/mrk-contract had when it was read. A
    /// pull that changes the file changes the date, and the next run reads it
    /// again. A nil contract is a checkout with none, or one that could not
    /// be read.
    private var contracts: [String: (stamp: Date?, contract: MrkContract?)] = [:]

    init(environment: @escaping EnvironmentProvider) {
        self.environmentProvider = environment
    }

    func resolvedEnvironment() async -> [String: String] {
        if let environment { return environment }
        let env = await environmentProvider()
        environment = env
        return env
    }

    /// Asks for the environment again at the next run: a fix can change
    /// PATH, and StatusModel asks the shell again after one.
    func forgetEnvironment() {
        environment = nil
    }

    /// The checkout's mrk-contract, run once and kept until the file changes,
    /// or nil when the checkout has none or it did not answer with a document
    /// Dipstick can read.
    func contract(for checkout: MrkCheckout) async -> MrkContract? {
        let url = checkout.file(MrkContract.script)
        let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let kept = contracts[checkout.root.path], kept.stamp == stamp { return kept.contract }
        var contract: MrkContract?
        if stamp != nil, FileManager.default.isExecutableFile(atPath: url.path),
           let result = try? await Subprocess.run(url, arguments: [], environment: await resolvedEnvironment(),
                                                  currentDirectory: checkout.root, timeout: .seconds(30)),
           !result.timedOut, result.status == 0 {
            contract = try? MrkContract.decode(result.stdout)
        }
        contracts[checkout.root.path] = (stamp, contract)
        return contract
    }

    /// Runs the command in the checkout and returns its stdout. Throws when
    /// it exits non-zero, with the last line it wrote to stderr — where mrk's
    /// scripts say why they refused. Throws without running it when the
    /// checkout's mrk-contract does not list one of its options.
    func run(_ command: MrkCommand, in checkout: MrkCheckout) async throws -> ProcessResult {
        let contract = await contract(for: checkout)
        let missing = contract?.missing(command)
        if let contract, let missing, !missing.isEmpty {
            let options = missing.joined(separator: " ")
            throw MrkError.notTaken(command: command.displayLine, message: contract.isNewer
                ? "\(command.script) does not take \(options): this Dipstick is older than mrk. Choose Check for Updates… in Dipstick's menu."
                : Self.olderMrk(command.script, options, checkout))
        }
        let env = await resolvedEnvironment()
        let result: ProcessResult
        do {
            result = try await Subprocess.run(
                checkout.file(command.script),
                arguments: command.arguments,
                environment: env,
                currentDirectory: checkout.root,
                timeout: command.timeout)
        } catch {
            throw MrkError.notStarted(command: command.script, message: error.localizedDescription)
        }
        if result.timedOut { throw MrkError.timedOut(command: command.displayLine) }
        guard result.status == 0 else {
            // Each script exits 2 for a command line it refuses. When the
            // contract lists every option, that is a value mrk refuses, such
            // as a login item's name, and mrk's own reason says why. With no
            // contract that names the script, an mrk from before mrk-contract,
            // an exit 2 that names an option as unknown is an mrk from before
            // that option, since Dipstick passes only documented ones
            // (sevmorris/mrk audit 22, Z-3 and O-2).
            let message = result.status == 2 && missing == nil && Self.refusesAnOption(result.stderrText)
                ? Self.olderMrk(command.script, command.arguments.joined(separator: " "), checkout)
                : Self.reason(in: result.stderrText)
            throw MrkError.failed(command: command.displayLine, status: result.status, message: message)
        }
        return result
    }

    /// What a pane says when SCRIPT does not take OPTIONS.
    static func olderMrk(_ script: String, _ options: String, _ checkout: MrkCheckout) -> String {
        "\(script) does not take \(options): this mrk is older than Dipstick. Run make pull in \(checkout.root.path)."
    }

    /// Whether a script's stderr says it does not know an option: mrk's
    /// "unknown argument: X", and sync-login-items' "Unknown option: X". Read
    /// only for a checkout whose mrk-contract does not name the script.
    static func refusesAnOption(_ stderr: String) -> Bool {
        let text = stderr.lowercased()
        return text.contains("unknown argument") || text.contains("unknown option")
    }

    /// Why a script refused: the last line lib.sh's err marked ✗, which comes
    /// before the hints that info adds below it, or else the last line.
    static func reason(in stderr: String) -> String {
        let plain = stderr.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        if let marked = plain.split(separator: "\n").last(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("✗ ")
        }) {
            return lastLine(of: String(marked))
        }
        return lastLine(of: stderr)
    }

    /// The last line with text in it, with mrk's ✗/⚠ marks and colour codes
    /// taken off.
    static func lastLine(of text: String) -> String {
        let plain = text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        let line = plain.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        for mark in ["✗ ", "⚠ ", "✓ ", "▸ ", "· "] where trimmed.hasPrefix(mark) {
            trimmed.removeFirst(mark.count)
        }
        return trimmed
    }
}
