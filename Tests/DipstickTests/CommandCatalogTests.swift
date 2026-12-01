import XCTest
@testable import Dipstick

/// The Commands pane's list, `mrk-menu --json` (BIN-1, mrk-menu), against
/// mrk-menu's real output (Fixtures/mrk-menu.json).
final class CommandCatalogTests: XCTestCase {
    private func realList() throws -> CommandCatalog {
        let text = try Fixture.text("mrk-menu.json")
        switch CommandCatalog.read(Data(text.utf8)) {
        case .success(let catalog): return catalog
        case .failure(let failure): throw failure
        }
    }

    private func command(_ name: String, in catalog: CommandCatalog) throws -> CommandCatalog.Command {
        try XCTUnwrap(catalog.categories.flatMap(\.commands).first { $0.name == name }, name)
    }

    func testTheRealListReads() throws {
        let catalog = try realList()
        XCTAssertEqual(catalog.schema, 1)
        XCTAssertEqual(catalog.categories.map(\.name),
                       ["Daily", "Brewfile", "Login items", "Preferences", "Diagnostics",
                        "Maintenance", "Setup", "Migration", "Nuclear options"])
        XCTAssertEqual(catalog.categories.flatMap(\.commands).count, 39)

        let push = try command("sync --push", in: catalog)
        XCTAssertEqual(push.command, "scripts/sync --push")
        XCTAssertEqual(push.typeToConfirm, "")
        XCTAssertFalse(push.description.isEmpty)

        XCTAssertEqual(try command("make doctor ARGS=--fix", in: catalog).command, "make doctor ARGS=--fix")
        XCTAssertEqual(try command("mrk-push", in: catalog).command, "bin/mrk-push")
        XCTAssertEqual(try command("nuke-mrk", in: catalog).typeToConfirm, "nuke")
    }

    /// Each command's line names a tool of the checkout or make, as a fix's
    /// does, so the console runs it in the checkout as written.
    func testEachLineIsOneTheCheckoutRuns() throws {
        for command in try realList().categories.flatMap(\.commands) {
            let first = command.command.split(separator: " ").first.map(String.init) ?? ""
            XCTAssertTrue(first == "make" || first.hasPrefix("bin/") || first.hasPrefix("scripts/"), command.command)
        }
    }

    /// A new key keeps the schema, and a list with one still reads.
    func testANewKeyIsPassedOver() {
        let json = """
        {"schema": 1, "categories": [{"name": "Daily", "icon": "sun", "commands": [
          {"name": "mrk-push", "description": "commit", "command": "bin/mrk-push",
           "terminal": false, "type_to_confirm": "", "shortcut": "p"}]}]}
        """
        guard case .success(let catalog) = CommandCatalog.read(Data(json.utf8)) else {
            return XCTFail("a new key must not stop the list")
        }
        XCTAssertEqual(catalog.categories.first?.commands.first?.command, "bin/mrk-push")
    }

    /// A later schema is refused, whether or not it decodes: a key whose
    /// meaning changed could make a row run something other than it says.
    func testALaterSchemaIsNamedAndRefused() {
        let decodes = #"{"schema": 2, "categories": []}"#
        XCTAssertEqual(CommandCatalog.read(Data(decodes.utf8)), .failure(.newerSchema(2)))
        let renamed = #"{"schema": 2, "groups": []}"#
        XCTAssertEqual(CommandCatalog.read(Data(renamed.utf8)), .failure(.newerSchema(2)))
        XCTAssertTrue(CommandCatalog.Failure.newerSchema(2).localizedDescription.contains("Check for Updates"))
    }

    func testOutputThatIsNotTheListIsUnreadable() {
        guard case .failure(.unreadable) = CommandCatalog.read(Data("mrk-menu — interactive launcher".utf8)) else {
            return XCTFail("text is not a list")
        }
    }

    /// The search matches a name, a description or a category, as mrk-menu's
    /// `/` does, and keeps the menu's order.
    func testTheSearch() throws {
        let categories = try realList().categories
        XCTAssertEqual(CommandCatalog.filter(categories, ""), categories)
        XCTAssertEqual(CommandCatalog.filter(categories, "  "), categories)

        let prune = CommandCatalog.filter(categories, "PRUNE")
        XCTAssertEqual(prune.map(\.name), ["Brewfile", "Maintenance"])
        XCTAssertEqual(prune.flatMap(\.commands).map(\.name),
                       ["sync --prune", "make maintain", "tidy-projects --apply ff,refs,worktrees,branches",
                        "prune-deployments --dry-run", "prune-deployments"])

        let migration = CommandCatalog.filter(categories, "migration")
        XCTAssertEqual(migration.map(\.name), ["Migration"])
        XCTAssertEqual(migration.first?.commands.count, 5)

        XCTAssertEqual(CommandCatalog.filter(categories, "no such command"), [])
    }
}

