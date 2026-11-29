import AppKit
import SwiftUI

// SwiftUI keeps a closed `Window` scene's NSWindow and its whole view graph alive (tens of MB for the main
// window, more after every page was visited). DiskCare runs hidden most of the time, so a window's content
// exists only while it is open: closing it drops the content, opening it builds it again.

/// Window ids whose window is open (shown or minimized).
@MainActor
@Observable
final class OpenWindows {
    static let shared = OpenWindows()

    private(set) var ids: Set<String> = []

    func contains(_ id: String) -> Bool { ids.contains(id) }

    func set(_ id: String, open: Bool) {
        guard ids.contains(id) != open else { return }
        if open { ids.insert(id) } else { ids.remove(id) }
        if !open, ids.isEmpty { WindowLifetime.lastWindowClosed() }
    }
}

enum WindowLifetime {
    /// Every DiskCare window is closed: drop what only windows use.
    @MainActor
    static func lastWindowClosed() {
        AmbientArt.removeAll()
    }
}

extension OpenWindowAction {
    /// Opens the window with its content built in the same update, so it never shows an empty first frame.
    @MainActor
    func show(_ id: String) {
        OpenWindows.shared.set(id, open: true)
        callAsFunction(id: id)
    }
}

extension View {
    /// The content exists only while the window `id` is open (`OpenWindows`). While closed, an empty view of
    /// the last content size stands in, so the hidden window keeps its size.
    func releasedWhenClosed(_ id: String) -> some View {
        modifier(ReleasedWhenClosed(id: id))
    }
}

private struct ReleasedWhenClosed: ViewModifier {
    let id: String
    @State private var size: CGSize?

    func body(content: Content) -> some View {
        ZStack {
            if OpenWindows.shared.contains(id) {
                content.onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
            } else {
                Color.clear.frame(width: size?.width, height: size?.height)
            }
        }
        .background(WindowOpenReader(id: id))
    }
}

/// Follows the hosting window: closed on `willClose`; open again when it becomes visible by any route
/// (`OpenWindowAction.show` marks it open earlier, before the first frame).
private struct WindowOpenReader: NSViewRepresentable {
    let id: String

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.id = id
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        var id = ""
        private var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                // After the close finishes: the content is not torn down in the middle of it.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.release() } }
            })
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.markOpenIfVisible() }
                })
            }
            markOpenIfVisible()
        }

        private func release() {
            OpenWindows.shared.set(id, open: false)
            // The hidden window gets no more updates, and SwiftUI would keep the removed content's hit-testing
            // responders (and the environment they hold) until the next one: run it now.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let root = self?.window?.contentView, self?.window?.isVisible == false else { return }
                    root.layoutSubtreeIfNeeded()
                    _ = root.hitTest(NSPoint(x: root.bounds.midX, y: root.bounds.midY))
                }
            }
        }

        private func markOpenIfVisible() {
            guard let window, window.isVisible else { return }
            OpenWindows.shared.set(id, open: true)
        }
    }
}
