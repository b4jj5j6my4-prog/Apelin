import ApelinCore
import Foundation

enum ProjectBuildMethod: Equatable {
    case description, script, missingDescription, missingScript

    private static let buildableKinds: Set<String> = ["app", "tweak", "cli", "preferences"]

    init(manifest: JSONValue) {
        let kind = manifest["kind"]?.stringValue
        let mode = manifest["buildSystem"]?.stringValue
        if mode == "external" || (mode == nil && kind == "workspace") {
            let commands = ["script", "executable", "shellCommand"].filter { manifest["external"]?[$0] != nil }
            let command = commands.first.flatMap { manifest["external"]?[$0]?.stringValue }
            self = commands.count == 1 && command?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? .script : .missingScript
        } else if (mode == nil || mode == "internal"), let kind, Self.buildableKinds.contains(kind), case .object? = manifest["build"] {
            self = .description
        } else {
            self = .missingDescription
        }
    }

    var canBuild: Bool {
        self == .description || self == .script
    }

    var shortBlocker: String? {
        switch self {
        case .description, .script: nil
        case .missingDescription: String(localized: "Needs a build description")
        case .missingScript: String(localized: "Needs a build script")
        }
    }

    var blocker: String? {
        switch self {
        case .description, .script: nil
        case .missingDescription:
            String(localized: "This project needs a build description before it can be distributed. Ask your agent to add one.")
        case .missingScript:
            String(localized: "This workspace needs a build script before it can be distributed. Ask your agent to declare one that writes a package.")
        }
    }
}
