import SwiftUI

/// The Homebrew window's inspector: what can be done with the selection.
/// brew runs in Dipstick's console, and sync's decisions go through
/// `HomebrewModel.decide`.
struct ActionPanelView: View {
    enum Mode { case brewfile, installed }

    let homebrew: HomebrewModel
    var mode: Mode

    private var brewfileVM: BrewfileViewModel { homebrew.brewfile }
    private var untrackedVM: UntrackedViewModel { homebrew.untracked }

    @State private var addToSection = ""
    @State private var newSectionText = ""
    /// The packages of a bulk add waiting on the formula section.
    @State private var pendingAdd: PendingAdd? = nil
    /// Set while Remove asks brew which casks it can forget.
    @State private var askingBrew = false

    private struct PendingAdd: Identifiable {
        let id = UUID()
        let packages: [BrewPackage]
    }

    /// Brewfile entries waiting on the uninstall question.
    @State private var pendingUninstall: [BrewfileEntry] = []
    @State private var showUninstallDialog = false
    /// Brewfile entries waiting on the remove question, asked when Homebrew
    /// has some of them installed.
    @State private var pendingRemove: PendingRemove? = nil
    @State private var showRemoveDialog = false

    private struct PendingRemove {
        /// Every entry Remove was pressed for.
        let entries: [BrewfileEntry]
        /// The ones Homebrew has installed, which the question is about.
        let installed: [BrewfileEntry]
        /// Each installed one is a cask Homebrew can forget while its app
        /// stays (HomebrewRecord.canForget).
        let canKeepApps: Bool

        /// The others, removed as Remove always has: taps, and packages
        /// that are not installed.
        var rest: [BrewfileEntry] {
            let installedIDs = Set(installed.map(\.id))
            return entries.filter { !installedIDs.contains($0.id) }
        }
    }

