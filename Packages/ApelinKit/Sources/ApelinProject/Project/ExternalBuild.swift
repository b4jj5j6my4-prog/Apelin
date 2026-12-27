import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

public enum Workspace {
    public static func isWorkspace(_ manifest: JSONDocument) -> Bool {
        if manifest["buildSystem"]?.stringValue == "internal" { return false }
        return manifest["kind"]?.stringValue == "workspace" || manifest["buildSystem"]?.stringValue == "external"
    }

    public static func manifest(at root: URL) -> JSONDocument? {
        guard let data = try? ProjectFiles.read(ProjectStore.projectFileName, in: root),
              let document = try? StrictJSON.parse(data), isWorkspace(document) else { return nil }
        return document
    }
}

/// Exactly one of `script`, `executable`, or `shellCommand` is declared in JSON.
/// Paths are relative to the project root, not to `workingDirectory`. Bare executable
/// names are looked up by the runner on PATH; executable paths may also be absolute.
/// This model does not launch processes or prepare a managed toolchain environment.
public struct ExternalBuildDeclaration: Sendable, Equatable {
    // Kept nonoptional for existing script/interpreter/arguments callers. Empty in new modes.
    public var script: String
    public var interpreter: ProjectDocument.ScriptInterpreter
    public var arguments: [String]
    public var executable: String?
    public var shellCommand: String?
    public var shell: String
    /// Optional display name of this build profile; not an executable or a path.
    public var name: String?
    public var workingDirectory: String
    public var environment: [String: String]
    public var inheritEnvironment: Bool
    public var useManagedEnvironment: Bool
    public var timeoutSeconds: TimeInterval?
    /// Additional project directories; the runner's APELIN_PACKAGE_DIR is always included separately.
    public var artifactDirectories: [String]
    /// Filename globs (not paths), interpreted by the artifact collector.
    public var artifactPatterns: [String]

    static let members: Set<String> = [
        "script", "interpreter", "arguments", "executable", "shellCommand", "shell", "name", "workingDirectory",
        "environment", "inheritEnvironment", "useManagedEnvironment", "timeoutSeconds", "artifactDirectories", "artifactPatterns",
    ]
    public static let member = "external"
    static let maximumArguments = 32
    static let maximumArgumentLength = 1024
    static let maximumPathLength = 4096
    static let maximumEnvironmentCount = 128
    static let maximumEnvironmentBytes = 65536
    static let maximumDirectories = 32
    static let maximumPatterns = 32
    static let maximumTimeoutSeconds = 86400

    /// Preserve the original initializer, including its function-reference signature.
    public init(script: String, interpreter: ProjectDocument.ScriptInterpreter = .sh, arguments: [String] = []) {
        self.init(script: script, interpreter: interpreter, executable: nil, arguments: arguments)
    }

    /// Invalid combinations are rejected by `read`, `validate`, and the resolution
    /// helpers, not by this initializer. New modes leave the legacy script empty.
    public init(
        script: String = "", interpreter: ProjectDocument.ScriptInterpreter = .sh,
        executable: String? = nil, arguments: [String] = [],
        shellCommand: String? = nil, shell: String = "sh", name: String? = nil,
        workingDirectory: String = ".", environment: [String: String] = [:],
        inheritEnvironment: Bool = true, useManagedEnvironment: Bool = false,
        timeoutSeconds: TimeInterval? = nil, artifactDirectories: [String] = [], artifactPatterns: [String] = ["*.deb"],
    ) {
        self.script = script; self.interpreter = interpreter; self.arguments = arguments
        self.executable = executable; self.shellCommand = shellCommand; self.shell = shell
        self.name = name; self.workingDirectory = workingDirectory; self.environment = environment
        self.inheritEnvironment = inheritEnvironment; self.useManagedEnvironment = useManagedEnvironment
        self.timeoutSeconds = timeoutSeconds; self.artifactDirectories = artifactDirectories; self.artifactPatterns = artifactPatterns
    }

