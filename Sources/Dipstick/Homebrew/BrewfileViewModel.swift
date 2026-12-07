import SwiftUI

@Observable
@MainActor
final class BrewfileViewModel {
    var nodes: [BrewfileNode] = []
    var isLoading = false
    var error: String? = nil
    var selectedEntryIDs: Set<String> = []
    var selectedDetail: BrewPackage? = nil
    var isLoadingDetail = false
    var filterText = ""
    var outdatedNames: Set<String> = []
    /// What `brew outdated` last reported; `outdatedNames` is drawn from it.
    var outdated = BrewOutdated()
    var activeTaps: Set<String> = []

    /// Asked before every write: a reason to hold it back, or nil. It holds
    /// writes back while sync rewrites the Brewfile, since a save from the
    /// copy the window read before would undo what sync wrote.
    @ObservationIgnored var writeGuard: (@MainActor () -> String?)? = nil
    /// Called after every write the window makes: it runs
    /// check-picker-desc --fix, since the window writes no description.
    @ObservationIgnored var onSave: (@MainActor () -> Void)? = nil

    private var undoStack: [[BrewfileNode]] = []
    private var redoStack: [[BrewfileNode]] = []

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    // MARK: - Computed

    var allEntries: [BrewfileEntry] {
        BrewfileParser.entries(from: nodes)
    }

    var selectedEntries: [BrewfileEntry] {
        let ids = selectedEntryIDs
        return allEntries.filter { ids.contains($0.id) }
    }

    /// Single focused entry — present only when exactly one row is selected.
    var selectedEntry: BrewfileEntry? {
        selectedEntryIDs.count == 1 ? selectedEntries.first : nil
    }

    var sections: [(name: String, entries: [BrewfileEntry])] {
        BrewfileParser.sections(from: nodes)
    }

    var filteredSections: [(name: String, entries: [BrewfileEntry])] {
        guard !filterText.isEmpty else { return sections }
        return sections.compactMap { section in
            let hits = section.entries.filter {
                $0.name.localizedCaseInsensitiveContains(filterText)
            }
            return hits.isEmpty ? nil : (name: section.name, entries: hits)
        }
    }

    var sectionNames: [String] {
        sections.map { $0.name }
    }

    /// Whether to ask Homebrew what is outdated and tapped. Off in a test's
    /// model, so no test runs the real brew.
    var asksHomebrew = true

    // MARK: - Load

    func load(from url: URL) {
        isLoading = true
        error = nil
        do {
            nodes = try BrewfileParser.parse(url: url)
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
        guard asksHomebrew else { return }
        Task { await refreshOutdated() }
        Task { await refreshTaps() }
    }

    /// Refresh outdated names, filtered to Brewfile entries only. A cask
    /// whose app updates itself counts when its line has `greedy: true`
    /// (`BrewOutdated`).
    func refreshOutdated() async {
        outdated = await BrewRunner.shared.outdated()
        outdatedNames = outdated.names(for: allEntries)
    }

    /// Refresh the set of currently active taps so the action panel can
    /// show Tap vs Untap accurately.
    func refreshTaps() async {
        activeTaps = (try? await BrewRunner.shared.listTaps()) ?? []
    }

    // MARK: - On-demand detail

    func loadDetail(for entry: BrewfileEntry) async {
        guard entry.kind != .tap else { return }
        let entryID = entry.id
        selectedDetail = nil
        isLoadingDetail = true

        async let infoFetch = BrewRunner.shared.info(names: [entry.name], kind: entry.kind)
        async let tldrFetch = BrewRunner.shared.tldr(for: entry.name)
        async let manFetch  = BrewRunner.shared.manPage(for: entry.name)
        async let usesFetch = BrewRunner.shared.uses(for: entry.name)

        var infos: [BrewPackage]?
        var tldrResult: (summary: String, examples: [TldrExample])
        var manResult: [ManSection]
        var usesResult: [String]

        do {
            infos = try await infoFetch
        } catch {
            infos = nil
        }
        tldrResult = await tldrFetch
        manResult  = await manFetch
        usesResult = await usesFetch

        guard selectedEntry?.id == entryID else {
            isLoadingDetail = false
            return
        }

        if var pkg = infos?.first {
            pkg.isInBrewfile          = true
            pkg.brewfileSection       = entry.section
            pkg.tldr                  = tldrResult.examples
            pkg.tldrSummary           = tldrResult.summary
            pkg.manSections           = manResult
            pkg.reverseDependencies   = usesResult
            // brew info's `outdated` leaves out a cask whose app updates
            // itself, which a greedy: true line counts.
            pkg.outdated              = pkg.outdated || outdated.isOutdated(entry)
            selectedDetail = pkg
        }
        isLoadingDetail = false
    }

    // MARK: - Undo / Redo

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(nodes)
        nodes = previous
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(nodes)
        nodes = next
    }

    // MARK: - Mutations

    func contains(name: String, kind: PackageKind) -> Bool {
        allEntries.contains { $0.name == name && $0.kind == kind }
    }

    func remove(entry: BrewfileEntry, brewfileURL: URL) {
        remove(entries: [entry], brewfileURL: brewfileURL)
    }