/// The Commands pane: reading mrk-menu's list from the checkout, and running
/// a command as it is written.
@MainActor
final class CommandsPaneTests: XCTestCase {
    func testThePaneReadsMrkMenuInTheCheckout() async throws {
        let stub = try StubMrk()
        try stub.menu(try Fixture.text("mrk-menu.json"))
        let settings = await stub.model().settingsModel()

        await settings.load(.commands)

        XCTAssertEqual(settings.commands.phase, .loaded)
        XCTAssertEqual(settings.commands.count, 39)
        XCTAssertEqual(settings.commands.subtitle, "39 commands in 9 groups")
        XCTAssertEqual(stub.calls.filter { $0.hasPrefix("bin/mrk-menu") }, ["bin/mrk-menu [--json] cwd=\(stub.realRoot)"])
        settings.commands.search = "tidy"
        // In the menu's order: make tidy comes before tidy-projects in Maintenance.
        XCTAssertEqual(settings.commands.shown.flatMap(\.commands).map(\.name),
                       ["make tidy", "tidy-projects", "tidy-projects --apply ff,refs,worktrees,branches"])
    }

    /// make build-tools builds mrk-menu; a checkout that has not run it has
    /// none, and the pane says what to run.
    func testAnUnbuiltMrkMenuSaysToBuildIt() async throws {
        let stub = try StubMrk()
        let settings = await stub.model().settingsModel()

        await settings.load(.commands)

        guard case .failed(let message) = settings.commands.phase else { return XCTFail("\(settings.commands.phase)") }
        XCTAssertTrue(message.contains("make build-tools"), message)
        XCTAssertTrue(settings.commands.categories.isEmpty)
    }

    /// An mrk-menu from before --json refuses it, as it refuses any argument
    /// it does not know, and the pane says this mrk is older.
    func testAnMrkMenuWithoutJSONSaysToPull() async throws {
        let stub = try StubMrk()
        try stub.menu("", err: "mrk-menu — interactive launcher for mrk commands\n\nunknown argument: --json\n", status: 2)
        let settings = await stub.model().settingsModel()

        await settings.load(.commands)

        guard case .failed(let message) = settings.commands.phase else { return XCTFail("\(settings.commands.phase)") }
        XCTAssertTrue(message.contains("make pull"), message)
        XCTAssertTrue(message.contains("bin/mrk-menu does not take --json"), message)
    }

    private func entry(_ name: String, _ line: String, word: String = "") -> CommandCatalog.Command {
        CommandCatalog.Command(name: name, description: "what it does", command: line, typeToConfirm: word)
    }

    /// A command runs as it is written, in the console: make defaults runs
    /// make defaults, where its fix would open the Defaults pane instead.
    func testACommandRunsAsWrittenNotThroughItsPane() async throws {
        let stub = try StubMrk()
        try stub.write("Makefile", "defaults:\n\t@echo applied\n")
        var asked: [String] = []
        let model = stub.model(confirmCommand: { command, directory in
            asked.append("\(command.command) in \(directory)")
            return ""
        })
        // The pane is in mrk Settings, which reads the login shell's
        // environment, and so the checkout, before it opens.
        _ = await model.settingsModel()

        await model.runCommand(entry("make defaults", "make defaults"))?.value

        XCTAssertEqual(asked, ["make defaults in ~/my mrk"])
        let session = try XCTUnwrap(model.console)
        XCTAssertEqual(session.command, "make defaults")
        XCTAssertEqual(session.state, .exited(0))
        XCTAssertTrue(session.screen.text.contains("applied"), session.screen.text)
        XCTAssertNotEqual(model.settings?.selection, .defaults, "the Defaults pane did not open")
        XCTAssertFalse(stub.calls.contains { $0.hasPrefix("scripts/defaults.sh") }, "\(stub.calls)")
        XCTAssertEqual(stub.statusCalls, ["--json"], "mrk-status ran again")
        model.closeConsole()
    }

