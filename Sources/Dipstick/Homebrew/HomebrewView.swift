import SwiftUI

/// The Homebrew window: mrk's Brewfile and what Homebrew has that it lacks,
/// in three columns, with the actions in the inspector. It was Barkeep's
/// window, in its mrk mode, until Dipstick took it in.
struct HomebrewView: View {
    @Bindable var homebrew: HomebrewModel
    let status: StatusModel

    @State private var showInspector = true
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    /// The screen's height, while it shows. Not kept: the window remembers
    /// nothing in the app's defaults.
    @State private var consoleHeight: CGFloat = 280

    /// The run on the window's own screen: a command the window started.
    private var homebrewSession: ConsoleSession? {
        status.consoleInHomebrew ? status.console : nil
    }

    private var brewfileVM: BrewfileViewModel { homebrew.brewfile }
    private var untrackedVM: UntrackedViewModel { homebrew.untracked }

    var body: some View {
        VStack(spacing: 0) {
            // A command started elsewhere runs in the console's window.
            if let console = status.console, console.isRunning, !status.consoleInHomebrew {
                ConsoleBusyBanner(session: console, status: status,
                                  note: "The Homebrew window waits for it.")
                Divider()
            }
            if let problem = homebrew.problem {
                ContentUnavailableView("No mrk checkout", systemImage: "folder.badge.questionmark",
                                       description: Text(problem))
            } else {
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        mainWindow
                        if let session = homebrewSession, homebrew.showsConsole {
                            consoleScreen(session, height: geometry.size.height)
                        }
                    }
                }
            }
        }
        .onChange(of: brewfileVM.error) { _, message in
            guard let message else { return }
            homebrew.alertMessage = message
            brewfileVM.error = nil
        }
        .onChange(of: homebrew.tab) { _, tab in
            guard tab == .untracked else { return }
            Task { await homebrew.refreshDrift() }
        }
        .onChange(of: brewfileVM.selectedEntryIDs) { _, _ in
            if let entry = brewfileVM.selectedEntry {
                Task { await brewfileVM.loadDetail(for: entry) }
            } else {
                brewfileVM.selectedDetail = nil
                brewfileVM.isLoadingDetail = false
            }
        }
        .onChange(of: untrackedVM.selectedPackageIDs) { _, _ in
            if let pkg = untrackedVM.selectedPackage {
                Task { await untrackedVM.loadDetail(for: pkg) }
            }
        }
        .alert("Error", isPresented: Binding(
            get: { homebrew.alertMessage != nil },
            set: { if !$0 { homebrew.alertMessage = nil } }
        )) {
            Button("OK") { homebrew.alertMessage = nil }
        } message: {
            Text(homebrew.alertMessage ?? "")
        }
    }

    // MARK: - Main layout

    /// The screen below the lists, at least 200 pt tall, and never so tall
    /// that the lists get less than 320.
    @ViewBuilder
    private func consoleScreen(_ session: ConsoleSession, height available: CGFloat) -> some View {
        let range: ClosedRange<CGFloat> = 200...max(200, available - 320)
        HomebrewConsoleView(session: session, hide: { homebrew.showsConsole = false })
            .frame(height: HomebrewConsoleDivider.clamp(consoleHeight, to: range))
            // Over the screen, drawn after it and after the lists, so nothing
            // covers any of its grip.
            .overlay(alignment: .top) {
                HomebrewConsoleDivider(height: $consoleHeight, range: range)
            }
    }

    private var mainWindow: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: $homebrew.tab) {
                NavigationLink(value: HomebrewModel.Tab.brewfile) {
                    Label("Brewfile", systemImage: "doc.text")
                }
                NavigationLink(value: HomebrewModel.Tab.untracked) {
                    Label("Untracked", systemImage: "questionmark.folder")
                }
            }
            .navigationTitle("Categories")
        } content: {
            Group {
                if homebrew.tab == .brewfile {
                    BrewfileListView(vm: brewfileVM, brewfileURL: homebrew.checkout.brewfile) { entries in
                        Task { await homebrew.remove(entries) }
                    }
                } else {
                    UntrackedListView(vm: untrackedVM, outdatedNames: brewfileVM.outdatedNames)
                }
            }
            .navigationTitle(homebrew.tab.rawValue)
            // The console may be changing what the lists show.
            .disabled(status.isConsoleRunning)
        } detail: {
            detailPanel
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Brewfile")
                .navigationSubtitle(status.tilde(homebrew.checkout.root.path))
                .inspector(isPresented: $showInspector) {
                    ActionPanelView(homebrew: homebrew,
                                    mode: homebrew.tab == .untracked ? .installed : .brewfile)
                        .inspectorColumnWidth(min: 220, ideal: 240, max: 300)
                }
                .toolbar { toolbarContent }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if brewfileVM.isLoading || homebrew.isChecking || homebrew.isDeciding {
            ToolbarItem(placement: .automatic) {
                ProgressView().controlSize(.small)
            }
        }

        if !brewfileVM.outdatedNames.isEmpty {
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await homebrew.runBrew([["upgrade"] + Array(brewfileVM.outdatedNames).sorted()]) }
                } label: {
                    Label("\(brewfileVM.outdatedNames.count) updates", systemImage: "arrow.up.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.orange)
                }
                .disabled(homebrew.isBusy)
                .help("Upgrade every outdated package of the Brewfile, in Dipstick's console")
            }
        }

        if untrackedVM.untrackedCount > 0 {
            ToolbarItem(placement: .automatic) {
                Label("\(untrackedVM.untrackedCount) untracked", systemImage: "questionmark.circle.fill")
                    .toolbarBadge()
                    .help("Installed packages the Brewfile lacks, as sync reports them")
            }
        }

        ToolbarItem(placement: .automatic) {
            Toggle(isOn: $homebrew.pushesBrewfileChanges) {
                Label("Commit and Push", systemImage: "arrow.up.doc")
            }
            .toggleStyle(.button)
            .help(homebrew.pushesBrewfileChanges
                  ? "Commit and Push Brewfile Changes is on: an add or a prune runs sync --push in the console, which commits the Brewfile and the descriptions and pushes that commit"
                  : "Commit and Push Brewfile Changes is off: an add or a prune changes the Brewfile and commits nothing; mrk-push commits it")
        }

        ToolbarItem(placement: .automatic) {
            Button {
                Task { await homebrew.reloadAll() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(homebrew.isBusy)
            .help("Read the Brewfile and sync's drift again")
        }

        if homebrewSession != nil {
            ToolbarItem(placement: .automatic) {
                Toggle(isOn: $homebrew.showsConsole) {
                    Label("Console", systemImage: "terminal")
                }
                .toggleStyle(.button)
                .help(homebrew.showsConsole ? "Hide the screen"
                                            : "Show the screen, with the last command the window ran")
            }
        }

        ToolbarItem(placement: .automatic) {
            Button {
                showInspector.toggle()
            } label: {
                Image(systemName: "sidebar.trailing")
            }
            .help("Show or hide the actions")
        }
    }

    // MARK: - Detail panel

    @ViewBuilder
    private var detailPanel: some View {
        if homebrew.tab == .untracked {
            if untrackedVM.selectedPackages.count > 1 {
                MultiSelectSummary(count: untrackedVM.selectedPackages.count,
                                   names: untrackedVM.selectedPackages.map(\.name))
            } else if let pkg = untrackedVM.selectedPackage {
                PackageDetailView(package: pkg)
            } else {
                EmptyStateView()
            }
        } else if brewfileVM.selectedEntries.count > 1 {
            MultiSelectSummary(count: brewfileVM.selectedEntries.count,
                               names: brewfileVM.selectedEntries.map(\.name))
        } else if let entry = brewfileVM.selectedEntry {
            if brewfileVM.isLoadingDetail {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                detailView(for: brewfileVM.selectedDetail, fallbackName: entry.name,
                           fallbackKind: entry.kind, section: entry.section)
            }
        } else {
            EmptyStateView()
        }
    }

    @ViewBuilder
    private func detailView(for pkg: BrewPackage?, fallbackName: String,
                            fallbackKind: PackageKind, section: String) -> some View {
        let resolved = pkg ?? BrewPackage(name: fallbackName, kind: fallbackKind)
        let display = {
            var p = resolved
            p.isInBrewfile = true
            if p.brewfileSection == nil { p.brewfileSection = section }
            if !p.outdated { p.outdated = brewfileVM.outdatedNames.contains(p.name) }
            return p
        }()
        PackageDetailView(package: display)
    }
}

private extension Label {
    /// A label in the toolbar that is not a button. A button brings its own
    /// inset; a label has none, so on macOS 26 its icon touched the edge of
    /// the glass that groups the toolbar's items. The padding is the inset a
    /// toolbar button has.
    func toolbarBadge() -> some View {
        labelStyle(.titleAndIcon)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
    }
}
