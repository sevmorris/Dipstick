import Foundation
import XCTest
@testable import Dipstick

/// The Homebrew window's reading of mrk, and what it runs where. Every test
/// runs stubs of sync and check-picker-desc in a temporary checkout
/// (`StubMrk.homebrew`), and no test runs the real brew: a model with no
/// windows never asks it.
final class HomebrewReadingTests: XCTestCase {
    func testWhatTheCheckoutLacks() throws {
        let stub = try StubMrk()
        XCTAssertEqual(stub.checkout.homebrewMissing(), "Brewfile")
        try stub.homebrew()
        XCTAssertNil(stub.checkout.homebrewMissing())
        try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                              ofItemAtPath: stub.checkout.file("scripts/sync").path)
        XCTAssertEqual(stub.checkout.homebrewMissing(), "scripts/sync", "a script must be executable")
        // mrk Settings' own scripts do not include them, so its panes stay.
        XCTAssertFalse(MrkCheckout.scripts.contains("scripts/sync"))
    }

    func testTheSectionsAFormulaCanGoIn() {
        let nodes = BrewfileParser.parse(string: """
        ## Taps
        tap "a/b"
        ## Repo essentials
        brew "jq"
        ##   Audio
        ## Casks — apps
        cask "x"
        ## Repo essentials
        # a plain comment
        """)
        XCTAssertEqual(MrkCheckout.formulaSections(in: nodes), ["Repo essentials", "Audio"])
    }

    /// sync --check --details: escaped fields, a later field ignored, and a
    /// line in another shape passed over.
    func testSyncsLinesAreCandidates() {
        let output = """
        add\tformula\tzq\t\t\tA\\ttool
        add\tcask\tziggy\tCasks — apps\tin /Applications\tAn app\textra
        prune\tformula\tgone\tRepo essentials\t\t
        add\ttap\tno
        add\tformula\t
        some note

        """
        let parsed = MrkCandidate.parse(output)
        XCTAssertEqual(parsed.map(\.id), ["add:formula:zq", "add:cask:ziggy", "prune:formula:gone"])
        XCTAssertEqual(parsed[0].description, "A\ttool")
        XCTAssertEqual(parsed[1].section, "Casks — apps")
        XCTAssertEqual(parsed[1].reason, "in /Applications")
        XCTAssertEqual(parsed[2].section, "Repo essentials")
        XCTAssertEqual(MrkCandidate.parse("add\tformula\tzq\n").first?.description, "",
                       "without --details there are three fields")
    }

    func testSyncsArguments() {
        let add = MrkCommand.syncAdd(name: "zq", kind: .formula, section: "Repo essentials", push: true)
        XCTAssertEqual(add.arguments, ["--add", "zq", "--formula", "--section", "## Repo essentials", "--push"])
        XCTAssertEqual(add.shellLine, "scripts/sync --add zq --formula --section '## Repo essentials' --push")
        XCTAssertTrue(add.writesBrewfile)
        XCTAssertEqual(MrkCommand.syncAdd(name: "ziggy", kind: .cask, section: "Ignored", push: false).arguments,
                       ["--add", "ziggy", "--cask"], "sync files a cask itself")
        XCTAssertEqual(MrkCommand.syncPrune(name: "gone", kind: .cask, push: false).arguments,
                       ["--prune", "gone", "--cask"])
        XCTAssertEqual(MrkCommand.syncIgnore(name: "zq", kind: .formula).arguments, ["--ignore", "zq", "--formula"])
        XCTAssertFalse(MrkCommand.syncIgnore(name: "zq", kind: .formula).writesBrewfile)
        XCTAssertFalse(MrkCommand.pickerDescFix.writesBrewfile)
        XCTAssertEqual(MrkCommand.pickerDescFix.script, "scripts/check-picker-desc")
        XCTAssertEqual(HomebrewModel.pushing(.syncPrune(name: "gone", kind: .formula, push: false)),
                       .syncPrune(name: "gone", kind: .formula, push: true))
        XCTAssertEqual(HomebrewModel.pushing(.syncIgnore(name: "zq", kind: .formula)),
                       .syncIgnore(name: "zq", kind: .formula))
    }

    func testTheConsolesQuoting() {
        XCTAssertEqual(ShellQuote.quote("node@22"), "node@22")
        XCTAssertEqual(ShellQuote.quote("a b"), "'a b'")
        XCTAssertEqual(ShellQuote.quote("it's"), #"'it'\''s'"#)
        XCTAssertEqual(ShellQuote.quote("=ls"), "'=ls'", "zsh expands =ls to a path")
        XCTAssertEqual(ShellQuote.quote("$(x)"), "'$(x)'")
        XCTAssertEqual(ShellQuote.quote(""), "''")
        XCTAssertEqual(HomebrewModel.consoleLine([.syncAdd(name: "a", kind: .cask, section: nil, push: true),
                                                  .syncPrune(name: "b", kind: .formula, push: true)]),
                       "scripts/sync --add a --cask --push; scripts/sync --prune b --formula --push")
        XCTAssertEqual(HomebrewModel.uninstallArguments(name: "x", kind: .cask), ["uninstall", "--cask", "x"])
    }

    func testOnlySyncOpensTheWindow() {
        XCTAssertTrue(FixRoute.opensHomebrew("make sync ARGS=--push"))
        XCTAssertTrue(FixRoute.opensHomebrew("make sync"))
        XCTAssertFalse(FixRoute.opensHomebrew("make sync-login-items ARGS=-c"))
        XCTAssertFalse(FixRoute.opensHomebrew("make brew"))
    }
}

