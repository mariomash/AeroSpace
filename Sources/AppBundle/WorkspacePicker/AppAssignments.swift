import Common

struct AppAssignments {
    private(set) var groups: [String: [String]] = [:]

    init(_ rules: [WindowDetectedCallback]) {
        for rule in rules {
            guard let id = rule.matcher.directAppId else { continue }
            for name in rule.run.directDestinations where groups[name]?.contains(id) != true {
                groups[name, default: []].append(id)
            }
        }
    }

    enum Choices: Equatable {
        case silent
        case search
        case assigned([String])
    }

    // A window without a bundle ID still occupies its workspace.
    func choices(workspace: String, repeated: Bool, local: [String?], installed: Set<String>) -> Choices {
        if !local.isEmpty && !repeated { return .silent }
        guard let ids = groups[workspace] else { return .search }
        let missing = ids.filter { installed.contains($0) && !local.contains($0) }
        if !missing.isEmpty { return .assigned(missing) }
        return local.isEmpty ? .search : .silent
    }
}

extension WindowDetectedCallbackMatcher {
    fileprivate var directAppId: String? {
        switch self {
            case .legacy(let match):
                guard match == LegacyWindowDetectedCallbackMatcher(appId: match.appId) else { return nil }
                return match.appId
            case .command(.cmd(let test as TestCommand)):
                guard test.args.lhs.val.rawValue == "app-bundle-id", test.args.infixOperator.val == .equals else { return nil }
                return test.args.rhs.val
            case .command: return nil
        }
    }
}

extension Shell where T == any Command {
    // Only traverse unconditional sequences, never pipelines or short-circuit branches.
    fileprivate var directDestinations: [String] {
        switch self {
            case .seq(let commands): return commands.flatMap(\.directDestinations)
            case .cmd(let move as MoveNodeToWorkspaceCommand):
                guard move.args.windowId == nil, case .direct(let name) = move.args.target.val else { return [] }
                return [name.raw]
            default: return []
        }
    }
}
