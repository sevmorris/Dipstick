import SwiftUI

/// The Homebrew window's screen: the console, below the lists, for what the
/// window runs there (brew, and sync --push). Where Barkeep showed its log.
/// It is the console's own screen, on a terminal of Dipstick's, so a cask's
/// password and sync's questions are typed here; a command started anywhere
/// else has the console's window instead (StatusModel.runInConsole).
struct HomebrewConsoleView: View {
    let session: ConsoleSession
    let hide: () -> Void

    @AppStorage("consoleStyle", store: .app) private var styleRaw = PhosphorStyle.green.rawValue

    private var style: PhosphorStyle { PhosphorStyle(rawValue: styleRaw) ?? .green }

    /// At least 80 columns, the width brew and sync write to: 80 cells of
    /// SF Mono 15 with the screen's inset, scroller and bezel. The window is
    /// never narrower (HomebrewWindowController.minimumSize).
    static let minimumWidth: CGFloat = 880

    var body: some View {
        VStack(spacing: 0) {
            header
            PhosphorScreen(style: style) {
                ConsoleScreenView(screen: session.screen, style: style,
                                  accepting: session.state == .running,
                                  onType: { session.type($0) },
                                  onResize: { session.resize(columns: $0, rows: $1) })
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .background(.background)
        .onChange(of: styleRaw, initial: true) {
            let colors = ConsolePainter(style: style).reportedColors
            session.reportColors(foreground: colors.foreground, background: colors.background)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .foregroundStyle(.secondary)
            Text(session.command)
                .font(.callout.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .help(session.command)
            ConsoleBadge(session: session)
                .help(note)
            Spacer()
            ConsoleStyleMenu(styleRaw: $styleRaw)
            if session.isRunning {
                ConsoleStopButton(session: session)
            } else {
                Button("Hide", action: hide)
                    .help("Hide the screen. Show Console in the toolbar brings it back")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var note: String {
        switch session.state {
        case .starting: return "Starting…"
        case .running: return "Type here to answer what it asks. ⌃C or ⌘. stops it."
        case .exited(0): return "It finished. Dipstick read the Brewfile and sync again."
        case .exited(let status) where status > 128: return "Signal \(status - 128) stopped it."
        case .exited(let status): return "It exited \(status)."
        case .failed(let message): return message
        }
    }
}

/// The line between the lists and the screen, dragged to give one more room.
struct HomebrewConsoleDivider: View {
    @Binding var height: CGFloat
    let range: ClosedRange<CGFloat>
    @State private var start: CGFloat?

    var body: some View {
        Divider()
            .frame(height: 1)
            .overlay {
                Color.clear
                    .frame(height: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let from = start ?? height
                                start = from
                                height = min(max(from - drag.translation.height, range.lowerBound),
                                             range.upperBound)
                            }
                            .onEnded { _ in start = nil }
                    )
            }
    }
}
