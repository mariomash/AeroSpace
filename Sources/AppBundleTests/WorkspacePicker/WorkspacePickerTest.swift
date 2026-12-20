@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct WorkspacePickerTest {
    init() {
        setUpWorkspacesForTests()
    }

    @Test func onlyStandaloneRepeatsCanReuseTheCurrentLayout() {
        defer { WorkspacePicker.dismiss() }
        assertTrue(Workspace.get(byName: "work").focusWorkspace())
        #expect(!WorkspacePicker.reopenIfFocused(nil))
        #expect(!WorkspacePicker.reopenIfFocused(parseCommand("workspace work").cmdOrDie))
        #expect(!WorkspacePicker.reopenIfFocused(parseCommand("workspace --picker other").cmdOrDie))
        #expect(!WorkspacePicker.reopenIfFocused(parseCommand("workspace --picker work && true").cmdOrDie))
        #expect(WorkspacePicker.reopenIfFocused(parseCommand("workspace --picker work").cmdOrDie))
        #expect(globalFocus.workspace.name == "work")
    }

    @Test func assignmentsPreserveOrderAndIgnoreConditionalRules() {
        let parsed = parseConfig("""
            [[on-window-detected]]
            if.app-id = 'example.second'
            run = ['layout floating', 'move-node-to-workspace work']
            [[on-window-detected]]
            if.app-id = 'example.first'
            run = 'move-node-to-workspace -- work'
            [[on-window-detected]]
            if.app-id = 'example.second'
            run = 'move-node-to-workspace work'
            [[on-window-detected]]
            if.app-id = 'example.conditional'
            if.during-aerospace-startup = false
            run = 'move-node-to-workspace work'
            [[on-window-detected]]
            if.app-id = 'example.relative'
            run = 'move-node-to-workspace next'
            [[on-window-detected]]
            if.app-id = 'example.branch'
            run = 'true && move-node-to-workspace work'
            [[on-window-detected]]
            if = 'test %{app-bundle-id} = example.exact'
            run = 'move-node-to-workspace work'
            """)
        #expect(parsed.errors.isEmpty)
        #expect(AppAssignments(parsed.config.onWindowDetected).groups == ["work": ["example.second", "example.first", "example.exact"]])
    }

    @Test func choicesRespectOccupancyAndAvailability() {
        let groups = AppAssignments(["one", "two"].map {
            WindowDetectedCallback(matcher: .legacy(.init(appId: $0)), rawRun: parseCommand("move-node-to-workspace work").cmdOrDie)
        })
        #expect(groups.choices(workspace: "work", repeated: false, local: [], installed: ["one"]) == .assigned(["one"]))
        #expect(groups.choices(workspace: "work", repeated: false, local: [], installed: []) == .search)
        #expect(groups.choices(workspace: "work", repeated: false, local: [nil], installed: ["one"]) == .silent)
        #expect(groups.choices(workspace: "work", repeated: true, local: ["one"], installed: ["one", "two"]) == .assigned(["two"]))
        #expect(groups.choices(workspace: "work", repeated: true, local: ["one"], installed: ["one"]) == .silent)
        #expect(groups.choices(workspace: "other", repeated: true, local: ["one"], installed: ["two"]) == .search)
        #expect(groups.choices(workspace: "other", repeated: false, local: ["one"], installed: []) == .silent)
    }

    @Test func moveOnlyFrontmostWindowAndPreferNewLocalWindow() throws {
        let id = try #require(TestApp.shared.rawAppBundleId)
        let target = globalFocus.workspace
        let other = Workspace.get(byName: "other")
        let back = TestWindow.new(id: 1, parent: other.rootTilingContainer)
        let front = TestWindow.new(id: 2, parent: other.floatingWindowsContainer)
        let chosen = try #require(LaunchController.existing(appId: id, target: target, order: [2, 1]))
        #expect(chosen === front)
        #expect(LaunchController.bring(chosen, to: target))
        #expect(globalFocus.windowOrNil === front)
        #expect(front.nodeWorkspace === target)
        #expect(front.isFloating)
        #expect(back.nodeWorkspace === other)
        #expect(LaunchController.existing(appId: id, target: target, order: [1, 2]) === front)
        #expect(LaunchController.existing(appId: "example.missing", target: target, order: [1, 2]) == nil)
    }
}
