import AppKit
import SwiftUI

/// The console: a window that runs one command on a terminal of Dipstick's
/// own, and shows it on a phosphor screen (ConsoleScreenView.swift). It is a
/// window of its own (ConsoleWindow.swift), not a sheet, for the fixes of the
/// menu bar and the commands of mrk Settings alike: a sheet needs a window to
/// hang from, and the menu bar's closes as soon as it loses focus.
struct ConsoleWindowView: View {
    let session: ConsoleSession
    let close: () -> Void

    /// The colour of the tube, chosen from the console while you watch it.
    @AppStorage("consoleStyle", store: .app) private var styleRaw = PhosphorStyle.green.rawValue

    private var style: PhosphorStyle { PhosphorStyle(rawValue: styleRaw) ?? .green }

    var body: some View {
        VStack(spacing: 0) {
            header
            PhosphorScreen(style: style) {
                ConsoleScreenView(screen: session.screen, style: style,
                                  accepting: session.state == .running,
                                  onType: { session.type($0) },
                                  onResize: { session.resize(columns: $0, rows: $1) })
            }
            .padding(.horizontal, 16)
            footer
        }
        .frame(minWidth: Self.minimumSize.width, idealWidth: Self.minimumSize.width, maxWidth: .infinity,
               minHeight: Self.minimumSize.height, idealHeight: Self.idealHeight, maxHeight: .infinity)
        .onChange(of: styleRaw, initial: true) {
            let colors = ConsolePainter(style: style).reportedColors
            session.reportColors(foreground: colors.foreground, background: colors.background)
        }
    }

    /// The terminal is as many characters as the tube holds, and the window
    /// is never smaller than 80 × 22, the least mrk-menu draws in. A cell of
    /// SF Mono 15 is 9.27 × 18 pt; around the text are its inset, a scroller
    /// that always shows, and the bezel, which grows with the tube, to about
    /// 41 pt a side on a tube as tall as it is wide (ConsoleMetricsTests).
    static let minimumSize = NSSize(width: 920, height: 600)
    /// Tall enough for 24 rows and more, as a terminal window opens.
    static let idealHeight: CGFloat = 660

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .foregroundStyle(.secondary)
            Text(session.command)
                .font(.headline.monospaced())
            ConsoleBadge(session: session)
            Spacer()
            ConsoleStyleMenu(styleRaw: $styleRaw)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text(note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if session.isRunning {
                ConsoleStopButton(session: session)
            } else {
                Button("Done", action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }


    private var note: String {
        let after = session.pane.map { "Dipstick reads the \($0.title) pane and runs mrk-status again." }
            ?? "Dipstick runs mrk-status again."
        switch session.state {
        case .starting:
            return "Starting…"
        case .running:
            return "Type here to answer what it asks. ⌃C or ⌘. stops it."
        case .exited(0):
            return "It finished. \(after)"
        case .exited(let status) where status > 128:
            return "Signal \(status - 128) stopped it. \(after)"
        case .exited(let status):
            return "It exited \(status). \(after)"
        case .failed(let message):
            return message
        }
    }
}

/// How a run stands: running, done, stopped, or its exit status. The
/// console's window and the Homebrew window's screen both show it.
struct ConsoleBadge: View {
    let session: ConsoleSession

    var body: some View {
        switch session.state {
        case .starting, .running: Badge(text: "running", color: .blue)
        case .exited(0): Badge(text: "done", color: .green)
        case .exited(let status) where status > 128: Badge(text: "stopped", color: .orange)
        case .exited(let status): Badge(text: "exited \(status)", color: .red)
        case .failed: Badge(text: "did not start", color: .red)
        }
    }
}

/// Stop, then Stop Again, then Kill: each press sends a harder signal.
struct ConsoleStopButton: View {
    let session: ConsoleSession

    var body: some View {
        let (title, help): (String, String) = switch session.stops {
        case 0: ("Stop", "Send ⌃C, as a terminal does")
        case 1: ("Stop Again", "Send SIGTERM")
        default: ("Kill", "Send SIGKILL, which nothing can catch")
        }
        Button(title) { session.stop() }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(session.state != .running)
            .help(help)
    }
}

/// The screen's colour, chosen while you watch it: one setting
/// (`consoleStyle`) for every screen.
struct ConsoleStyleMenu: View {
    @Binding var styleRaw: String

    var body: some View {
        Menu {
            Picker("Screen", selection: $styleRaw) {
                ForEach(PhosphorStyle.allCases) { style in
                    Text(style.label).tag(style.rawValue)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: "display")
        }
        .menuIndicator(.hidden)
        .frame(width: 34)
        .help("Screen colour")
    }
}