@MainActor
final class HomebrewModelTests: XCTestCase {
    static let check = """
    add\tformula\tzq\t\t\tA tool
    add\tcask\tziggy\tCasks — apps\tin /Applications\tAn app
    prune\tformula\tgone\tRepo essentials\t\tGone

    """

    /// A contract with sync and check-picker-desc, and SYNC's options.
    static func contract(sync: [String] = ["--check", "--details", "--add", "--section", "--ignore", "--prune",
                                           "--formula", "--cask", "--push"]) -> String {
        func list(_ words: [String]) -> String { "[" + words.map { "\"\($0)\"" }.joined(separator: ", ") + "]" }
        return """
        {"contract": 1, "scripts": {
          "scripts/sync": {"options": \(list(sync)), "equals": [], "decisions": [], "check": null},
          "scripts/check-picker-desc": {"options": ["--fix"], "equals": [], "decisions": [], "check": null}
        }}
        """
    }

    private func homebrew(_ stub: StubMrk, push: Bool = true) async -> (StatusModel, HomebrewModel) {
        let model = stub.model()
        let homebrew = await model.homebrewModel()
        homebrew.pushesBrewfileChanges = push
        return (model, homebrew)
    }

    /// Opening the window reads the Brewfile and sync's drift into the lists.
    func testTheListsAreSyncsDrift() async throws {
        let stub = try StubMrk()
        try stub.homebrew(check: Self.check)
        let model = stub.model()
        await model.openHomebrew(.untracked).value
        let homebrew = try XCTUnwrap(model.homebrew)

        XCTAssertNil(homebrew.problem)
        XCTAssertEqual(homebrew.tab, .untracked)
        XCTAssertEqual(homebrew.brewfile.allEntries.map(\.name), ["jq"])
        XCTAssertEqual(homebrew.untracked.formulae.map(\.name), ["zq"])
        XCTAssertEqual(homebrew.untracked.casks.map(\.name), ["ziggy"])
        XCTAssertEqual(homebrew.untracked.casks.first?.mrkSection, "Casks — apps")
        XCTAssertEqual(homebrew.untracked.notInstalled.map(\.name), ["gone"])
        XCTAssertEqual(homebrew.untracked.untrackedCount, 2)
        XCTAssertNil(homebrew.untracked.error)
        XCTAssertEqual(stub.homebrewCalls, ["scripts/sync [--check] [--details] stdin=pipe"])
        XCTAssertNil(model.console)
    }

    /// Lines and none of them read: a sync newer than this Dipstick, said in
    /// place of an empty list.
    func testOutputItCannotReadIsANewerSync() async throws {
        let stub = try StubMrk()
        try stub.homebrew(check: "add\tbottle\tzq\n")
        let (_, homebrew) = await homebrew(stub)
        await homebrew.refreshDrift()
        XCTAssertEqual(homebrew.untracked.formulae, [])
        XCTAssertTrue(homebrew.untracked.error?.contains("older than mrk's output") == true,
                      homebrew.untracked.error ?? "")
    }

    func testAnMrkWithoutSyncSaysToPull() async throws {
        let stub = try StubMrk()
        let (_, homebrew) = await homebrew(stub)
        XCTAssertTrue(homebrew.problem?.contains("with Brewfile") == true, homebrew.problem ?? "")
        await homebrew.load()
        XCTAssertEqual(stub.homebrewCalls, [])
    }

