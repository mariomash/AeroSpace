import AppKit
import Common

@MainActor
final class AppCatalog {
    private(set) var assigned: [String: PickerApp] = [:]
    private(set) var all: [PickerApp] = []
    private var loading: Task<(), Never>?
    private var dates: [Date?] = []

    func invalidate() {
        loading?.cancel()
        loading = nil
        assigned = [:]
        all = []
        dates = []
    }

    func load(_ assignments: AppAssignments) async {
        if let loading {
            await loading.value
            return
        }
        let ids = Set(assignments.groups.values.joined())
        let task = Task.startUnstructured { @MainActor in
            let snapshot = await Self.discover(ids, previous: self.dates)
            guard let snapshot, !Task.isCancelled else { return }
            self.dates = snapshot.dates
            self.assigned = snapshot.assigned
            self.all = snapshot.all
            for app in Array(self.assigned.values) + self.all.prefix(10) {
                guard !Task.isCancelled else { return }
                _ = app.icon
                await Task.yield()
            }
        }
        loading = task
        await task.value
        if !task.isCancelled { loading = nil }
    }

    private struct Snapshot: Sendable {
        let dates: [Date?]
        let all: [PickerApp]
        let assigned: [String: PickerApp]
    }

    @concurrent private static func discover(_ ids: Set<String>, previous: [Date?]) async -> Snapshot? {
        // Keep synchronous directory iteration and localized bundle lookups off the main actor.
        scan(ids, previous: previous)
    }

    nonisolated private static func scan(_ ids: Set<String>, previous: [Date?]) -> Snapshot? {
        let files = FileManager.default
        let roots = [
            URL(filePath: "/Applications"),
            URL(filePath: "/System/Applications"),
            URL(filePath: "/System/Library/CoreServices/Applications"),
            files.homeDirectoryForCurrentUser.appending(component: "Applications"),
        ]
        let dates = roots.map { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        guard dates != previous else { return nil }
        var apps: [String: PickerApp] = [:]
        for root in roots {
            guard let entries = files.enumerator(at: root, includingPropertiesForKeys: [], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in entries where url.pathExtension.lowercased() == "app" {
                guard !Task.isCancelled else { return nil }
                let app = PickerApp(url)
                apps[app.id] = app
            }
        }
        for id in ids {
            guard !Task.isCancelled else { return nil }
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                ?? NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.bundleURL
            {
                let app = PickerApp(url)
                apps[app.id] = app
            }
        }
        return Snapshot(
            dates: dates,
            all: apps.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
            assigned: apps.filter { ids.contains($0.key) },
        )
    }
}