    /// Remove the entries for these packages, matched by name and kind.
    /// A package with no entry is skipped. Used after an uninstall, with
    /// only the packages that brew actually uninstalled.
    func remove(packages: [(name: String, kind: PackageKind)], brewfileURL: URL) {
        let ids = Set(packages.map { "\($0.kind.rawValue):\($0.name)" })
        remove(entries: allEntries.filter { ids.contains($0.id) }, brewfileURL: brewfileURL)
    }

    func remove(entries: [BrewfileEntry], brewfileURL: URL) {
        guard !entries.isEmpty else { return }
        pushUndo()
        let removeIDs = Set(entries.map(\.id))
        nodes.removeAll {
            if case .entry(let e) = $0 { return removeIDs.contains(e.id) }
            return false
        }
        selectedEntryIDs.subtract(removeIDs)
        save(to: brewfileURL)
    }

    /// Renames a section: each of its `## ` lines says the new name. A name
    /// another section has is refused, rather than make two sections one.
    func renameSection(from oldName: String, to newName: String, brewfileURL: URL) {
        let name = Self.sectionName(typed: newName)
        guard !name.isEmpty, name != oldName else { return }
        guard headerIndex(of: name, in: nodes) == nil else {
            error = "The Brewfile already has a section named “\(name)”."
            return
        }
        var renamed = nodes
        var didChange = false
        for i in renamed.indices {
            if case .comment(let raw) = renamed[i], BrewfileParser.sectionName(raw) == oldName {
                renamed[i] = .comment(BrewfileParser.header(name))
                didChange = true
            }
        }
        guard didChange else { return }
        pushUndo()
        nodes = BrewfileParser.resection(renamed)
        save(to: brewfileURL)
    }

    /// Removes a section: its `## ` lines and every entry in it. Its prose
    /// stays, since a note at a section's end can be about the sections
    /// after it, as mrk's note above the cask sections is.
    func deleteSection(_ name: String, brewfileURL: URL) {
        let kept = nodes.filter { node in
            switch node {
            case .comment(let raw): return BrewfileParser.sectionName(raw) != name
            case .entry(let e): return e.section != name
            case .blank, .unknown: return true
            }
        }
        guard kept.count != nodes.count else { return }
        pushUndo()
        nodes = BrewfileParser.resection(kept)
        // Drop selection IDs for entries we removed
        let liveIDs = Set(allEntries.map(\.id))
        selectedEntryIDs = selectedEntryIDs.intersection(liveIDs)
        save(to: brewfileURL)
    }

    /// Moves entries to a section, each where sync would file it there: in
    /// name order among the section's entries. A section the Brewfile lacks
    /// is made where sync makes one (`BrewfileParser.newSectionIndex`).
    func move(entries: [BrewfileEntry], to section: String, brewfileURL: URL) {
        let name = Self.sectionName(typed: section)
        guard !name.isEmpty, !entries.isEmpty else { return }
        pushUndo()

        let moveIDs = Set(entries.map(\.id))
        var moving: [BrewfileEntry] = []
        var remaining: [BrewfileNode] = []
        for node in nodes {
            if case .entry(let e) = node, moveIDs.contains(e.id) {
                var updated = e
                updated.section = name
                moving.append(updated)
            } else {
                remaining.append(node)
            }
        }
        moving.sort { BrewfileParser.sortsBefore($0.name, $1.name) }

        if let header = headerIndex(of: name, in: remaining) {
            for entry in moving {
                let index = BrewfileParser.insertionIndex(for: entry.name, inSectionAt: header, of: remaining)
                remaining.insert(.entry(entry), at: index)
            }
        } else {
            let block = [BrewfileNode.comment(BrewfileParser.header(name))] + moving.map { BrewfileNode.entry($0) }
            if let before = BrewfileParser.newSectionIndex(for: name, in: remaining) {
                remaining.insert(contentsOf: block + [.blank], at: before)
            } else {
                if !remaining.isEmpty { remaining.append(.blank) }
                remaining.append(contentsOf: block)
            }
        }

        nodes = BrewfileParser.resection(remaining)
        save(to: brewfileURL)
    }

    /// A section's name as it was typed: its first line, without a `## ` typed
    /// before it (sync refuses a name that starts with #), at most 100
    /// characters. Empty when nothing is left.
    nonisolated static func sectionName(typed: String) -> String {
        let line = typed.components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        let name = line.drop { $0 == "#" || $0.isWhitespace }.trimmingCharacters(in: .whitespaces)
        return String(name.prefix(100))
    }

    // MARK: - Private

    private func pushUndo() {
        undoStack.append(nodes)
        redoStack.removeAll()
    }

    /// The first `## ` line that starts the section `name`: the one sync adds to.
    private func headerIndex(of name: String, in nodes: [BrewfileNode]) -> Int? {
        nodes.firstIndex { node in
            if case .comment(let raw) = node { return BrewfileParser.sectionName(raw) == name }
            return false
        }
    }

    private func save(to url: URL) {
        if let reason = writeGuard?() {
            self.error = reason
            if let previous = undoStack.popLast() {
                nodes = previous
            }
            return
        }
        do {
            try BrewfileParser.write(nodes: nodes, to: url)
            onSave?()
        } catch {
            self.error = "Failed to save Brewfile: \(error.localizedDescription)"
            // Roll back the mutation so in-memory state stays consistent with the file
            if let previous = undoStack.popLast() {
                nodes = previous
            }
        }
    }
}
