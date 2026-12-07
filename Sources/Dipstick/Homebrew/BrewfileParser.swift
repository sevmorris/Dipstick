import Foundation

/// mrk's Brewfile, line by line, and the sections its `## ` lines make.
///
/// A section is a `## ` line, as mrk's sync reads one (`^##[[:space:]](.+)`):
/// `## Repo essentials` is the section Repo essentials. Every other comment
/// is prose, which belongs to the section it sits in, as mrk's notes above
/// coreutils and above the cask sections do. Barkeep took any comment for a
/// section, which mrk's Brewfile is not written for: its prose showed as
/// sections, and a section renamed or made in the window was written as a
/// `# ` line, which sync does not read as one.
enum BrewfileParser {

    /// The section of the entries above the first `## ` line. mrk's Brewfile
    /// starts with `## Taps`, so it has none.
    static let unsectioned = "General"

    // MARK: - Parse

    static func parse(url: URL) throws -> [BrewfileNode] {
        let content = try String(contentsOf: url, encoding: .utf8)
        return parse(string: content)
    }

    static func parse(string: String) -> [BrewfileNode] {
        var nodes: [BrewfileNode] = []
        var currentSection = unsectioned

        let lines = string.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            // Drop the trailing empty element that split always produces
            if i == lines.count - 1 && line.trimmingCharacters(in: .whitespaces).isEmpty { continue }

            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                nodes.append(.blank)
            } else if trimmed.hasPrefix("#") {
                if let name = sectionName(line) { currentSection = name }
                nodes.append(.comment(line))
            } else if let entry = parseEntry(line: trimmed, section: currentSection) {
                nodes.append(.entry(entry))
            } else {
                nodes.append(.unknown(line))
            }
        }
        return nodes
    }

    /// The section a line starts, or nil for any other line: `##`, then a
    /// space or a tab, then the name. `### ` and `# ` lines are prose. The
    /// name is trimmed, as sync's --section matches it.
    static func sectionName(_ rawLine: String) -> String? {
        let line = rawLine.drop { $0 == " " || $0 == "\t" }
        guard line.hasPrefix("##"), let gap = line.dropFirst(2).first, gap == " " || gap == "\t"
        else { return nil }
        let name = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// The line that starts the section `name`.
    static func header(_ name: String) -> String { "## \(name)" }

    /// brew "name", cask "name" or tap "org/name", and whatever follows.
    private static let entryPattern = try! NSRegularExpression(pattern: #"^(brew|cask|tap)\s+"([^"]+)""#)

    private static func parseEntry(line: String, section: String) -> BrewfileEntry? {
        guard
            let match = entryPattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
            let kindRange = Range(match.range(at: 1), in: line),
            let nameRange = Range(match.range(at: 2), in: line)
        else { return nil }

        let kindStr = String(line[kindRange])
        let name    = String(line[nameRange])

        let kind: PackageKind
        switch kindStr {
        case "brew": kind = .formula
        case "cask": kind = .cask
        case "tap":  kind = .tap
        default: return nil
        }

        return BrewfileEntry(name: name, kind: kind, section: section, rawLine: line)
    }

    // MARK: - Write (lossless)

    static func write(nodes: [BrewfileNode], to url: URL) throws {
        let content = nodes.map { $0.rawLine }.joined(separator: "\n") + "\n"
        let reparsed = parse(string: content)
        let originalCount = entries(from: nodes).count
        let reparsedCount = entries(from: reparsed).count
        guard reparsedCount == originalCount else {
            throw CocoaError(.fileWriteUnknown)
        }
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Helpers

    static func entries(from nodes: [BrewfileNode]) -> [BrewfileEntry] {
        nodes.compactMap {
            if case .entry(let e) = $0 { return e }
            return nil
        }
    }

    /// Re-derive `entry.section` from the current `## ` lines — call after
    /// changing or moving them, so entries reflect the new section context.
    /// Cheap because `parse` is just a regex scan; selection survives since
    /// `BrewfileEntry.id` is computed.
    static func resection(_ nodes: [BrewfileNode]) -> [BrewfileNode] {
        let content = nodes.map { $0.rawLine }.joined(separator: "\n") + "\n"
        return parse(string: content)
    }

    /// The entries grouped by section for display, in the order each section
    /// first appears. Two `## ` lines with one name are one section, as sync
    /// reads them; a section with no entries is not listed.
    static func sections(from nodes: [BrewfileNode]) -> [(name: String, entries: [BrewfileEntry])] {
        var order: [String] = []
        var grouped: [String: [BrewfileEntry]] = [:]
        for entry in entries(from: nodes) {
            if grouped[entry.section] == nil { order.append(entry.section) }
            grouped[entry.section, default: []].append(entry)
        }
        return order.map { (name: $0, entries: grouped[$0] ?? []) }
    }

    /// Where `name` goes in the section that starts at `header`, as sync
    /// files an entry it adds: before the first entry whose name sorts after
    /// it, by byte; else after the section's last entry, not after the prose
    /// that can close it (mrk's note above the cask sections closes the
    /// section before them); else after whatever the section holds.
    static func insertionIndex(for name: String, inSectionAt header: Int, of nodes: [BrewfileNode]) -> Int {
        let start = header + 1
        let end = nodes[start...].firstIndex { node in
            if case .comment(let raw) = node { return sectionName(raw) != nil }
            return false
        } ?? nodes.endIndex
        let body = nodes[start..<end]
        if let after = body.firstIndex(where: { node in
            guard case .entry(let entry) = node else { return false }
            return sortsBefore(name, entry.name)
        }) {
            return after
        }
        if let last = body.lastIndex(where: { if case .entry = $0 { return true } else { return false } }) {
            return last + 1
        }
        if let last = body.lastIndex(where: { if case .blank = $0 { return false } else { return true } }) {
            return last + 1
        }
        return start
    }

    /// Where a new section `name` goes, as sync places one: a cask section
    /// among the other cask sections, before the first whose line sorts after
    /// its own, so the note above them stays on top; any other section, and a
    /// cask section that sorts last, at the end (nil).
    static func newSectionIndex(for name: String, in nodes: [BrewfileNode]) -> Int? {
        let casks = header("Casks - ")
        let line = header(name)
        guard line.hasPrefix(casks) else { return nil }
        return nodes.firstIndex { node in
            guard case .comment(let raw) = node, sectionName(raw) != nil else { return false }
            let other = raw.trimmingCharacters(in: .whitespaces)
            return other.hasPrefix(casks) && sortsBefore(line, other)
        }
    }

    /// Whether `a` sorts before `b` byte by byte, as sync's Python compares
    /// names.
    static func sortsBefore(_ a: String, _ b: String) -> Bool {
        a.utf8.lexicographicallyPrecedes(b.utf8)
    }
}
