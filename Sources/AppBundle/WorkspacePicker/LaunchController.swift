import AppKit
import Common

@MainActor
final class LaunchController {
    private let app: PickerApp
    private let workspace: String
    private let assigned: Bool
    private var panel: LaunchPanel?
    private var running: NSRunningApplication?
    private var expected: OpaqueWindowId?
    private var finish: (() -> Void)?
    private var timeout: Task<(), any Error>?
    private var backgroundDeadline: Task<(), any Error>?
    private var visibilityCheck: Task<(), Never>?

    init(app: PickerApp, workspace: String, assigned: Bool) {
        self.app = app
        self.workspace = workspace
        self.assigned = assigned
    }

    func start(onFinish: @escaping () -> Void) {
        finish = onFinish
        timeout = Task.startUnstructured { [weak self] in
            try await Task.sleep(for: .seconds(60))
            self?.cancel()
        }
        Task.startUnstructured { [weak self] in await self?.select() }
    }

    func cancel() {
        timeout?.cancel()
        backgroundDeadline?.cancel()
        visibilityCheck?.cancel()
        panel?.dismiss()
        panel = nil
        let callback = finish
        finish = nil
        callback?()
    }

    private var valid: Bool {
        finish != nil && TrayMenuModel.shared.isEnabled && globalFocus.workspace.name == workspace
    }

    private func select() async {
        let order = assigned ? await Self.windowOrder() : []
        guard valid, let token: RunSessionGuard = .isServerEnabled else { return cancel() }
        do {
            let shouldOpen = try await runLightSession(.hotkeyBinding, token) {
                guard valid, let screen = WorkspacePicker.screen(for: globalFocus.workspace) else {
                    cancel()
                    return false
                }
                let target = globalFocus.workspace
                let window = assigned ? Self.existing(appId: app.id, target: target, order: order) : nil
                let moving = window != nil && window?.nodeWorkspace != target
                let message: String = if moving {
                    "Moving \(app.name) to \(workspace)"
                } else if window != nil || !NSRunningApplication.runningApplications(withBundleIdentifier: app.id).isEmpty {
                    "Opening \(app.name)"
                } else {
                    "Starting \(app.name)" + (assigned ? " on \(workspace)" : "")
                }
                panel = LaunchPanel(app: app, message: message, screen: screen)
                panel?.show()
                guard let window else { return true }
                expected = window.windowId
                running = window.macAppUnsafe.nsApp
                if !Self.bring(window, to: target) { fail(moving: moving) }
                return false
            }
            guard shouldOpen, valid else { return }
            // Opening may take indefinitely. Never await Launch Services inside a session.
            let process = try await NSWorkspace.shared.openApplication(at: app.url, configuration: .init())
            guard valid else { return cancel() }
            running = process
            backgroundDeadline = Task.startUnstructured { [weak self] in
                try await Task.sleep(for: .seconds(5))
                if process.activationPolicy != .regular && process.isFinishedLaunching && !process.isActive {
                    self?.cancel()
                }
            }
            // A fast launch can finish placement before openApplication returns.
            scheduleCancellableCompleteRefreshSession(.hotkeyBinding)
        } catch {
            fail(moving: false)
        }
    }

    private func fail(moving: Bool) {
        guard valid, let panel else { return cancel() }
        running = nil
        visibilityCheck?.cancel()
        backgroundDeadline?.cancel()
        panel.showError(moving ? "Couldn’t move \(app.name)" : "Couldn’t open \(app.name)")
        timeout?.cancel()
        timeout = Task.startUnstructured { [weak self] in
            try await Task.sleep(for: .seconds(2))
            self?.cancel()
        }
    }

    static func existing(appId: String, target: Workspace, order: [CGWindowID]) -> Window? {
        let matches = Workspace.all.flatMap(\.allInhabitedLeafWindowsRecursive).filter { $0.app.rawAppBundleId == appId }
        let local = matches.filter { $0.nodeWorkspace == target }
        let candidates = local.isEmpty ? matches : local
        for id in order {
            if let window = candidates.first(where: { nativeId($0) == id }) { return window }
        }
        return candidates.first
    }

    static func bring(_ window: Window, to target: Workspace) -> Bool {
        if window.nodeWorkspace == target { return window.focusWindow() }
        resetClosedWindowsCache()
        return moveWindowToWorkspace(window, target, CmdIoImpl.emptyStdinIgnoringOut, focusFollowsWindow: true, failIfNoop: false) == .succ
    }

    private static func nativeId(_ window: Window) -> CGWindowID? {
        if let mac = window as? MacWindow { return mac.macApp.nativeWindowId(of: window.windowId) }
        return CGWindowID(exactly: window.windowId.rawId)
    }

    @concurrent private static func windowOrder() async -> [CGWindowID] {
        let windows = CGWindowListCopyWindowInfo(.excludeDesktopElements, kCGNullWindowID) as? [NSDictionary]
        return windows?.compactMap { $0[kCGWindowNumber] as? CGWindowID } ?? []
    }

    func didLayout() {
        guard valid else { return cancel() }
        guard let running else { return }
        if running.isTerminated { return fail(moving: false) }
        visibilityCheck?.cancel()
        guard !running.isHidden else { return }
        let candidates = Workspace.all.filter(\.isVisible).flatMap(\.allInhabitedLeafWindowsRecursive)
            .filter { $0.app.pid == running.processIdentifier && (expected == nil || $0.windowId == expected) }
        let ids = Set(candidates.compactMap { Self.nativeId($0) })
        guard !ids.isEmpty else { return }
        let displays = globalUnsortedMonitorInfos.map {
            CGRect(x: $0.rect.topLeftX, y: $0.rect.topLeftY, width: $0.width, height: $0.height)
        }
        visibilityCheck = Task.startUnstructured { [weak self] in
            let visible = await Self.hasVisibleWindow(ids, displays: displays)
            if visible && !Task.isCancelled { self?.cancel() }
        }
    }

    @concurrent private static func hasVisibleWindow(_ ids: Set<CGWindowID>, displays: [CGRect]) async -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [NSDictionary] else { return false }
        return windows.contains { window in
            guard let id = window[kCGWindowNumber] as? CGWindowID, ids.contains(id),
                  let bounds = window[kCGWindowBounds] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  (window[kCGWindowAlpha] as? Double ?? 1) > 0 else { return false }
            // A parked window can touch a display with its outermost pixel.
            let interior = frame.insetBy(dx: 16, dy: 16)
            return !interior.isEmpty && displays.contains { $0.intersects(interior) }
        }
    }
}
