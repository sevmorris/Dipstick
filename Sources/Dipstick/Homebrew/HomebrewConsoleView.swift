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
///
/// It lies over the screen's top edge (HomebrewView puts it there), so its
/// grip reaches as far into the screen as into the lists. As a line of its
/// own between the two, the screen drawn after it covered the lower half of
/// its grip, and a press just below the line did nothing.
struct HomebrewConsoleDivider: View {
    @Binding var height: CGFloat
    let range: ClosedRange<CGFloat>
    /// Where the drag in progress started, and the screen's height then.
    @State private var anchor: (location: CGPoint, height: CGFloat)?

    /// How tall the grip is, with the line across its middle.
    static let grip: CGFloat = 9

    var body: some View {
        Divider()
            .frame(maxWidth: .infinity)
            .frame(height: Self.grip)
            .contentShape(Rectangle())
            // The cursor a split view's divider shows. Pushing and popping
            // NSCursor on hover left it stuck when the screen went away under
            // it, and the list's own cursor took over half the grip.
            .pointerStyle(.rowResize)
            .gesture(drag)
            .offset(y: -(Self.grip - 1) / 2)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { drag in
                // A drag starts from the height on screen, which is less than
                // `height` once the window has been made smaller; from
                // `height`, the screen stayed put until the drag had covered
                // the difference. A new start location is a new drag, even
                // when the last one was cancelled and never ended.
                if anchor?.location != drag.startLocation {
                    anchor = (drag.startLocation, Self.clamp(height, to: range))
                }
                guard let anchor else { return }
                height = Self.clamp(anchor.height - drag.translation.height, to: range)
            }
            .onEnded { _ in anchor = nil }
    }

    static func clamp(_ height: CGFloat, to range: ClosedRange<CGFloat>) -> CGFloat {
        min(max(height, range.lowerBound), range.upperBound)
    }
}
