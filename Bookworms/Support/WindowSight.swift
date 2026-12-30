import Combine
import SwiftUI

/// Whether the main window is out of sight. On the Mac it is while the window is closed or the
/// app is hidden, though the window's views stay in the hierarchy; a minimized or covered
/// window counts as in sight. On the iPhone the window is always in sight, since iOS suspends
/// an app that leaves the screen.
@MainActor
@Observable
final class WindowSight {
    static let shared = WindowSight()

    /// Posted on the main thread as the window goes out of sight. Views observe this rather
    /// than `isOut` to act at once, since SwiftUI may not update a window that doesn't show.
    static let wentOutNotification = Notification.Name("BookwormsWindowWentOutOfSight")

    private(set) var isOut = false {
        didSet {
            if isOut, !oldValue {
                NotificationCenter.default.post(name: Self.wentOutNotification, object: nil)
            }
        }
    }

    #if os(macOS)
        @ObservationIgnored private var observers: [AnyCancellable] = []

        private init() {
            let center = NotificationCenter.default
            // AppKit posts these on the main thread, where the closures run.
            for name in [
                NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                NSWindow.didBecomeKeyNotification,
            ] {
                observers.append(
                    center.publisher(for: name).sink { [weak self] _ in self?.update() })
            }
            observers.append(
                center.publisher(for: NSWindow.willCloseNotification)
                    .sink { [weak self] in
                        // The window still reads as visible while it closes.
                        let id = ($0.object as? NSWindow)?.identifier?.rawValue
                        if id == BookwormsMenu.windowID { self?.isOut = true }
                    })
        }

        private func update() {
            let window = NSApp.windows.first { $0.identifier?.rawValue == BookwormsMenu.windowID }
            let isOut = NSApp.isHidden || window?.isVisible != true
            if isOut != self.isOut { self.isOut = isOut }
        }
    #else
        private init() {}
    #endif
}

extension View {
    /// Frees a desk scene's books and textures, the scene's only large memory, once nothing
    /// shows them: at once when the window goes out of sight (`WindowSight`), at once when the
    /// system reports memory pressure while `isShown` is false, and `HiddenSceneRelease.delay`
    /// after the view leaves the screen in a window that stays in sight, such as for another
    /// tab. The scene builds its books again when its view's task next runs, so that task's
    /// `id` includes `WindowSight.isOut`.
    func releasesHiddenScene(isShown: Bool, release: @escaping () -> Void) -> some View {
        modifier(HiddenSceneRelease(isShown: isShown, release: release))
    }
}

private struct HiddenSceneRelease: ViewModifier {
    /// How long a scene off the screen keeps its books, so a short visit to another tab
    /// returns to the books as they lay. In Debug builds,
    /// `-BookwormsHiddenReleaseDelay <seconds>` sets it.
    static var delay: Duration {
        #if DEBUG
            let seconds = UserDefaults.standard.double(forKey: "BookwormsHiddenReleaseDelay")
            if seconds > 0 { return .seconds(seconds) }
        #endif
        return .seconds(600)
    }

    let isShown: Bool
    let release: () -> Void
    /// Runs from `onDisappear` to `onAppear`. A `task` modifier would not do, since SwiftUI
    /// cancels it as the view disappears.
    @State private var wait: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onAppear {
                wait?.cancel()
                wait = nil
            }
            .onDisappear {
                wait?.cancel()
                wait = Task {
                    do { try await Task.sleep(for: Self.delay) } catch { return }
                    release()
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UIApplication.didReceiveMemoryWarningNotification)
            ) { _ in
                if !isShown { release() }
            }
            .onReceive(NotificationCenter.default.publisher(for: WindowSight.wentOutNotification)) {
                _ in release()
            }
    }
}