    /// A command mrk-menu --json marks `terminal`, for a program that cannot
    /// draw a full screen, as it marks sync --push, runs in the console like
    /// the rest.
    func testATerminalCommandRunsInTheConsole() async throws {
        let stub = try StubMrk()
        try stub.write("Makefile", "sync:\n\t@echo synced $(ARGS)\n")
        let model = stub.model(confirmCommand: { _, _ in "" })
        _ = await model.settingsModel()

        await model.runCommand(entry("sync --push", "make sync ARGS=--push"))?.value

        let session = try XCTUnwrap(model.console)
        XCTAssertEqual(session.command, "make sync ARGS=--push")
        XCTAssertEqual(session.state, .exited(0))
        XCTAssertTrue(session.screen.text.contains("synced --push"), session.screen.text)
        model.closeConsole()
    }

    /// nuke-mrk runs only when its word is typed. Cancel runs nothing either.
    func testACommandWithAWordRunsOnlyWithThatWord() async throws {
        let stub = try StubMrk()
        try stub.write("Makefile", "nuke:\n\t@echo nuked\n")
        var answer: String? = "nuk"
        let model = stub.model(confirmCommand: { _, _ in answer })
        let nuke = entry("nuke-mrk", "make nuke", word: "nuke")

        XCTAssertNil(model.runCommand(nuke))
        answer = "Nuke"
        XCTAssertNil(model.runCommand(nuke))
        answer = nil
        XCTAssertNil(model.runCommand(nuke))
        XCTAssertNil(model.console)

        answer = "nuke"
        await model.runCommand(nuke)?.value
        XCTAssertEqual(model.console?.command, "make nuke")
        XCTAssertEqual(model.console?.state, .exited(0))
        model.closeConsole()
    }

    /// Cancel runs nothing.
    func testCancelRunsNothing() async throws {
        let stub = try StubMrk()
        try stub.write("Makefile", "pull:\n\t@echo pulled\n")
        let model = stub.model()

        XCTAssertNil(model.runCommand(entry("make pull", "make pull")))
        XCTAssertNil(model.console)
        XCTAssertEqual(stub.statusCalls, [])
    }

    /// While a switch or a login item decision runs, the pane's commands
    /// wait, as its console commands do, and nothing is asked.
    func testACommandWaitsForADecision() async throws {
        let stub = try StubMrk()
        var asked = 0
        let model = stub.model(confirmCommand: { _, _ in asked += 1; return "" })
        let settings = await model.settingsModel()

        settings.loginItems.busy = "Rectangle"
        XCTAssertNil(settings.run(entry("make pull", "make pull")))
        XCTAssertEqual(asked, 0)
        XCTAssertNil(model.console)
    }
}

/// Pinned commands: kept by name in the app's store, shown at the top of the
/// Commands pane and in the menu bar's Commands menu, and run as the pane's
/// rows run them.
@MainActor
final class PinnedCommandsTests: XCTestCase {
    private let pruneDryRun = "prune-deployments --dry-run"
    private let tidyApply = "tidy-projects --apply ff,refs,worktrees,branches"

    /// Before the first pin or unpin, the two cleanups are pinned, in
    /// mrk-menu's order, and nothing is written to the store.
    func testTheDefaultPinsInTheMenusOrder() async throws {
        let stub = try StubMrk()
        try stub.menu(try Fixture.text("mrk-menu.json"))
        let settings = await stub.model().settingsModel()

        await settings.load(.commands)

        XCTAssertEqual(settings.commands.pinned.map(\.name), [tidyApply, pruneDryRun])
        XCTAssertEqual(settings.commands.pinned.map(\.command),
                       ["bin/tidy-projects --apply ff,refs,worktrees,branches", "bin/prune-deployments --dry-run"])
        XCTAssertNil(stub.store().object(forKey: CommandsModel.pinsKey))
    }

    /// A pin or an unpin is kept, and a model made later reads it. Unpinning
    /// every command leaves none pinned, not the defaults again.
    func testPinsAreKeptInTheStore() async throws {
        let stub = try StubMrk()
        try stub.menu(try Fixture.text("mrk-menu.json"))
        let settings = await stub.model().settingsModel()
        await settings.load(.commands)
        let commands = settings.commands
        let all = commands.categories.flatMap(\.commands)
        let pull = try XCTUnwrap(all.first { $0.name == "make pull" })

        commands.togglePin(pull)
        XCTAssertTrue(commands.isPinned(pull))
        XCTAssertEqual(commands.pinned.map(\.name), ["make pull", tidyApply, pruneDryRun])
        XCTAssertEqual(stub.store().stringArray(forKey: CommandsModel.pinsKey), [tidyApply, pruneDryRun, "make pull"])

        for command in commands.pinned { commands.togglePin(command) }
        XCTAssertEqual(commands.pinned, [])
        XCTAssertEqual(stub.store().stringArray(forKey: CommandsModel.pinsKey), [])
        let later = CommandsModel(checkout: stub.checkout, runner: stub.runner(), store: stub.store())
        XCTAssertEqual(later.pins, [])
    }