    /// Commit and Push on, and a sync that takes --push: the add runs in the
    /// console, with --push, then the window reads the Brewfile and the drift
    /// again, and mrk-status runs.
    func testAnAddThatPushesRunsInTheConsole() async throws {
        let stub = try StubMrk()
        try stub.homebrew(check: Self.check)
        try stub.contract(Self.contract())
        let (model, homebrew) = await homebrew(stub)

        await homebrew.decide([.syncAdd(name: "zq", kind: .formula, section: "Repo essentials", push: false)])

        XCTAssertEqual(stub.homebrewCalls, [
            "scripts/sync [--add] [zq] [--formula] [--section] [## Repo essentials] [--push] stdin=tty",
            "scripts/sync [--check] [--details] stdin=pipe",
        ])
        let session = try XCTUnwrap(model.console)
        XCTAssertEqual(session.state, .exited(0))
        XCTAssertTrue(session.screen.text.hasPrefix(
            "$ scripts/sync --add zq --formula --section '## Repo essentials' --push\n"), session.screen.text)
        XCTAssertEqual(homebrew.brewfile.allEntries.map(\.name), ["jq", "zq"])
        XCTAssertEqual(stub.statusCalls, ["--json"])
        XCTAssertNil(homebrew.alertMessage)
        XCTAssertTrue(model.consoleInHomebrew, "on the window's own screen")
        XCTAssertTrue(homebrew.showsConsole)
    }

    /// Commit and Push off: the add runs through the runner, without --push,
    /// and the console stays shut.
    func testAnAddThatDoesNotPushRunsThroughTheRunner() async throws {
        let stub = try StubMrk()
        try stub.homebrew(check: Self.check)
        try stub.contract(Self.contract())
        let (model, homebrew) = await homebrew(stub, push: false)

        await homebrew.decide([.syncAdd(name: "zq", kind: .formula, section: "Repo essentials", push: false)])

        XCTAssertEqual(stub.homebrewCalls, [
            "scripts/sync [--add] [zq] [--formula] [--section] [## Repo essentials] stdin=pipe",
            "scripts/sync [--check] [--details] stdin=pipe",
        ])
        XCTAssertNil(model.console)
        XCTAssertFalse(homebrew.isDeciding)
        XCTAssertEqual(homebrew.brewfile.allEntries.map(\.name), ["jq", "zq"])
    }

    /// A sync whose contract lacks --push, or a checkout with no contract,
    /// commits nothing, whatever the setting says.
    func testASyncWithoutPushNeverPushes() async throws {
        for contract in [Self.contract(sync: ["--check", "--details", "--add", "--section", "--ignore", "--prune",
                                              "--formula", "--cask"]), nil] {
            let stub = try StubMrk()
            try stub.homebrew()
            if let contract { try stub.contract(contract) }
            let (model, homebrew) = await homebrew(stub)
            await homebrew.decide([.syncPrune(name: "gone", kind: .formula, push: false)])
            XCTAssertEqual(stub.homebrewCalls.first, "scripts/sync [--prune] [gone] [--formula] stdin=pipe")
            XCTAssertNil(model.console)
        }
    }

    /// An ignore never commits, so it runs through the runner even while
    /// Commit and Push is on.
    func testAnIgnoreRunsThroughTheRunner() async throws {
        let stub = try StubMrk()
        try stub.homebrew()
        try stub.contract(Self.contract())
        let (model, homebrew) = await homebrew(stub)
        await homebrew.decide([.syncIgnore(name: "zq", kind: .formula)])
        XCTAssertEqual(stub.homebrewCalls.first, "scripts/sync [--ignore] [zq] [--formula] stdin=pipe")
        XCTAssertNil(model.console)
        XCTAssertNil(homebrew.alertMessage)
    }

    /// What sync refuses goes to the alert, the line it marked ✗ rather than
    /// its hint, and the rest of the batch still runs.
    func testARefusalIsTheAlert() async throws {
        let stub = try StubMrk()
        try stub.homebrew()
        try stub.contract(Self.contract())
        let (_, homebrew) = await homebrew(stub, push: false)
        await homebrew.decide([.syncIgnore(name: "taken", kind: .formula),
                               .syncPrune(name: "bad", kind: .formula, push: false),
                               .syncIgnore(name: "zq", kind: .formula)])
        let alert = try XCTUnwrap(homebrew.alertMessage)
        XCTAssertTrue(alert.contains("taken is already in the Brewfile"), alert)
        XCTAssertTrue(alert.contains("Not a package name"), alert)
        XCTAssertFalse(alert.contains("Run sync --help"), alert)
        XCTAssertEqual(stub.homebrewCalls.count, 4, "\(stub.homebrewCalls)")
    }

