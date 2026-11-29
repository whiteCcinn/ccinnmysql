import AppKit

/// Watches for what ends a completion besides the keys its editor handles: its window loses the keyboard, closes,
/// shrinks to the Dock or changes size, the application is left, the editor scrolls or changes size, the text changes
/// other than by the user's keys (undo, a formatter), a press outside the list, a ⌘ shortcut.
@MainActor
final class CompletionDismissal {
    private var observers: [any NSObjectProtocol] = []
    private var monitor: Any?
    private weak var watched: SQLTextView?
    private weak var watchedWindow: NSWindow?

    /// Watches `textView` until `stop()`. `belongsToList` tells the presses the list itself handles.
    func start(for textView: SQLTextView, belongsToList: @escaping @MainActor (NSEvent) -> Bool, onDismiss: @escaping @MainActor () -> Void) {
        guard let window = textView.window else { return }
        if watched === textView, watchedWindow === window { return }
        stop()
        watched = textView
        watchedWindow = window
        for name in [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification,
                     NSWindow.didMiniaturizeNotification] {
            observe(name, of: window, onDismiss)
        }
        observe(NSApplication.didResignActiveNotification, of: NSApplication.shared, onDismiss)
        if let clipView = textView.enclosingScrollView?.contentView {
            observe(NSView.boundsDidChangeNotification, of: clipView, onDismiss)
            observe(NSView.frameDidChangeNotification, of: clipView, onDismiss)
        }
        if let storage = textView.textStorage {
            observe(NSTextStorage.didProcessEditingNotification, of: storage) { [weak textView, weak storage] in
                // Attributes alone change nothing the completion knows; the user's keys are followed when they are done.
                guard let textView, let storage, storage.editedMask.contains(.editedCharacters), textView.input == nil else { return }
                onDismiss()
            }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            MainActor.assumeIsolated {
                if event.type == .keyDown ? event.modifierFlags.contains(.command) : !belongsToList(event) { onDismiss() }
            }
            return event
        }
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        watched = nil
        watchedWindow = nil
    }

    /// The notifications above are posted on the main thread and handled before the poster goes on.
    private func observe(_ name: Notification.Name, of object: AnyObject, _ handler: @escaping @MainActor () -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { _ in
            MainActor.assumeIsolated(handler)
        })
    }
}
