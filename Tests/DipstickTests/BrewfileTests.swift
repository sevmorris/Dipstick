import Testing
import Foundation
@testable import Dipstick

// The Homebrew window's Brewfile: Barkeep's parser, edits and outdated
// list, with Barkeep's tests, ported when Dipstick took Barkeep in. None of
// them runs brew.

// MARK: - BrewfileParser

@Suite("BrewfileParser")
struct BrewfileParserTests {

    @Test("Parses formula, cask, and tap entries")
    func parsesBasicEntries() {
        let input = """
        brew "git"
        cask "firefox"
        tap "homebrew/cask"
        """
        let nodes = BrewfileParser.parse(string: input)
        let entries = BrewfileParser.entries(from: nodes)
        #expect(entries.count == 3)
        #expect(entries[0].name == "git" && entries[0].kind == .formula)
        #expect(entries[1].name == "firefox" && entries[1].kind == .cask)
        #expect(entries[2].name == "homebrew/cask" && entries[2].kind == .tap)
    }

    @Test("Preserves blank lines and comments")
    func preservesStructure() {
        let input = "# Tools\nbrew \"git\"\n\nbrew \"curl\"\n"
        let nodes = BrewfileParser.parse(string: input)
        #expect(nodes.count == 4)
    }

    @Test("Treats commented-out entry as comment, not section header")
    func commentedEntryNotSection() {
        let input = "# brew \"disabled-tool\"\nbrew \"git\"\n"
        let nodes = BrewfileParser.parse(string: input)
        let entries = BrewfileParser.entries(from: nodes)
        #expect(entries.count == 1)
        #expect(entries[0].name == "git")
    }

    @Test("Ignores unknown lines")
    func ignoresUnknownLines() {
        let input = "brew \"git\"\nmas \"Xcode\", id: 497799835\n"
        let nodes = BrewfileParser.parse(string: input)
        let entries = BrewfileParser.entries(from: nodes)
        #expect(entries.count == 1)
    }

    @Test("Sections group entries under preceding comment headers")
    func sectionGrouping() {
        let input = """
        # Dev
        brew "git"
        brew "gh"
        # Apps
        cask "firefox"
        """
        let sections = BrewfileParser.sections(from: BrewfileParser.parse(string: input))
        #expect(sections.count == 2)
        #expect(sections[0].name == "Dev" && sections[0].entries.count == 2)
        #expect(sections[1].name == "Apps" && sections[1].entries.count == 1)
    }

    @Test("Handles entries with trailing arguments")
    func trailingArguments() {
        let input = #"brew "node", link: false"#
        let entries = BrewfileParser.entries(from: BrewfileParser.parse(string: input))
        #expect(entries.count == 1)
        #expect(entries[0].name == "node")
    }

    @Test("Round-trip: write then reparse preserves entry count")
    func roundTrip() throws {
        let input = "# Section\nbrew \"git\"\ncask \"firefox\"\n"
        let nodes = BrewfileParser.parse(string: input)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrewfileTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }

        try BrewfileParser.write(nodes: nodes, to: url)
        let reparsed = try BrewfileParser.parse(url: url)
        #expect(BrewfileParser.entries(from: reparsed).count == BrewfileParser.entries(from: nodes).count)
    }

    @Test("Empty input produces no nodes")
    func emptyInput() {
        let nodes = BrewfileParser.parse(string: "")
        #expect(nodes.isEmpty)
    }

    @Test("Entries assigned to correct section when multiple sections exist")
    func entrySectionAssignment() {
        let input = """
        # Core
        brew "git"
        # Apps
        cask "iterm2"
        """
        let entries = BrewfileParser.entries(from: BrewfileParser.parse(string: input))
        #expect(entries[0].section == "Core")
        #expect(entries[1].section == "Apps")
    }

    @Test("Entry IDs are stable across reparse so selection survives refresh")
    func stableEntryIDs() {
        let input = """
        brew "git"
        cask "firefox"
        """
        let firstIDs  = BrewfileParser.entries(from: BrewfileParser.parse(string: input)).map(\.id)
        let secondIDs = BrewfileParser.entries(from: BrewfileParser.parse(string: input)).map(\.id)
        #expect(firstIDs == secondIDs)
    }

    @Test("commentBody trims leading # and surrounding whitespace")
    func commentBody() {
        #expect(BrewfileParser.commentBody("#  Apps  ") == "Apps")
        #expect(BrewfileParser.commentBody("# Dev Tools") == "Dev Tools")
        #expect(BrewfileParser.commentBody("not a comment") == "")
        #expect(BrewfileParser.commentBody("#") == "")
    }

    @Test("resection rederives entry.section from current comment headers")
    func resectionUpdatesEntries() {
        let input = """
        # Old
        brew "git"
        """
        var nodes = BrewfileParser.parse(string: input)
        // Hand-mutate the comment line as a rename would
        for i in nodes.indices {
            if case .comment = nodes[i] { nodes[i] = .comment("# New") }
        }
        let resected = BrewfileParser.resection(nodes)
        #expect(BrewfileParser.entries(from: resected).first?.section == "New")
    }
}

@Suite("BrewfileViewModel section mutations")
struct BrewfileViewModelSectionTests {

    @Test("renameSection updates header and entry sections")
    @MainActor func renameSection() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Brewfile-rename-\(UUID().uuidString)")
        let initial = "# Dev\nbrew \"git\"\n# Apps\ncask \"firefox\"\n"
        try initial.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let vm = BrewfileViewModel()
        vm.nodes = try BrewfileParser.parse(url: url)
        vm.renameSection(from: "Dev", to: "Tools", brewfileURL: url)