    /// An option the contract lacks: nothing runs, and the alert says to pull.
    func testAnOptionTheContractLacksRunsNothing() async throws {
        let stub = try StubMrk()
        try stub.homebrew()
        try stub.contract(Self.contract(sync: ["--check", "--details", "--add", "--formula", "--cask", "--push"]))
        let (model, homebrew) = await homebrew(stub)
        await homebrew.decide([.syncAdd(name: "zq", kind: .formula, section: "Repo essentials", push: false)])
        XCTAssertEqual(stub.homebrewCalls, [])
        XCTAssertNil(model.console)
        XCTAssertTrue(homebrew.alertMessage?.contains("does not take --section: this mrk is older") == true,
                      homebrew.alertMessage ?? "")
    }

    /// A burst of the window's own edits queues one check-picker-desc --fix,
    /// then one check.
    func testEditsQueueOneDescriptionFix() async throws {
        let stub = try StubMrk()
        try stub.homebrew()
        let (_, homebrew) = await homebrew(stub)
        homebrew.fixDescriptions()
        homebrew.fixDescriptions()
        homebrew.fixDescriptions()
        await homebrew.settle()
        XCTAssertEqual(stub.homebrewCalls, ["scripts/check-picker-desc [--fix] stdin=pipe",
                                            "scripts/sync [--check] [--details] stdin=pipe"])
    }

    /// Remove from Brewfile: sync prunes an entry whose package is not
    /// installed; the window removes any other itself, and describes after.
    func testRemoveSplitsBetweenSyncAndTheWindow() async throws {
        let stub = try StubMrk()
        try stub.homebrew(check: Self.check)
        try stub.write("Brewfile", "## Repo essentials\nbrew \"jq\"\nbrew \"gone\"\n")
        let (_, homebrew) = await homebrew(stub, push: false)
        await homebrew.load()
        let entries = homebrew.brewfile.allEntries
        XCTAssertEqual(entries.map(\.name), ["jq", "gone"])

        await homebrew.remove(entries)
        await homebrew.settle()

        XCTAssertFalse(try stub.read("Brewfile").contains("\"jq\""))
        XCTAssertTrue(stub.homebrewCalls.contains("scripts/sync [--prune] [gone] [--formula] stdin=pipe"),
                      "\(stub.homebrewCalls)")
        XCTAssertTrue(stub.homebrewCalls.contains("scripts/check-picker-desc [--fix] stdin=pipe"),
                      "\(stub.homebrewCalls)")
        XCTAssertFalse(stub.homebrewCalls.contains { $0.contains("[jq]") })
    }

