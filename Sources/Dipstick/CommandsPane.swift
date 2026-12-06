import SwiftUI

/// mrk-menu's commands, in its groups, from `mrk-menu --json`. Each row runs
/// its command exactly as it shows it, in the checkout, as mrk-menu does, in
/// Dipstick's console. The pinned ones show again in a section of their own
/// at the top, and in the menu bar's Commands menu.
struct CommandsPane: View {
    @Bindable var model: SettingsModel

    private var commands: CommandsModel { model.commands }

    var body: some View {
        @Bindable var commands = model.commands
        VStack(spacing: 0) {
            PaneNote(text: "mrk-menu's commands, from mrk-menu --json. Each runs exactly as shown, in the mrk checkout, "
                     + "in Dipstick's console, after it asks. "
                     + "Unlike a fix, a command here never opens a pane or the Homebrew window instead. "
                     + "Pin the ones you run often: they show at the top here, and in the menu bar's Commands menu.")
            Divider()
            PhaseView(phase: commands.phase, retry: { await commands.load() }) {
                let shown = commands.shown
                if shown.isEmpty {
                    ContentUnavailableView.search(text: commands.search)
                } else {
                    List {
                        let pinned = commands.shownPinned
                        if !pinned.isEmpty {
                            Section("Pinned") {
                                ForEach(pinned) { command in row(command) }
                            }
                        }
                        ForEach(shown) { category in
                            Section(category.name) {
                                ForEach(category.commands) { command in row(command) }
                            }
                        }
                    }
                }
            }
        }
        .searchable(text: $commands.search, placement: .toolbar, prompt: "Filter commands")
        .navigationTitle("Commands")
        .navigationSubtitle(commands.phase == .loaded ? commands.subtitle : "")
        .toolbar {
            ToolbarItemGroup {
                RefreshButton(action: { await commands.load() }, busy: commands.phase.isLoading)
            }
        }
        .task { if commands.phase == .idle { await commands.load() } }
    }

    private func row(_ command: CommandCatalog.Command) -> some View {
        CommandRow(command: command, busy: model.isDeciding, pinned: commands.isPinned(command),
                   togglePin: { commands.togglePin(command) },
                   run: { model.run(command) })
    }
}

/// One command: its line, what it does, its pin, and Run….
private struct CommandRow: View {
    let command: CommandCatalog.Command
    let busy: Bool
    let pinned: Bool
    let togglePin: () -> Void
    let run: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(command.name)
                    .font(.body.monospaced())
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                Text(command.description)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if !command.typeToConfirm.isEmpty {
                Badge(text: "asks for “\(command.typeToConfirm)”", color: .red)
                    .help("Runs only after you type \(command.typeToConfirm), as mrk-menu asks")
            }
            Button(action: togglePin) {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? Color.accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(pinned ? "Unpin" : "Pin")
            .help(pinned ? "Unpin: take it off the top of this list and out of the menu bar's Commands menu"
                         : "Pin: show it at the top of this list and in the menu bar's Commands menu")
            Button("Run…", action: run)
                .disabled(busy)
                .help("Run \(command.command) in Dipstick's console, in the mrk checkout")
        }
        .padding(.vertical, 2)
    }
}
