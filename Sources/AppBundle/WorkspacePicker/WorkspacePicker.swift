import AppKit
import Common

@MainActor
enum WorkspacePicker {
    private final class Request {
        let workspace: String
        let repeated: Bool
        var panel: PickerPanel?
        var focusedWindow: OpaqueWindowId?
        var presentedAfterLayout = false

        init(_ workspace: String, repeated: Bool) {
            self.workspace = workspace
            self.repeated = repeated
        }
    }

    private static let catalog = AppCatalog()
    private static var assignments = AppAssignments([])
    private static var current: Request?
    private static var launch: LaunchController?

    static func configurationChanged() {
        dismiss()
        PickerPanel.reset()
        catalog.invalidate()
        assignments = AppAssignments(config.onWindowDetected)
        let bindings = config.modes.values.flatMap { $0.bindings.values }
        guard bindings.contains(where: { $0.commands.flatten().contains { ($0 as? WorkspaceCommand)?.args.picker == true } }) else { return }
        LaunchPanel.warm()
        Task.startUnstructured {
            await catalog.load(assignments)
            guard current == nil, !catalog.all.isEmpty, let screen = NSScreen.main else { return }
            _ = PickerPanel.prepared(apps: catalog.all, searchable: true, screen: screen)
        }
    }

    static func request(workspace: String, repeated: Bool) {
        dismiss()
        current = Request(workspace, repeated: repeated)
    }

    // A repeat of a single picker binding only reads the last layout. Avoid
    // resizing every window again. Selection still rechecks focus in a session.
    static func reopenIfFocused(_ commands: Shell<any Command>?) -> Bool {
        guard let commands, case .cmd(let command as WorkspaceCommand) = commands,
              command.args.picker, case .direct(let name) = command.args.target.val,
              TrayMenuModel.shared.isEnabled, !serverArgs.isReadOnly else { return false }
        let focus = globalFocus
        guard focus.workspace.name == name.raw else { return false }
        if let window = focus.windowOrNil, window.app.pid != NSWorkspace.shared.frontmostApplication?.processIdentifier {
            return false // Let the regular session reconcile a native focus change.
        }
        request(workspace: name.raw, repeated: true)
        didLayout()
        return true
    }

    static func dismiss() {
        let panel = current?.panel
        current = nil
        panel?.dismiss()
        launch?.cancel()
        launch = nil
    }

    static func didLayout() {
        guard current != nil || launch != nil else { return }
        guard TrayMenuModel.shared.isEnabled else { return dismiss() }
        if let launch {
            launch.didLayout()
            return
        }
        guard let request = current else { return }
        let focus = globalFocus
        guard focus.workspace.name == request.workspace else { return dismiss() }
        if request.presentedAfterLayout {
            if request.focusedWindow != focus.windowOrNil?.windowId { dismiss() }
            return
        }
        // The command session has laid out the workspace and applied native focus.
        // A later full refresh can still cancel a stale request while the catalog loads.
        if !request.repeated && !focus.workspace.allInhabitedLeafWindowsRecursive.isEmpty { return dismiss() }
        request.presentedAfterLayout = true
        request.focusedWindow = focus.windowOrNil?.windowId
        Task.startUnstructured {
            guard current === request else { return }
            await catalog.load(assignments)
            guard current === request else { return }
            present(request)
        }
    }

    private static func present(_ request: Request) {
        let focus = globalFocus
        guard TrayMenuModel.shared.isEnabled, focus.workspace.name == request.workspace,
              focus.windowOrNil?.windowId == request.focusedWindow,
              let screen = screen(for: focus.workspace) else { return dismiss() }
        let local = focus.workspace.allInhabitedLeafWindowsRecursive.map(\.app.rawAppBundleId)
        let choices = assignments.choices(workspace: request.workspace, repeated: request.repeated, local: local, installed: Set(catalog.assigned.keys))
        let apps: [PickerApp]
        switch choices {
            case .silent: return dismiss()
            case .search: apps = catalog.all
            case .assigned(let ids): apps = ids.compactMap { catalog.assigned[$0] }
        }
        request.panel = PickerPanel.prepared(apps: apps, searchable: choices == .search, screen: screen)
        request.panel?.show(
            workspace: request.workspace,
            onSelect: { [weak request] app in
                guard let request, current === request else { return }
                current = nil
                let controller = LaunchController(app: app, workspace: request.workspace, assigned: choices != .search)
                launch = controller
                controller.start { [weak controller] in
                    if launch === controller { launch = nil }
                }
            },
            onDismiss: { [weak request] in
                if current === request { current = nil }
            },
        )
    }

    static func screen(for workspace: Workspace) -> NSScreen? {
        guard let monitor = workspace.nodeMonitorInfo else { return nil }
        return NSScreen.screens.getOrNil(atIndex: monitor.monitorAppKitNsScreenScreensId - 1)
    }
}