    /// While the console runs, the window's own writes wait.
    func testWritesWaitForTheConsole() async throws {
        let stub = try StubMrk()
        try stub.homebrew()
        try stub.write("Makefile", "update:\n\t@sleep 30\n")
        let (model, homebrew) = await homebrew(stub)
        XCTAssertNil(homebrew.brewfile.writeGuard?())

        let running = Task { await model.runInConsole("make update") }
        while model.console?.state != .running { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(homebrew.brewfile.writeGuard?()?.contains("console") == true)
        XCTAssertTrue(homebrew.isBusy)
        await homebrew.decide([.syncIgnore(name: "zq", kind: .formula)])
        XCTAssertEqual(stub.homebrewCalls, [], "a decision waits for the console too")

        model.console?.stop()
        _ = await running.value
        XCTAssertNil(homebrew.brewfile.writeGuard?())
    }

    /// What the window runs is on its own screen, which opens for it; what
    /// anything else runs has the console's window, and the screen's last run
    /// gives way to it.
    func testOnlyTheWindowsRunsAreOnItsScreen() async throws {
        let stub = try StubMrk()
        try stub.homebrew()
        try stub.write("Makefile", "pull:\n\t@echo pulled\n")
        let (model, homebrew) = await homebrew(stub)
        XCTAssertFalse(homebrew.showsConsole)

        await model.runInConsole("make pull", inHomebrew: true)
        XCTAssertTrue(model.consoleInHomebrew)
        XCTAssertTrue(homebrew.showsConsole)
        XCTAssertEqual(model.console?.state, .exited(0))

        homebrew.showsConsole = false
        await model.runInConsole("make pull")
        XCTAssertFalse(model.consoleInHomebrew)
        XCTAssertFalse(homebrew.showsConsole, "a run elsewhere leaves the screen as it was")
        XCTAssertEqual(model.console?.state, .exited(0))

        model.closeConsole()
        XCTAssertNil(model.console)
        XCTAssertFalse(model.consoleInHomebrew)
    }

    /// While the window's run goes on, asking for the console shows the
    /// window's screen again, and a second command waits.
    func testShowingTheConsoleShowsTheWindowsScreen() async throws {
        let stub = try StubMrk()
        try stub.homebrew()
        try stub.write("Makefile", "update:\n\t@sleep 30\npull:\n\t@echo pulled\n")
        let (model, homebrew) = await homebrew(stub)

        let running = Task { await model.runInConsole("make update", inHomebrew: true) }
        while model.console?.state != .running { try await Task.sleep(for: .milliseconds(20)) }
        let session = try XCTUnwrap(model.console)
        homebrew.showsConsole = false

        let second = await model.runInConsole("make pull")
        XCTAssertNil(second)
        XCTAssertTrue(model.console === session)
        XCTAssertTrue(homebrew.showsConsole)
        homebrew.showsConsole = false
        model.showConsole()
        XCTAssertTrue(homebrew.showsConsole)
        model.closeConsole()
        XCTAssertTrue(model.console === session, "not while it runs")

        session.stop()
        _ = await running.value
        XCTAssertTrue(model.consoleInHomebrew)
    }

    /// A command that exits in the console reads the window again.
    func testAConsoleExitReadsTheWindowAgain() async throws {
        let stub = try StubMrk()
        try stub.homebrew()
        try stub.write("Makefile", "brew:\n\t@printf 'brew \"zq\"\\n' >> Brewfile\n")
        let model = stub.model()
        await model.openHomebrew().value
        let homebrew = try XCTUnwrap(model.homebrew)
        XCTAssertEqual(homebrew.brewfile.allEntries.map(\.name), ["jq"])

        await model.runInConsole("make brew")

        XCTAssertEqual(homebrew.brewfile.allEntries.map(\.name), ["jq", "zq"])
        XCTAssertEqual(stub.homebrewCalls, ["scripts/sync [--check] [--details] stdin=pipe",
                                            "scripts/sync [--check] [--details] stdin=pipe"])
    }

    /// The menu bar's fix for a package the Brewfile lacks opens the Untracked
    /// list and runs nothing in the console.
    func testTheSyncFixOpensTheUntrackedList() async throws {
        let stub = try StubMrk()
        try stub.homebrew(check: Self.check)
        let model = stub.model()
        model.run("make sync ARGS=--push", confirm: false)
        for _ in 0..<200 where model.homebrew?.untracked.formulae.isEmpty ?? true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.homebrew?.tab, .untracked)
        XCTAssertEqual(model.homebrew?.untracked.formulae.map(\.name), ["zq"])
        XCTAssertNil(model.console)
    }

    /// Commit and Push takes Barkeep's value the first time, and keeps its own
    /// after; with neither, it is on.
    func testCommitAndPushTakesBarkeepsValueOnce() throws {
        let stub = try StubMrk()
        let legacy = UserDefaults(suiteName: stub.dir.appendingPathComponent("barkeep").path)!
        let store = stub.store()
        XCTAssertTrue(HomebrewModel(checkout: stub.checkout, runner: stub.runner(), store: store,
                                    asksHomebrew: false).pushesBrewfileChanges)
        store.removeObject(forKey: HomebrewModel.pushKey)
        legacy.set(false, forKey: HomebrewModel.pushKey)

        let first = HomebrewModel(checkout: stub.checkout, runner: stub.runner(), store: store,
                                  legacyStore: legacy, asksHomebrew: false)
        XCTAssertFalse(first.pushesBrewfileChanges)
        XCTAssertEqual(store.object(forKey: HomebrewModel.pushKey) as? Bool, false)
        first.pushesBrewfileChanges = true
        let again = HomebrewModel(checkout: stub.checkout, runner: stub.runner(), store: store,
                                  legacyStore: legacy, asksHomebrew: false)
        XCTAssertTrue(again.pushesBrewfileChanges)
    }
}