    /// The Pinned section shows the pinned commands the search leaves.
    func testThePinnedSectionFollowsTheSearch() async throws {
        let stub = try StubMrk()
        try stub.menu(try Fixture.text("mrk-menu.json"))
        let settings = await stub.model().settingsModel()
        await settings.load(.commands)

        settings.commands.search = "--dry-run"
        XCTAssertEqual(settings.commands.shownPinned.map(\.name), [pruneDryRun])
        settings.commands.search = "maintenance"
        XCTAssertEqual(settings.commands.shownPinned.map(\.name), [tidyApply, pruneDryRun])
        settings.commands.search = "brewfile"
        XCTAssertEqual(settings.commands.shownPinned, [])
    }

    /// A pin is a name, looked up in the list as mrk-menu prints it now: a
    /// changed line runs as changed, and a command mrk dropped shows nowhere,
    /// though its pin is kept for when mrk lists it again.
    func testAPinRunsTheLineMrkListsNow() async throws {
        let stub = try StubMrk()
        try stub.menu("""
        {"schema": 1, "categories": [{"name": "Maintenance", "commands": [
          {"name": "prune-deployments --dry-run", "description": "d", "command": "bin/prune-deployments --dry-run --keep 10",
           "terminal": false, "type_to_confirm": ""}]}]}
        """)
        let settings = await stub.model().settingsModel()
        await settings.load(.commands)

        XCTAssertEqual(settings.commands.pinned.map(\.command), ["bin/prune-deployments --dry-run --keep 10"])
        XCTAssertEqual(settings.commands.pins, [tidyApply, pruneDryRun])
    }

    /// The menu bar has no pinned command until the list is read, reads it
    /// when it opens, and does not read it again while it is fresh.
    func testTheMenuBarReadsTheListWhenItOpens() async throws {
        let stub = try StubMrk()
        try stub.menu(try Fixture.text("mrk-menu.json"))
        let model = stub.model()
        XCTAssertEqual(model.pinnedCommands, [])
        XCTAssertEqual(model.commandsPhase, .idle)

        model.refreshCommandsIfStale()
        while model.commandsPhase != .loaded { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.pinnedCommands.map(\.name), [tidyApply, pruneDryRun])

        model.refreshCommandsIfStale()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stub.calls.filter { $0.hasPrefix("bin/mrk-menu") }.count, 1, "\(stub.calls)")
    }

    /// Reading the list again quietly keeps the list on screen meanwhile.
    func testAQuietReadKeepsTheList() async throws {
        let stub = try StubMrk()
        try stub.menu(try Fixture.text("mrk-menu.json"))
        let commands = await stub.model().settingsModel().commands
        await commands.load()

        let reading = Task { await commands.load(quietly: true) }
        XCTAssertEqual(commands.phase, .loaded)
        await reading.value
        XCTAssertEqual(commands.phase, .loaded)
        XCTAssertEqual(commands.count, 39)
    }

    /// A pinned command from the menu bar asks, then runs its line in the
    /// console, as its row in the pane does; it waits for a decision, as the
    /// pane's rows do.
    func testAPinnedCommandRunsAsItsRowDoes() async throws {
        let stub = try StubMrk()
        try stub.menu("""
        {"schema": 1, "categories": [{"name": "Maintenance", "commands": [
          {"name": "prune-deployments --dry-run", "description": "d", "command": "make prune",
           "terminal": false, "type_to_confirm": ""}]}]}
        """)
        try stub.write("Makefile", "prune:\n\t@echo pruned\n")
        var asked: [String] = []
        let model = stub.model(confirmCommand: { command, _ in asked.append(command.command); return "" })
        model.refreshCommandsIfStale()
        while model.commandsPhase != .loaded { try await Task.sleep(for: .milliseconds(20)) }
        let prune = try XCTUnwrap(model.pinnedCommands.first)

        model.settings?.loginItems.busy = "Rectangle"
        XCTAssertNil(model.runPinned(prune))
        XCTAssertEqual(asked, [])
        model.settings?.loginItems.busy = nil

        await model.runPinned(prune)?.value
        XCTAssertEqual(asked, ["make prune"])
        XCTAssertEqual(model.console?.command, "make prune")
        XCTAssertEqual(model.console?.state, .exited(0))
        XCTAssertTrue(model.console?.screen.text.contains("pruned") == true)
        model.closeConsole()
    }
}
