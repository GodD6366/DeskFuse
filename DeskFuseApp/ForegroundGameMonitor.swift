import AppKit
import Combine
import DeskFuseCore

/// Cache the foreground app's metadata across input events and display changes.
@MainActor
final class ForegroundGameMonitor {
    private weak var model: DevicesModel?
    private var subscription: AnyCancellable?
    private var foreground: NSRunningApplication?
    private var gameBundle = false

    init(_ model: DevicesModel) {
        self.model = model
        let workspace = NSWorkspace.shared.notificationCenter
        let presentation = NSApplication.shared.publisher(for: \.currentSystemPresentationOptions, options: [.new])
        subscription = workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .map { _ in () }
            .merge(with: presentation.map { _ in () })
            .sink { [weak self] in
                Task { @MainActor in self?.refresh() }
            }
        refresh()
    }

    func refresh() {
        guard let model, !model.stopping, model.connectionBlocks.isEmpty else { return }
        let current = NSWorkspace.shared.frontmostApplication
        let switched = current != foreground
        if switched {
            foreground = current
            gameBundle = current?.bundleURL.map { Self.isGame($0) } ?? false
        }
        if gameBundle { model.setGameActive(true); return }

        // A game may hide the cursor only after its menu closes. Don't mistake
        // DeskFuse's own parked cursor or an idle video for a playing user.
        let options = NSApplication.shared.currentSystemPresentationOptions
        let immersive = options.contains(.fullScreen) || options.contains([.hideDock, .hideMenuBar])
        guard immersive, let current, current != NSRunningApplication.current,
              model.inputCapture == nil, model.inputCleanup == nil, !model.startingInput,
              !MacInputCapture.systemCursorVisible else {
            model.setGameActive(false)
            return
        }
        let active = (!switched && model.gameActive) || [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged]
            .contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < 0.5 }
        model.setGameActive(active)
    }

    private static func isGame(_ url: URL) -> Bool {
        let info = Bundle(url: url)?.infoDictionary
        if info?["LSSupportsGameMode"] as? Bool == true { return true }
        let category = info?["LSApplicationCategoryType"] as? String
        if category == "public.app-category.games" || category?.hasSuffix("-games") == true { return true }
        return category == nil && url.path.localizedCaseInsensitiveContains("/steamapps/common/")
    }
}
