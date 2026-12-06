import Foundation

// The Homebrew window has mrk's own scripts make the decisions sync makes —
// which packages count as untracked, where a new entry goes, what its picker
// description says, what may be pruned — instead of making them itself.
// mrk's bash carries the safety checks (sync-ignore, never pruning when
// `brew list` fails, never guessing a formula's section), and a second copy
// of them here would drift. Barkeep did the same, as its mrk mode, until
// Dipstick took it in.

extension MrkCheckout {
    var brewfile: URL     { file("Brewfile") }
    var descriptions: URL { file("tools/picker/descriptions.tsv") }

    /// What the Homebrew window runs and reads, beside the Brewfile. They are
    /// not in `scripts`, so an mrk without them keeps mrk Settings, and the
    /// Homebrew window says to pull.
    static let homebrewFiles = ["scripts/sync", "scripts/check-picker-desc", "tools/picker/descriptions.tsv"]

    /// The first of the Brewfile and `homebrewFiles` that the checkout lacks,
    /// or nil. The scripts must be executable.
    func homebrewMissing(fileManager: FileManager = .default) -> String? {
        if !fileManager.fileExists(atPath: brewfile.path) { return "Brewfile" }
        return Self.homebrewFiles.first { path in
            path.hasPrefix("scripts/")
                ? !fileManager.isExecutableFile(atPath: file(path).path)
                : !fileManager.fileExists(atPath: file(path).path)
        }
    }

    /// The sections sync accepts for a formula, as their `## ` lines name
    /// them: every one but Taps and the cask sections. These are the names
    /// sync's own prompt offers; sync checks the one it is given in any case.
    static func formulaSections(in nodes: [BrewfileNode]) -> [String] {
        var names: [String] = []
        for case .comment(let raw) in nodes {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("## ") else { continue }
            let name = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name != "Taps", !name.hasPrefix("Casks"),
                  !names.contains(name) else { continue }
            names.append(name)
        }
        return names
    }
}

/// One line of `sync --check --details`: a package sync would offer to add,
/// or a Brewfile entry it would offer to prune.
struct MrkCandidate: Identifiable, Hashable, Sendable {
    enum Action: String, Sendable { case add, prune }

    let action: Action
    let kind: PackageKind
    let name: String
    /// For an add, the section sync files a cask under (empty for a formula,
    /// whose section sync asks for). For a prune, the entry's section.
    let section: String
    /// Why a cask goes to its section.
    let reason: String
    /// The words the description table holds after an add, or holds now for
    /// a prune. Empty when there are none.
    let description: String

    var id: String { "\(action.rawValue):\(kind.rawValue):\(name)" }

    /// Parses the output of `sync --check` with or without `--details`: tab
    /// separated, three fields, then section, reason and description, each
    /// field escaped as `MrkText` undoes. A line that is not one of these is
    /// skipped, and a field added after the six is ignored, so a later sync
    /// can add one without breaking this.
    static func parse(_ output: String) -> [MrkCandidate] {
        MrkText.lines(output).compactMap { line in
            guard let fields = MrkText.fields(line),
                  fields.count >= 3,
                  let action = Action(rawValue: fields[0]),
                  !fields[2].isEmpty
            else { return nil }
            let kind: PackageKind
            switch fields[1] {
            case "formula": kind = .formula
            case "cask":    kind = .cask
            default:        return nil
            }
            func field(_ i: Int) -> String { i < fields.count ? fields[i] : "" }
            return MrkCandidate(action: action, kind: kind, name: fields[2],
                                section: field(3), reason: field(4), description: field(5))
        }
    }
}

/// Quoting for a word of a command line that zsh runs in the console.
enum ShellQuote {
    /// WORD as zsh reads it back: unchanged when it holds only characters
    /// that mean nothing to the shell, and in single quotes otherwise. `=`
    /// is not one: zsh expands a word that starts with it to a command's path.
    static func quote(_ word: String) -> String {
        let plain = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@+:,./_-")
        if !word.isEmpty, word.unicodeScalars.allSatisfy(plain.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The words as one command line.
    static func line(_ words: [String]) -> String {
        words.map(quote).joined(separator: " ")
    }
}
