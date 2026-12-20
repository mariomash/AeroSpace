import AppKit

struct PickerApp: Equatable, Sendable {
    let url: URL
    let id: String
    let name: String

    @MainActor private static let icons: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    init(_ url: URL) {
        self.url = url
        id = Bundle(url: url)?.bundleIdentifier ?? url.path
        let display = FileManager.default.displayName(atPath: url.path)
        name = display.hasSuffix(".app") ? String(display.dropLast(4)) : display
    }

    @MainActor var icon: NSImage {
        if let image = Self.icons.object(forKey: url as NSURL) { return image }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        image.size = NSSize(width: 48, height: 48)
        Self.icons.setObject(image, forKey: url as NSURL)
        return image
    }
}

private final class PickerGlassPanel: NSPanel {
    override var canBecomeKey: Bool { !ignoresMouseEvents }
    let body = NSView()

    init(area: NSRect, width: CGFloat, height: CGFloat, cornerRadius: CGFloat = 20) {
        let rect = NSRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        body.frame = NSRect(origin: .zero, size: rect.size)
        body.autoresizingMask = [.width, .height]
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(frame: body.frame)
            glass.style = .regular
            glass.tintColor = NSColor(name: nil) { appearance in
                let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                return (dark ? NSColor.black : NSColor.white).withAlphaComponent(0.14)
            }
            glass.cornerRadius = cornerRadius
            glass.contentView = body
            contentView = glass
        } else {
            let blur = NSVisualEffectView(frame: body.frame)
            blur.blendingMode = .behindWindow
            blur.material = .popover
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = cornerRadius
            blur.layer?.masksToBounds = true
            blur.addSubview(body)
            contentView = blur
        }
    }
}

private final class PickerSearchField: NSSearchField {
    // Measure the magnifier's offset so the editor and buttons move together.
    private var verticalOffset: CGFloat { bounds.midY - super.searchButtonBounds.midY }

    override var searchButtonBounds: NSRect { super.searchButtonBounds.offsetBy(dx: 0, dy: verticalOffset) }
    override var searchTextBounds: NSRect { super.searchTextBounds.offsetBy(dx: 0, dy: verticalOffset) }
    override var cancelButtonBounds: NSRect { super.cancelButtonBounds.offsetBy(dx: 0, dy: verticalOffset) }
}

@MainActor final class PickerPanel: NSObject, NSWindowDelegate, NSSearchFieldDelegate, NSTableViewDelegate, NSTableViewDataSource {
    // Keep at most one hidden panel of each kind. Constructing and laying out a
    // new glass view and table on every keystroke adds a visible delay.
    private static var searchPanel: PickerPanel?
    private static var listPanel: PickerPanel?

    static func reset() {
        searchPanel = nil
        listPanel = nil
    }

    static func prepared(apps: [PickerApp], searchable: Bool, screen: NSScreen) -> PickerPanel {
        if let cached = searchable ? searchPanel : listPanel,
           !cached.showing, cached.area == screen.visibleFrame, cached.apps == apps
        {
            return cached
        }
        let panel = PickerPanel(apps: apps, searchable: searchable, screen: screen)
        if searchable { searchPanel = panel } else { listPanel = panel }
        return panel
    }

    private var workspace = ""
    private let area: NSRect
    private let apps: [PickerApp]
    private let searchable: Bool
    private var onSelect: ((PickerApp) -> Void)?
    private var onDismiss: (() -> Void)?
    private var results: [PickerApp] = []
    private let panel: PickerGlassPanel
    private let field = PickerSearchField()
    private let table = NSTableView()
    private let heading = NSTextField(labelWithString: "")
    private var monitors: [Any] = []
    private var showing = false