    public static func read(_ manifest: JSONDocument, root: URL) throws -> ExternalBuildDeclaration? {
        guard let value = manifest[member] else { return nil }
        guard let object = value.objectValue else { throw invalid("/external", "must be an object") }
        for key in object.keys where !members.contains(key) {
            throw invalid("/external/\(key)", "is not a member of external")
        }
        let modes = ["script", "executable", "shellCommand"].filter { value[$0] != nil }
        guard modes.count == 1 else {
            throw invalid(modes.isEmpty ? "/external/script" : "/external", "declare exactly one of script, executable or shellCommand")
        }
        if modes[0] != "script", value["interpreter"] != nil {
            throw invalid("/external/interpreter", "is only allowed with script")
        }
        if modes[0] != "shellCommand", value["shell"] != nil {
            throw invalid("/external/shell", "is only allowed with shellCommand")
        }
        if modes[0] == "shellCommand", value["arguments"] != nil {
            throw invalid("/external/arguments", "is not allowed with shellCommand; put shell syntax in shellCommand")
        }
        func string(_ key: String) throws -> String? {
            guard let item = value[key] else { return nil }
            guard let text = item.stringValue else { throw invalid("/external/\(key)", "must be a string") }
            return text
        }
        func strings(_ key: String, maximum: Int, fallback: [String]) throws -> [String] {
            guard let item = value[key] else { return fallback }
            guard let items = item.arrayValue, items.count <= maximum else {
                throw invalid("/external/\(key)", "must be a list of at most \(maximum) strings")
            }
            return try items.enumerated().map { index, item in
                guard let text = item.stringValue else { throw invalid("/external/\(key)/\(index)", "must be a string") }
                return text
            }
        }
        func bool(_ key: String, fallback: Bool) throws -> Bool {
            guard let item = value[key] else { return fallback }
            guard let flag = item.boolValue else { throw invalid("/external/\(key)", "must be a boolean") }
            return flag
        }
        let interpreter: ProjectDocument.ScriptInterpreter
        if let text = try string("interpreter") {
            guard let parsed = ProjectDocument.ScriptInterpreter(rawValue: text) else {
                throw invalid("/external/interpreter", "must be sh, bash, zsh, python3 or perl")
            }
            interpreter = parsed
        } else { interpreter = .sh }
        var environment: [String: String] = [:]
        if let item = value["environment"] {
            guard let entries = item.objectValue, entries.count <= maximumEnvironmentCount else {
                throw invalid("/external/environment", "must be an object of at most \(maximumEnvironmentCount) string values")
            }
            for (key, item) in entries.entries {
                guard let text = item.stringValue else { throw invalid("/external/environment", "values must be strings") }
                // JSONObject preserves scalar-distinct keys; Dictionary must not silently merge them.
                guard environment[key] == nil else { throw invalid("/external/environment", "contains equivalent keys") }
                environment[key] = text
            }
        }
        var timeout: TimeInterval?
        if let item = value["timeoutSeconds"] {
            guard let seconds = item.integerValue, (1 ... Int64(maximumTimeoutSeconds)).contains(seconds) else {
                throw invalid("/external/timeoutSeconds", "must be an integer from 1 to \(maximumTimeoutSeconds)")
            }
            timeout = TimeInterval(seconds)
        }
        let result = try ExternalBuildDeclaration(
            script: string("script") ?? "", interpreter: interpreter,
            executable: string("executable"), arguments: strings("arguments", maximum: maximumArguments, fallback: []),
            shellCommand: string("shellCommand"), shell: string("shell") ?? "sh", name: string("name"),
            workingDirectory: string("workingDirectory") ?? ".", environment: environment,
            inheritEnvironment: bool("inheritEnvironment", fallback: true), useManagedEnvironment: bool("useManagedEnvironment", fallback: false),
            timeoutSeconds: timeout, artifactDirectories: strings("artifactDirectories", maximum: maximumDirectories, fallback: []),
            artifactPatterns: strings("artifactPatterns", maximum: maximumPatterns, fallback: ["*.deb"]),
        )
        // A present but empty script must not become an absent legacy mode.
        if modes[0] == "script", result.script.isEmpty { throw invalid("/external/script", "must not be empty") }
        try result.validate(in: root)
        return result
    }

