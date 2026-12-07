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

extension View {
    /// For the menu bar popover, whose panel is hidden rather than closed: the content exists only while the
    /// panel is on screen, so the hidden popover neither holds its view graph nor follows model changes.
    func releasedWhenHidden() -> some View {
        modifier(ReleasedWhenHidden())
    }
}

private struct ReleasedWhenHidden: ViewModifier {
    @State private var isShown = true
    @State private var size: CGSize?

    func body(content: Content) -> some View {
        ZStack {
            if isShown {
                content.onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
            } else {
                Color.clear.frame(width: size?.width, height: size?.height)
            }
        }
        .background(PanelVisibilityReader(contentSize: isShown ? size : nil) { visible in
            if isShown != visible { isShown = visible }
        })
    }
}

/// Reports whether the hosting panel is on screen (occlusion changes when it is shown or ordered out).
/// The panel is ordered in at the placeholder's size, i.e. the content's size when it was last shown; when
/// the content comes back shorter or taller, the panel does not follow, and the gap shows through. So the
/// shown content's size is applied to the panel, keeping its top edge under the menu bar.
private struct PanelVisibilityReader: NSViewRepresentable {
    var contentSize: CGSize?
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
        if let contentSize { view.fit(contentSize) }
    }

    final class ReaderView: NSView {
        var onChange: @MainActor (Bool) -> Void = { _ in }
        private var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                })
            }
        }

        func fit(_ size: CGSize) {
            // After the current layout pass: resizing the window from inside it would re-enter SwiftUI layout.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let window = self?.window, window.isVisible, size.width > 0, size.height > 0 else { return }
                    let current = window.contentRect(forFrameRect: window.frame)
                    guard abs(current.height - size.height) > 0.5 || abs(current.width - size.width) > 0.5 else { return }
                    var frame = window.frameRect(forContentRect: NSRect(origin: current.origin, size: size))
                    frame.origin.y = window.frame.maxY - frame.height
                    window.setFrame(frame, display: true)
                }
            }
        }

        private func report() {
            guard let window else { return }
            onChange(window.isVisible && window.occlusionState.contains(.visible))
        }
    }
}