    private init(apps: [PickerApp], searchable: Bool, screen: NSScreen) {
        self.apps = apps
        self.searchable = searchable
        area = screen.visibleFrame
        let font = NSFont.systemFont(ofSize: 26)
        let longest = searchable ? 0 : apps.map { ($0.name as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let width = searchable ? 620 : max(230, ceil(longest) + 115)
        let height = searchable ? 540 : 48 + CGFloat(apps.count) * 56
        panel = PickerGlassPanel(area: area, width: min(width, area.width - 40), height: min(height, area.height - 60))
        super.init()
        prepare()
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    isolated deinit {
        dismiss()
    }

    private func prepare() {
        let content = panel.body
        let width = content.bounds.width, height = content.bounds.height
        heading.font = .systemFont(ofSize: 14)
        heading.textColor = .secondaryLabelColor
        heading.frame = NSRect(x: 20, y: height - 33, width: width - 40, height: 20)
        content.addSubview(heading)
        if searchable {
            if #available(macOS 26, *) {
                field.controlSize = .extraLarge
                field.font = .systemFont(ofSize: 20)
            } else {
                field.controlSize = .large
                field.font = .systemFont(ofSize: 16)
            }
            field.placeholderString = "Search apps"
            field.delegate = self
            let fieldHeight = field.intrinsicContentSize.height
            field.frame = NSRect(x: 16, y: height - 62 - fieldHeight / 2, width: width - 32, height: fieldHeight)
            content.addSubview(field)
        }
        let scroll = NSScrollView(frame: NSRect(x: 8, y: 8, width: width - 16, height: height - (searchable ? 104 : 48)))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        let column = NSTableColumn(identifier: .init("app"))
        column.width = scroll.contentSize.width
        table.addTableColumn(column)
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.intercellSpacing = .zero
        table.rowHeight = 56
        table.frame = scroll.contentView.bounds
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.action = #selector(clicked)
        scroll.documentView = table
        content.addSubview(scroll)
        filter()
    }

    func show(workspace: String, onSelect: @escaping (PickerApp) -> Void, onDismiss: @escaping () -> Void) {
        guard !showing else { return }
        self.workspace = workspace
        self.onSelect = onSelect
        self.onDismiss = onDismiss
        heading.stringValue = "Workspace \(workspace)"
        select(0)
        showing = true
        panel.delegate = self
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let outside = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in self?.cancel() }
        let local = NSEvent.addLocalMonitorForEvents(matching: [clicks, .keyDown]) { [weak self] event in
            guard let self, showing else { return event }
            if event.type != .keyDown {
                let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                if !panel.frame.contains(point) { cancel() }
                return event
            }
            guard panel.isKeyWindow else { return event }
            switch event.keyCode {
                case 53: cancel()
                case 36, 76: openRow(table.selectedRow)
                case 125: select(table.selectedRow + 1)
                case 126: select(table.selectedRow - 1)
                default: return event
            }
            return nil
        }
        monitors = [outside, local].compactMap { $0 }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchable ? field : table)
        panel.displayIfNeeded()
    }

    func windowDidResignKey(_ notification: Notification) { cancel() }

    private func cancel() {
        guard showing else { return }
        let callback = onDismiss
        dismiss()
        callback?()
    }

    func dismiss() {
        guard showing else { return }
        showing = false
        onSelect = nil
        onDismiss = nil
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        panel.delegate = nil
        panel.orderOut(nil)
        if searchable {
            field.abortEditing()
            if !field.stringValue.isEmpty || results.count != apps.count {
                field.stringValue = ""
                filter()
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) { filter() }

    private func filter() {
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        results = text.isEmpty ? apps : apps.filter { $0.name.localizedCaseInsensitiveContains(text) }
        heading.stringValue = "Workspace \(workspace)" + (results.isEmpty ? " · No matches" : "")
        table.reloadData()
        select(0)
    }

    private func select(_ row: Int) {
        guard results.indices.contains(row) else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc private func clicked() { openRow(table.clickedRow) }

    private func openRow(_ row: Int) {
        guard showing, results.indices.contains(row) else { return }
        let choice = results[row]
        let callback = onSelect
        dismiss()
        callback?(choice)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let image = NSImageView(image: results[row].icon)
        image.frame = NSRect(x: 6, y: 4, width: 48, height: 48)
        let text = NSTextField(labelWithString: results[row].name)
        text.font = .systemFont(ofSize: 26)
        text.frame = NSRect(x: 68, y: 10, width: (column?.width ?? 400) - 80, height: 36)
        cell.addSubview(image)
        cell.addSubview(text)
        // The cell retains both subviews for the lifetime of these unowned outlets.
        unsafe cell.imageView = image
        unsafe cell.textField = text
        return cell
    }
}

@MainActor final class LaunchPanel {
    private let panel: PickerGlassPanel
    private let label: NSTextField
    private let animation: NSView
    private let area: NSRect
    private static let padding: CGFloat = 18

    static func warm() { PickerBlackHole.warm() }

    init(app: PickerApp, message: String, screen: NSScreen) {
        area = screen.visibleFrame
        label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: 20, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.preferredMaxLayoutWidth = min(396, area.width - 40 - 2 * Self.padding)
        animation = PickerBlackHole.view(icon: app.icon)
        let size = Self.panelSize(for: label)
        panel = PickerGlassPanel(area: area, width: size.width, height: size.height, cornerRadius: 18)
        panel.ignoresMouseEvents = true
        panel.body.addSubview(label)
        panel.body.addSubview(animation)
        layout(size)
    }

    isolated deinit {
        dismiss()
    }

    private static func panelSize(for label: NSTextField) -> NSSize {
        let size = label.fittingSize
        return NSSize(
            width: 2 * (ceil(max(PickerBlackHole.size.width, size.width) / 2) + padding),
            height: 2 * padding + ceil(size.height) + 10 + PickerBlackHole.size.height,
        )
    }

    private func layout(_ size: NSSize) {
        let padding = Self.padding
        label.frame = NSRect(x: padding, y: padding, width: size.width - 2 * padding, height: ceil(label.fittingSize.height))
        animation.setFrameOrigin(NSPoint(x: (size.width - animation.frame.width) / 2, y: label.frame.maxY + 10))
    }

    func show() { panel.orderFrontRegardless() }
    func dismiss() { panel.orderOut(nil) }

    func showError(_ message: String) {
        label.stringValue = message
        let size = Self.panelSize(for: label)
        let origin = NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2)
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        layout(size)
    }
}