    /// Recheck at execution time: the project (including symlinks) may have changed since editing.
    /// Legacy scripts must exist as before. New executable/shell paths need not exist yet;
    /// launch failures belong to the runner. No executable is searched for or run here.
    public func validate(in root: URL) throws {
        guard (!script.isEmpty ? 1 : 0) + (executable != nil ? 1 : 0) + (shellCommand != nil ? 1 : 0) == 1 else {
            throw Self.invalid("/external", "declare exactly one of script, executable or shellCommand")
        }
        if script.isEmpty, interpreter != .sh { throw Self.invalid("/external/interpreter", "is only allowed with script") }
        if shellCommand == nil, shell != "sh" { throw Self.invalid("/external/shell", "is only allowed with shellCommand") }
        guard arguments.count <= Self.maximumArguments else { throw Self.invalid("/external/arguments", "has too many items") }
        for (index, argument) in arguments.enumerated() {
            guard Self.isText(argument, maximum: Self.maximumArgumentLength), !argument.contains("\n") else {
                throw Self.invalid("/external/arguments/\(index)", "must be one line of at most \(Self.maximumArgumentLength) bytes without NUL")
            }
        }
        if !script.isEmpty {
            let path = try Self.projectPath(script, in: root, field: "/external/script")
            var info = stat()
            guard stat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw Self.invalid("/external/script", "must be an existing regular project file")
            }
        }
        if let executable { _ = try Self.executablePath(executable, in: root, field: "/external/executable") }
        if let shellCommand {
            guard !shellCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  Self.isText(shellCommand, maximum: 32768) else {
                throw Self.invalid("/external/shellCommand", "must be a nonempty command of at most 32768 bytes without NUL")
            }
            guard arguments.isEmpty else { throw Self.invalid("/external/arguments", "is not allowed with shellCommand") }
            _ = try Self.executablePath(shell, in: root, field: "/external/shell")
        }
        if let name {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  Self.isText(name, maximum: 256), !name.contains("\n"), !name.contains("\r") else {
                throw Self.invalid("/external/name", "must be a nonempty single line of at most 256 bytes without NUL")
            }
        }
        _ = try Self.projectPath(workingDirectory, in: root, field: "/external/workingDirectory", directory: true)
        guard environment.count <= Self.maximumEnvironmentCount else { throw Self.invalid("/external/environment", "has too many entries") }
        var environmentBytes = 0
        for (key, value) in environment {
            guard !key.isEmpty, Self.isText(key, maximum: 256), !key.contains("="), Self.isText(value, maximum: 8192) else {
                throw Self.invalid("/external/environment", "keys must be 1...256 bytes without NUL or =; values at most 8192 bytes without NUL")
            }
            environmentBytes += key.utf8.count + value.utf8.count + 2
        }
        guard environmentBytes <= Self.maximumEnvironmentBytes else { throw Self.invalid("/external/environment", "exceeds \(Self.maximumEnvironmentBytes) bytes") }
        if let timeoutSeconds, !timeoutSeconds.isFinite || timeoutSeconds <= 0 || timeoutSeconds > TimeInterval(Self.maximumTimeoutSeconds) {
            throw Self.invalid("/external/timeoutSeconds", "must be finite, greater than zero and at most \(Self.maximumTimeoutSeconds)")
        }
        guard artifactDirectories.count <= Self.maximumDirectories else { throw Self.invalid("/external/artifactDirectories", "has too many items") }
        for (index, directory) in artifactDirectories.enumerated() {
            _ = try Self.projectPath(directory, in: root, field: "/external/artifactDirectories/\(index)", directory: true)
        }
        guard !artifactPatterns.isEmpty, artifactPatterns.count <= Self.maximumPatterns else {
            throw Self.invalid("/external/artifactPatterns", "must have 1...\(Self.maximumPatterns) filename globs")
        }
        for (index, pattern) in artifactPatterns.enumerated() {
            guard !pattern.isEmpty, pattern != ".", pattern != "..", Self.isText(pattern, maximum: 256),
                  !pattern.contains("/"), !pattern.contains("\\") else {
                throw Self.invalid("/external/artifactPatterns/\(index)", "must be a filename glob of at most 256 bytes without NUL or path separators")
            }
        }
    }

    public struct CommandLine: Sendable, Equatable {
        public var executable: String
        public var arguments: [String]
    }

    /// Arguments remain separate argv elements. Only shellCommand is passed as shell syntax.
    /// The returned bare executable name still needs the runner's PATH/bootstrap resolution.
    public func commandLine(in root: URL) throws -> CommandLine {
        try validate(in: root)
        if let executable {
            return try CommandLine(executable: Self.executablePath(executable, in: root, field: "/external/executable"), arguments: arguments)
        }
        if let shellCommand {
            return try CommandLine(executable: Self.executablePath(shell, in: root, field: "/external/shell"), arguments: ["-c", shellCommand])
        }
        return try CommandLine(executable: interpreter.rawValue, arguments: [Self.projectPath(script, in: root, field: "/external/script").path] + arguments)
    }

    public func resolvedWorkingDirectory(in root: URL) throws -> URL {
        try validate(in: root)
        return try Self.projectPath(workingDirectory, in: root, field: "/external/workingDirectory", directory: true)
    }

    /// Always starts with the pipeline-owned APELIN_PACKAGE_DIR, even with custom directories.
    /// The package directory is trusted runner input and may be outside the project.
    public func resolvedArtifactDirectories(in root: URL, packageDirectory: URL) throws -> [URL] {
        try validate(in: root)
        var directories = [packageDirectory]
        for (index, directory) in artifactDirectories.enumerated() {
            let resolved = try Self.projectPath(directory, in: root, field: "/external/artifactDirectories/\(index)", directory: true)
            if !directories.contains(resolved) { directories.append(resolved) }
        }
        return directories
    }

    private static func isText(_ text: String, maximum: Int) -> Bool {
        text.utf8.count <= maximum && !CanonicalPath.containsNUL(text)
    }

    private static func executablePath(_ text: String, in root: URL, field: String) throws -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, isText(text, maximum: maximumPathLength),
              !text.split(separator: "/").contains(".."), text != "." else {
            throw invalid(field, "must be an executable name or path without .. or NUL, at most \(maximumPathLength) bytes")
        }
        if text.hasPrefix("/") { return text }
        if text.contains("/") { return try projectPath(text, in: root, field: field).path }
        return text
    }

    /// Resolve each existing component before proceeding, including before a missing leaf.
    /// This rejects dangling/escaping links and loops, but permits paths created by the build.
    private static func projectPath(_ text: String, in root: URL, field: String, directory: Bool = false) throws -> URL {
        guard !text.isEmpty, isText(text, maximum: maximumPathLength), !text.hasPrefix("/"),
              !text.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == ".." }) else {
            throw invalid(field, "must be a project-relative path without .. or NUL, at most \(maximumPathLength) bytes")
        }
        guard let realRoot = CanonicalPath.resolve(root.path) else { throw invalid(field, "project root does not resolve") }
        var path = realRoot
        let components = text.split(separator: "/").filter { $0 != "." }
        for (index, component) in components.enumerated() {
            let candidate = path + "/" + component
            var info = stat()
            if lstat(candidate, &info) == 0 {
                guard let real = CanonicalPath.resolve(candidate), CanonicalPath.isCanonical(real, inside: realRoot) else {
                    throw invalid(field, "resolves outside the project or through an unresolved symbolic link")
                }
                path = real
                if index < components.count - 1 || directory {
                    guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw invalid(field, "is not a directory") }
                }
            } else {
                guard errno == ENOENT else { throw invalid(field, "cannot resolve project path") }
                path = candidate
            }
        }
        return URL(fileURLWithPath: path)
    }

    private static func invalid(_ field: String, _ problem: String) -> ApelinError {
        ApelinError(.badRequest, "apelin-project.json: \(field) \(problem)")
    }
}