        #expect(vm.allEntries.first(where: { $0.name == "git" })?.section == "Tools")
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(written.contains("# Tools"))
        #expect(!written.contains("# Dev"))
    }

    @Test("move shifts entries to the target section")
    @MainActor func moveBetweenSections() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Brewfile-move-\(UUID().uuidString)")
        let initial = "# Dev\nbrew \"git\"\n# Apps\ncask \"firefox\"\n"
        try initial.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let vm = BrewfileViewModel()
        vm.nodes = try BrewfileParser.parse(url: url)
        let git = vm.allEntries.first { $0.name == "git" }!
        vm.move(entries: [git], to: "Apps", brewfileURL: url)

        #expect(vm.allEntries.first(where: { $0.name == "git" })?.section == "Apps")
    }

    @Test("deleteSection removes header and its entries")
    @MainActor func deleteSection() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Brewfile-delete-\(UUID().uuidString)")
        let initial = "# Dev\nbrew \"git\"\nbrew \"gh\"\n# Apps\ncask \"firefox\"\n"
        try initial.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let vm = BrewfileViewModel()
        vm.nodes = try BrewfileParser.parse(url: url)
        vm.deleteSection("Dev", brewfileURL: url)

        let names = vm.allEntries.map(\.name)
        #expect(names == ["firefox"])
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(!written.contains("# Dev"))
        #expect(written.contains("# Apps"))
    }
}

@Suite("BrewfileViewModel removals")
struct BrewfileViewModelAddRemoveTests {

    /// A view model loaded from a Brewfile in the temporary folder, and the
    /// file's URL. The caller removes the file.
    @MainActor private func loaded(_ contents: String) throws -> (BrewfileViewModel, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Brewfile-addremove-\(UUID().uuidString)")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        // The nodes alone: load(from:) would ask the real brew what is
        // outdated.
        let vm = BrewfileViewModel()
        vm.nodes = try BrewfileParser.parse(url: url)
        return (vm, url)
    }

    @Test("isGreedy reads greedy: true and nothing else")
    func isGreedy() {
        func entry(_ line: String) -> BrewfileEntry {
            BrewfileParser.entries(from: BrewfileParser.parse(string: line))[0]
        }
        #expect(entry(#"cask "a", greedy: true"#).isGreedy)
        #expect(entry(#"cask "a",greedy:true"#).isGreedy)
        #expect(!entry(#"cask "a", greedy: false"#).isGreedy)
        #expect(!entry(#"cask "greedy""#).isGreedy)
        #expect(!entry(#"cask "a""#).isGreedy)
    }

    @Test("remove(packages:) removes exactly the named kind and name")
    @MainActor func removeByPackage() throws {
        // A formula and a cask can share a name; only the one uninstalled goes.
        let (vm, url) = try loaded("""
        # Tools
        brew "git"
        brew "gh"
        # Apps
        cask "git"
        cask "firefox", greedy: true
        """)
        defer { try? FileManager.default.removeItem(at: url) }

        vm.remove(packages: [("git", .cask), ("not-there", .formula)], brewfileURL: url)

        #expect(vm.allEntries.map(\.id) == ["formula:git", "formula:gh", "cask:firefox"])
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(!written.contains(#"cask "git""#))
        #expect(written.contains(#"brew "git""#))
        #expect(written.contains("# Apps"))
        #expect(vm.canUndo)
    }

    @Test("remove(packages:) with no match leaves the file and the undo stack alone")
    @MainActor func removeByPackageNoMatch() throws {
        let original = "brew \"git\"\n"
        let (vm, url) = try loaded(original)
        defer { try? FileManager.default.removeItem(at: url) }

        vm.remove(packages: [("git", .cask)], brewfileURL: url)

        #expect(try String(contentsOf: url, encoding: .utf8) == original)
        #expect(!vm.canUndo)
    }
}

// MARK: - BrewOutdated

@Suite("BrewOutdated")
struct BrewOutdatedTests {

    private func entries(_ brewfile: String) -> [BrewfileEntry] {
        BrewfileParser.entries(from: BrewfileParser.parse(string: brewfile))
    }

    @Test("A cask whose app updates itself counts only when its line has greedy: true")
    func greedyCasks() {
        // nordvpn and zoom update themselves: brew lists them under --greedy alone.
        let outdated = BrewOutdated(formulae: ["jq"],
                                    casks: ["firefox"],
                                    greedyCasks: ["firefox", "nordvpn", "zoom"])
        let names = outdated.names(for: entries("""
        brew "jq"
        brew "git"
        cask "firefox"
        cask "nordvpn", greedy: true
        cask "zoom"
        tap "homebrew/cask"
        """))
        #expect(names == ["jq", "firefox", "nordvpn"])
    }

    @Test("A formula and a cask that share a name are told apart")
    func byKind() {
        let outdated = BrewOutdated(formulae: [], casks: ["git"], greedyCasks: ["git"])
        let found = entries("brew \"git\"\ncask \"git\"\n").filter(outdated.isOutdated)
        #expect(found.map(\.id) == ["cask:git"])
    }

    @Test("Reads brew outdated --json=v2 and refuses anything else")
    func parsesJSON() throws {
        let json = """
        {"formulae":[{"name":"jq","installed_versions":["1.7"],"current_version":"1.8"}],
         "casks":[{"name":"gcloud-cli","installed_versions":["594.0.0"],"current_version":"594.0.1"}]}
        """
        let names = try #require(BrewOutdated.names(fromJSON: json))
        #expect(names.formulae == ["jq"])
        #expect(names.casks == ["gcloud-cli"])
        #expect(BrewOutdated.names(fromJSON: "Error: no network") == nil)
        #expect(BrewOutdated.names(fromJSON: "[]") == nil)
    }
}