    private var busy: Bool { homebrew.isBusy || askingBrew }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("ACTIONS")
                .font(.system(size: 10, weight: .semibold))
                .kerning(0.5)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    content
                }
                .padding(12)
            }
        }
        .confirmationDialog(uninstallTitle, isPresented: $showUninstallDialog,
                            titleVisibility: .visible, presenting: pendingUninstall) { entries in
            Button("Uninstall and Remove from Brewfile", role: .destructive) {
                Task { await homebrew.uninstall(Self.packages(entries), removeFromBrewfile: true) }
            }
            Button("Uninstall, Keep in Brewfile") {
                Task { await homebrew.uninstall(Self.packages(entries), removeFromBrewfile: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { entries in
            Text(entries.count == 1
                 ? "Removing its Brewfile entry too stops brew bundle from installing it again."
                 : "Removing their Brewfile entries too stops brew bundle from installing them again.")
        }
        .confirmationDialog(removeTitle, isPresented: $showRemoveDialog,
                            titleVisibility: .visible, presenting: pendingRemove) { pending in
            let one = pending.installed.count == 1
            Button(one ? "Remove and Uninstall" : "Remove and Uninstall \(pending.installed.count)",
                   role: .destructive) {
                Task {
                    await homebrew.uninstall(Self.packages(pending.installed), removeFromBrewfile: true)
                    await homebrew.remove(pending.rest)
                }
            }
            if pending.canKeepApps {
                Button(one ? "Remove and Keep the App Outside Homebrew"
                           : "Remove and Keep the Apps Outside Homebrew") {
                    Task {
                        await homebrew.forget(pending.installed)
                        await homebrew.remove(pending.rest)
                    }
                }
            }
            Button("Remove from Brewfile Only") {
                Task { await homebrew.remove(pending.entries) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(removeMessage(pending))
        }
        .sheet(item: $pendingAdd) { pending in
            let formulae = pending.packages.filter { $0.kind == .formula }
            SectionNameSheet(
                title: formulae.count == 1
                    ? "Add \(formulae[0].name) to which section?"
                    : "Add \(formulae.count) formulae to which section?",
                message: "mrk's sync files each cask by its app's category, and asks for a formula's section.",
                confirmLabel: "Add",
                choices: MrkCheckout.formulaSections(in: brewfileVM.nodes)
            ) { section in
                Task { await homebrew.decide(addCommands(pending.packages, section: section)) }
            }
        }
    }

    private static func packages(_ entries: [BrewfileEntry]) -> [(name: String, kind: PackageKind)] {
        entries.map { ($0.name, $0.kind) }
    }

    /// One `sync --add` for each package; a formula goes in `section`.
    private func addCommands(_ packages: [BrewPackage], section: String?) -> [MrkCommand] {
        packages.map {
            .syncAdd(name: $0.name, kind: $0.kind, section: $0.kind == .formula ? section : nil, push: false)
        }
    }

    private var uninstallTitle: String {
        pendingUninstall.count == 1
            ? "Uninstall \(pendingUninstall[0].name)?"
            : "Uninstall \(pendingUninstall.count) packages?"
    }

    /// Uninstall from the Brewfile view: ask first whether the entries go too.
    private func confirmUninstall(_ entries: [BrewfileEntry]) {
        guard !entries.isEmpty else { return }
        pendingUninstall = entries
        showUninstallDialog = true
    }

    /// Remove from Brewfile. An entry whose package Homebrew has installed
    /// would leave it installed and upgraded, so the window asks first what
    /// happens to it: uninstall it, keep its app outside Homebrew, or leave
    /// it to Homebrew. With none installed it removes them at once.
    private func confirmRemove(_ entries: [BrewfileEntry]) async {
        guard !busy, !entries.isEmpty else { return }
        guard let prefix = try? BrewRunner.shared.prefix() else {
            await homebrew.remove(entries)
            return
        }
        let installed = entries.filter {
            HomebrewRecord.isInstalled(name: $0.name, kind: $0.kind, prefix: prefix)
        }
        guard !installed.isEmpty else {
            await homebrew.remove(entries)
            return
        }
        var canKeepApps = false
        if installed.allSatisfy({ $0.kind == .cask }) {
            askingBrew = true
            let forgettable = await BrewRunner.shared.forgettableCasks(installed.map(\.name))
            askingBrew = false
            canKeepApps = installed.allSatisfy { forgettable.contains(HomebrewRecord.shortName($0.name)) }
        }
        pendingRemove = PendingRemove(entries: entries, installed: installed, canKeepApps: canKeepApps)
        showRemoveDialog = true
    }

    private var removeTitle: String {
        guard let entries = pendingRemove?.entries else { return "" }
        return entries.count == 1
            ? "Remove \(entries[0].name) from the Brewfile?"
            : "Remove \(entries.count) entries from the Brewfile?"
    }

    private func removeMessage(_ pending: PendingRemove) -> String {
        let installed = pending.installed
        let one = installed.count == 1
        let name = one ? installed[0].name : ""
        var message = one
            ? "Homebrew has \(name) installed. Removed from the Brewfile only, it stays installed and Homebrew goes on upgrading it."
            : "Homebrew has \(installed.count) of them installed. Removed from the Brewfile only, they stay installed and Homebrew goes on upgrading them."
        if pending.canKeepApps {
            message += one
                ? " Keeping the app outside Homebrew leaves it in Applications and makes Homebrew forget it, so you update it yourself."
                : " Keeping the apps outside Homebrew leaves them in Applications and makes Homebrew forget them, so you update them yourself."
        } else if installed.allSatisfy({ $0.kind == .cask }) {
            message += one
                ? " Homebrew cannot forget \(name) and leave it working, since it installs more than an app."
                : " Homebrew cannot forget them all and leave them working, since one or more installs more than an app."
        }
        return message
    }

    // MARK: - Content dispatch

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .installed: installedContent
        case .brewfile:  brewfileContent
        }
    }

    @ViewBuilder
    private var installedContent: some View {
        let selected = untrackedVM.selectedPackages
        if selected.count > 1 {
            bulkUntrackedActions(selected)
        } else if let pkg = selected.first {
            if pkg.isInBrewfile {
                notInstalledActions(pkg: pkg)
            } else {
                addView(pkg: pkg)
            }
        } else {
            placeholder
        }
    }

    @ViewBuilder
    private var brewfileContent: some View {
        let selected = brewfileVM.selectedEntries
        if selected.count > 1 {
            bulkBrewfileActions(selected)
        } else if let entry = selected.first {
            if entry.kind == .tap {
                tapActions(entry: entry)
            } else {
                packageActions(entry: entry)
            }
        } else {
            placeholder
        }
    }

    // MARK: - Single selection (Brewfile)

    @ViewBuilder
    private func tapActions(entry: BrewfileEntry) -> some View {
        let isActive = brewfileVM.activeTaps.contains(entry.name)
        if isActive {
            Text("Tap is active.")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
            actionButton("Untap", icon: "minus.circle", role: .destructive) {
                Task { await homebrew.runBrew([["untap", entry.name]]) }
            }
        } else {
            Text("Tap is not active.")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
            actionButton("Tap", icon: "arrow.down.circle") {
                Task { await homebrew.runBrew([["tap", entry.name]]) }
            }
        }

        Divider().padding(.vertical, 2)

        actionButton("Remove from Brewfile", icon: "minus.circle", role: .destructive) {
            Task { await homebrew.remove([entry]) }
        }
    }

    /// brew's arguments for a package of KIND: --cask for a cask, so a name
    /// that is both is never left to brew to choose.
    private static func arguments(_ verb: String, _ name: String, _ kind: PackageKind) -> [String] {
        kind == .cask ? [verb, "--cask", name] : [verb, name]
    }

    @ViewBuilder
    private func packageActions(entry: BrewfileEntry) -> some View {
        if brewfileVM.outdatedNames.contains(entry.name) {
            actionButton("Upgrade", icon: "arrow.up.circle.fill", tint: .orange) {
                Task { await homebrew.runBrew([["upgrade", entry.name]]) }
            }
            Divider().padding(.vertical, 2)
        }

        if let detail = brewfileVM.selectedDetail, detail.isInstalled {
            if !detail.isBrewManaged && entry.kind == .cask {
                // App exists in /Applications but brew doesn't track it
                actionButton("Adopt", icon: "square.and.arrow.down.on.square", tint: .blue) {
                    Task { await homebrew.adopt(cask: entry.name) }
                }
            }

            actionButton("Reinstall", icon: "arrow.down.circle") {
                Task { await homebrew.runBrew([Self.arguments("reinstall", entry.name, entry.kind)]) }
            }

            actionButton("Uninstall…", icon: "trash", role: .destructive) {
                confirmUninstall([entry])
            }
        } else {
            actionButton("Install", icon: "arrow.down.circle") {
                Task { await homebrew.runBrew([Self.arguments("install", entry.name, entry.kind)]) }
            }
        }

        Divider().padding(.vertical, 2)

        actionButton("Remove from Brewfile…", icon: "minus.circle", role: .destructive) {
            Task { await confirmRemove([entry]) }
        }
    }

    // MARK: - Bulk (Brewfile)

    @ViewBuilder
    private func bulkBrewfileActions(_ selected: [BrewfileEntry]) -> some View {
        let outdated = selected.filter { brewfileVM.outdatedNames.contains($0.name) }
        let installable = selected.filter { $0.kind != .tap }

        bulkHeader(count: selected.count)

        if !outdated.isEmpty {
            actionButton("Upgrade Outdated (\(outdated.count))",
                         icon: "arrow.up.circle.fill", tint: .orange) {
                Task { await homebrew.runBrew([["upgrade"] + outdated.map(\.name)]) }
            }
            Divider().padding(.vertical, 2)
        }

        if !installable.isEmpty {
            actionButton("Uninstall \(installable.count)…", icon: "trash", role: .destructive) {
                confirmUninstall(installable)
            }
            Divider().padding(.vertical, 2)
        }

        actionButton("Remove \(selected.count) from Brewfile…",
                     icon: "minus.circle", role: .destructive) {
            Task { await confirmRemove(selected) }
        }
    }

    // MARK: - Untracked

    /// An untracked package: where sync would put it, Add, and Ignore.
    @ViewBuilder
    private func addView(pkg: BrewPackage) -> some View {
        let sections = MrkCheckout.formulaSections(in: brewfileVM.nodes)
        VStack(alignment: .leading, spacing: 8) {
            if pkg.kind == .cask {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Files under")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(pkg.mrkSection ?? "Its app's category")
                        .font(.body)
                    if !pkg.mrkReason.isEmpty {
                        Text(pkg.mrkReason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Picker("", selection: $addToSection) {
                    ForEach(sections, id: \.self) { Text($0).tag($0) }
                    Text("New Section…").tag(Self.newSectionSentinel)
                }
                .labelsHidden()
                if sections.isEmpty || addToSection == Self.newSectionSentinel {
                    TextField("Section name", text: $newSectionText)
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                }
            }

            actionButton("Add to Brewfile", icon: "plus.circle") {
                var section: String? = nil
                if pkg.kind == .formula {
                    let chosen = sections.isEmpty || addToSection == Self.newSectionSentinel
                        ? newSectionText
                        : (addToSection.isEmpty ? (sections.first ?? "") : addToSection)
                    section = chosen.trimmingCharacters(in: .whitespaces)
                    guard section?.isEmpty == false else { return }
                }
                let command = MrkCommand.syncAdd(name: pkg.name, kind: pkg.kind, section: section, push: false)
                Task { await homebrew.decide([command]) }
            }

            actionButton("Ignore", icon: "eye.slash") {
                Task { await homebrew.decide([.syncIgnore(name: pkg.name, kind: pkg.kind)]) }
            }
            Text("Ignore adds it to ~/.mrk/sync-ignore, so sync and Dipstick stop offering it. Homebrew keeps it installed and goes on upgrading it.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: pkg.id) { _, _ in
            addToSection = ""
            newSectionText = ""
        }
    }

    /// A Brewfile entry whose package is not installed: install it, or prune it.
    @ViewBuilder
    private func notInstalledActions(pkg: BrewPackage) -> some View {
        Text("In the Brewfile, not installed.")
            .font(.footnote)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)

        actionButton("Install", icon: "arrow.down.circle") {
            Task { await homebrew.runBrew([Self.arguments("install", pkg.name, pkg.kind)]) }
        }

        Divider().padding(.vertical, 2)

        actionButton("Remove from Brewfile", icon: "minus.circle", role: .destructive) {
            Task { await homebrew.decide([.syncPrune(name: pkg.name, kind: pkg.kind, push: false)]) }
        }
    }

    @ViewBuilder
    private func bulkUntrackedActions(_ selected: [BrewPackage]) -> some View {
        let adds = selected.filter { !$0.isInBrewfile }
        let prunes = selected.filter { $0.isInBrewfile }
        let outdated = adds.filter { brewfileVM.outdatedNames.contains($0.name) }

        bulkHeader(count: selected.count)

        if !outdated.isEmpty {
            actionButton("Upgrade Outdated (\(outdated.count))",
                         icon: "arrow.up.circle.fill", tint: .orange) {
                Task { await homebrew.runBrew([["upgrade"] + outdated.map(\.name)]) }
            }
            Divider().padding(.vertical, 2)
        }

        if !adds.isEmpty {
            actionButton("Add \(adds.count) to Brewfile", icon: "plus.circle") {
                if adds.contains(where: { $0.kind == .formula }) {
                    pendingAdd = PendingAdd(packages: adds)
                } else {
                    Task { await homebrew.decide(addCommands(adds, section: nil)) }
                }
            }
            actionButton("Ignore \(adds.count)", icon: "eye.slash") {
                Task { await homebrew.decide(adds.map { .syncIgnore(name: $0.name, kind: $0.kind) }) }
            }
            Divider().padding(.vertical, 2)
            actionButton("Uninstall \(adds.count)", icon: "trash", role: .destructive) {
                Task { await homebrew.uninstall(adds.map { ($0.name, $0.kind) }, removeFromBrewfile: false) }
            }
        }

        if !prunes.isEmpty {
            Divider().padding(.vertical, 2)
            actionButton("Remove \(prunes.count) from Brewfile", icon: "minus.circle", role: .destructive) {
                Task { await homebrew.decide(prunes.map { .syncPrune(name: $0.name, kind: $0.kind, push: false) }) }
            }
        }
    }

    // MARK: - Subviews

    private static let newSectionSentinel = "__new__"

    private var placeholder: some View {
        Text("Select a package\nto see actions.")
            .font(.footnote)
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 8)
    }

    private func bulkHeader(count: Int) -> some View {
        Text("\(count) packages selected")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 4)
    }

    @ViewBuilder
    private func actionButton(
        _ label: String,
        icon: String,
        role: ButtonRole? = nil,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Label(label, systemImage: icon)
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .foregroundStyle(
            tint.map { AnyShapeStyle($0) }
            ?? (role == .destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
        )
        .disabled(busy)
        .padding(.vertical, 2)
    }
}
