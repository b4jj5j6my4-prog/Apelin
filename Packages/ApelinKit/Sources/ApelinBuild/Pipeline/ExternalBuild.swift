import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinProject
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

/// External builds do not require a managed registry, mutate the manifest, or promise a load marker.
/// Command success and artifact discovery are separate outcomes (including successful zero-artifact builds).
enum ExternalBuild {
    struct Inputs: Sendable {
        var buildID: String
        var projectID: String
        var projectRoot: URL
        var declaration: ExternalBuildDeclaration
        var configuration: ConfigurationName
        var bootstrap: Bootstrap
        var workDirectory: URL
        var installRoot: String
        var home: String
        var timestamp: Int64 = .init(Date().timeIntervalSince1970)
        var timeout: TimeInterval = ExternalBuild.defaultTimeout
    }

    static let defaultTimeout: TimeInterval = 30 * 60
    static let filterPlistLimit: Int64 = 64 * 1024

    struct Failure: Error, CustomStringConvertible, Sendable {
        var category: String
        var description: String
        var errorNumber: Int32? = nil
    }

    static func run(inputs: Inputs, store: ProjectStore, reporter: BuildReporter, cancellation: BuildCancellation) throws -> [ArtifactRecord] {
        try cancellation.checkCancelled()
        let declaration = inputs.declaration
        try declaration.validate(in: inputs.projectRoot)
        // Never delete an existing work tree: a resumed run may still contain forensic evidence.
        // Only the worker-owned parent may create this directory, and every component is opened nofollow.
        try FileManager.default.createDirectory(at: inputs.workDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let parentPath = CanonicalPath.resolve(inputs.workDirectory.deletingLastPathComponent().path) else { throw POSIXError(.ENOENT) }
        let parent = try openDirectory(URL(fileURLWithPath: parentPath))
        defer { close(parent) }
        if mkdirat(parent, inputs.workDirectory.lastPathComponent, 0o700) != 0 {
            throw Failure(category: "setup", description: "external build work directory already exists or cannot be created")
        }
        let work = openat(parent, inputs.workDirectory.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard work >= 0 else { throw POSIXError(.EIO) }
        defer { close(work) }
        for name in ["package", "tmp", "artifacts"] {
            guard mkdirat(work, name, 0o700) == 0 else { throw POSIXError(.EIO) }
        }
        let packages = inputs.workDirectory.appendingPathComponent("package", isDirectory: true)
        let temporary = inputs.workDirectory.appendingPathComponent("tmp", isDirectory: true)
        let logFD = openat(work, "build.log", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard logFD >= 0 else { throw POSIXError(.EIO) }
        let log = FileHandle(fileDescriptor: logFD, closeOnDealloc: true)
        defer { try? log.close() }
        let started = Date()
        var resultMetadata: [String: Any] = [
            "buildID": inputs.buildID, "category": "setup", "artifactIDs": [String](),
            "startTime": ISO8601DateFormatter().string(from: started),
            "workingDirectory": declaration.workingDirectory,
            "inheritEnvironment": declaration.inheritEnvironment, "useManagedEnvironment": declaration.useManagedEnvironment,
        ]
        defer {
            let finished = Date()
            resultMetadata["finishTime"] = ISO8601DateFormatter().string(from: finished)
            resultMetadata["durationSeconds"] = finished.timeIntervalSince(started)
            try? writeMetadata(resultMetadata, named: "result.json", directory: work)
        }
        do {
            let root = CanonicalPath.resolve(inputs.projectRoot.path) ?? inputs.projectRoot.path
            let command = try declaration.commandLine(in: inputs.projectRoot)
            let cwd = try declaration.resolvedWorkingDirectory(in: inputs.projectRoot)
            let prepared = preparedEnvironment(inputs, projectRoot: root, packages: packages, temporary: temporary)
            let variables = prepared.variables
            let executableName = URL(fileURLWithPath: command.executable).lastPathComponent
            resultMetadata["executableName"] = executableName
            resultMetadata["managedEnvironment"] = prepared.metadata
            let timeout = declaration.timeoutSeconds ?? inputs.timeout
            guard timeout.isFinite, timeout > 0 else { throw Failure(category: "setup", description: "external timeout must be finite and positive") }
            // Do not persist command text, argv values, or environment values: any may contain credentials.
            try writeMetadata([
                "buildID": inputs.buildID, "startTime": ISO8601DateFormatter().string(from: started), "mode": declaration.executable != nil ? "executable" : declaration.shellCommand != nil ? "shell" : "script",
                "executableName": executableName, "managedEnvironment": prepared.metadata,
                "argumentCount": command.arguments.count, "workingDirectory": declaration.workingDirectory,
                "environmentNames": variables.keys.sorted(), "inheritEnvironment": declaration.inheritEnvironment,
                "useManagedEnvironment": declaration.useManagedEnvironment, "timeoutSeconds": timeout,
            ], named: "command.json", directory: work)
            let executable = try resolveExecutable(command.executable, path: variables["PATH"] ?? "", workingDirectory: cwd.path)
            let invocation = ToolInvocation(executable: executable, arguments: command.arguments, workingDirectory: cwd.path, environment: variables)
            let directories = try artifactDirectories(inputs, packages: packages)
            resultMetadata["category"] = "artifactDiscovery"
            let before = try snapshot(directories, patterns: declaration.artifactPatterns, cancellation: cancellation)
            reporter.stage("script", product: nil)
            reporter.log("external command; environment names: " + variables.keys.sorted().joined(separator: ", "))
            resultMetadata["category"] = "launch"
            let result = try cancellation.withTimeout(timeout, failure: Failure(category: "timeout", description: "external command ran past \(timeout) seconds and was stopped")) {
                try ToolRunner.run(invocation, cancellation: cancellation, onLine: reporter.log, onData: { try log.write(contentsOf: $0) })
            }
            resultMetadata["exitStatus"] = Int(result.status)
            resultMetadata["terminationReason"] = result.terminationSignal == nil ? "exit" : "signal"
            if let signal = result.terminationSignal { resultMetadata["terminationSignal"] = Int(signal) }
            guard result.status == 0 else { throw Failure(category: "exit", description: "external command failed with status \(result.status)") }
            resultMetadata["category"] = "artifactDiscovery"
            reporter.stage("verify", product: nil)
            let after = try snapshot(directories, patterns: declaration.artifactPatterns, cancellation: cancellation)
            let changed = after.keys.filter { before[$0] != after[$0] }.sorted()
            var records: [ArtifactRecord] = []
            for (index, source) in changed.enumerated() {
                try cancellation.checkCancelled()
                let artifactID = changed.count == 1 ? inputs.buildID : UUID().uuidString.lowercased()
                let relative = "artifacts/\(artifactID).deb"
                // Copy from a nofollow fd, then parse only the immutable work snapshot, never the project output.
                let digest = try copyPackage(URL(fileURLWithPath: source), to: relative, work: work, cancellation: cancellation)
                guard digest == after[source] else { throw Failure(category: "artifactDiscovery", description: "package changed while collecting artifact \(index + 1)") }
                let deb = inputs.workDirectory.appendingPathComponent(relative)
                let artifactFolder = openat(work, "artifacts", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard artifactFolder >= 0 else { throw POSIXError(.EIO) }
                defer { close(artifactFolder) }
                let artifactFD = openat(artifactFolder, deb.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard artifactFD >= 0 else { throw POSIXError(.EIO) }
                defer { close(artifactFD) }
                guard try Self.digest(artifactFD, cancellation: cancellation) == digest else {
                    throw Failure(category: "artifactDiscovery", description: "artifact snapshot changed before inspection")
                }
                let contents: DebArchiveReader.Contents
                let control: DebianControlFile
                do {
                    contents = try DebArchiveReader.contents(of: .descriptor(artifactFD), contentsLimit: filterPlistLimit, maximumEntryCount: 100_000)
                    control = try contents.control()
                } catch {
                    throw Failure(category: "artifactDiscovery", description: "artifact \(index + 1) is not a package Apelin can read")
                }
                guard let packageID = control.package, !packageID.isEmpty, let version = control.version, !version.isEmpty,
                      let architecture = control.architecture, !architecture.isEmpty else {
                    throw Failure(category: "artifactDiscovery", description: "artifact \(index + 1) names no Package, Version or Architecture")
                }
                var snapshotInfo = stat()
                guard fstat(artifactFD, &snapshotInfo) == 0 else { throw POSIXError(.EIO) }
                let artifactTarget: String
                switch architecture {
                case "iphoneos-arm64e": artifactTarget = Bootstrap.roothide.rawValue
                case "iphoneos-arm64": artifactTarget = Bootstrap.rootless.rawValue
                case "all": artifactTarget = inputs.bootstrap.rawValue
                default: artifactTarget = "unknown"
                }
                let record = ArtifactRecord(
                    artifactID: artifactID, buildID: inputs.buildID, projectID: inputs.projectID, configuration: inputs.configuration.rawValue, bootstrap: artifactTarget,
                    path: deb.path, digest: digest, byteCount: Int64(snapshotInfo.st_size), packageID: packageID, packageVersion: version, architecture: architecture,
                    packagingDigest: packagingDigest(control: control, contents: contents), buildSystem: .external, log: inputs.workDirectory.appendingPathComponent("build.log").path, loadCheck: nil,
                    createdAt: Date(timeIntervalSince1970: TimeInterval(inputs.timestamp)), packageFiles: ArtifactRecord.packageFiles(of: contents)
                )
                records.append(record)
            }
            try cancellation.checkCancelled()
            let artifacts = ArtifactStore(store: store)
            var saved: [String] = []
            do {
                for record in records {
                    try cancellation.checkCancelled()
                    if inputs.configuration == .release { DistributionCheck.packageFindings(record, store: store).forEach(reporter.diagnostic) }
                    try artifacts.save(record)
                    saved.append(record.artifactID)
                }
                try cancellation.checkCancelled()
            } catch {
                for id in saved { try? FileManager.default.removeItem(at: artifacts.url(of: id)) }
                throw error
            }
            resultMetadata["category"] = "succeeded"
            resultMetadata["artifactIDs"] = records.map(\.artifactID)
            return records
        } catch {
            let category = (error as? Failure)?.category ?? (error is BuildCancelled ? "cancelled" : resultMetadata["category"] as? String ?? "setup")
            resultMetadata["category"] = category
            if resultMetadata["terminationReason"] == nil {
                resultMetadata["terminationReason"] = category == "timeout" || category == "cancelled" ? category : "error"
            }
            let number = (error as? Failure)?.errorNumber ?? (error as? ToolLaunchFailure)?.code ?? (error as? POSIXError)?.code.rawValue
            if let number {
                resultMetadata["errno"] = Int(number)
                resultMetadata["systemReason"] = String(cString: strerror(number))
            }
            if let launch = error as? ToolLaunchFailure { resultMetadata["operation"] = launch.operation }
            if error is BuildCancelled { throw error }
            let context = " [executable: " + (resultMetadata["executableName"] as? String ?? "unresolved")
                + "; cwd: " + declaration.workingDirectory + "; inheritEnvironment: " + String(declaration.inheritEnvironment)
                + "; useManagedEnvironment: " + String(declaration.useManagedEnvironment) + "]"
            let reason = (error as? Failure)?.description ?? (error as? ToolLaunchFailure)?.description
                ?? number.map { String(cString: strerror($0)) } ?? "unspecified failure (details redacted)"
            throw Failure(category: category, description: "external build " + category + ": " + reason + context, errorNumber: number)
        }
    }

    struct PreparedEnvironment {
        var variables: [String: String]
        var metadata: [String: Any]
    }

    static func environment(_ inputs: Inputs, projectRoot: String, packages: URL, temporary: URL) -> [String: String] {
        preparedEnvironment(inputs, projectRoot: projectRoot, packages: packages, temporary: temporary).variables
    }

    static func preparedEnvironment(_ inputs: Inputs, projectRoot: String, packages: URL, temporary: URL) -> PreparedEnvironment {
        let declaration = inputs.declaration
        var variables = declaration.inheritEnvironment ? ProcessInfo.processInfo.environment : [:]
        var metadata: [String: Any] = ["requested": declaration.useManagedEnvironment]
        if declaration.useManagedEnvironment {
            // Resolve once: the metadata must describe exactly the environment merged below.
            let managed = DevelopmentEnvironment.prepared(home: inputs.home, projectDirectory: projectRoot)
            variables.merge(managed.variables(basePath: DevelopmentEnvironment.searchPath(installRoot: inputs.installRoot))) { _, new in new }
            if let toolchain = managed.toolchain {
                metadata["toolchain"] = ["id": toolchain.record.id, "source": toolchain.source.rawValue]
            }
            if let sdk = managed.sdk { metadata["sdk"] = ["id": sdk.record.id, "source": sdk.source.rawValue] }
        }
        if variables["PATH"] == nil { variables["PATH"] = DevelopmentEnvironment.searchPath(installRoot: inputs.installRoot).joined(separator: ":") }
        // Build identity is legacy plumbing, not a requirement to inject a marker into the user's binary.
        variables.merge([
            "HOME": inputs.home, "TMPDIR": temporary.path + "/", "LANG": "en_US.UTF-8", "TERM": "dumb",
            "APELIN_BUILD_ID": inputs.buildID,
            "APELIN_BOOTSTRAP": inputs.bootstrap.rawValue, "APELIN_ARCHITECTURE": inputs.bootstrap.layout.architecture,
            "APELIN_PREFIX": inputs.bootstrap.layout.installPrefix, "APELIN_CONFIGURATION": inputs.configuration == .debug ? "debug" : "release",
            "APELIN_PROJECT_ROOT": projectRoot, "APELIN_PACKAGE_DIR": packages.path,
        ]) { _, new in new }
        variables.merge(declaration.environment) { _, new in new }
        // Do not let inherited/explicit unrelated task identity masquerade as this build's legacy ID.
        variables["APELIN_BUILD_ID"] = inputs.buildID
        metadata["overriddenVariableNames"] = declaration.environment.keys.sorted()
        return PreparedEnvironment(variables: variables, metadata: metadata)
    }

    static func resolveExecutable(_ name: String, path: String, workingDirectory: String) throws -> String {
        let candidates: [String]
        if name.contains("/") {
            candidates = [name.hasPrefix("/") ? name : workingDirectory + "/" + name]
        } else {
            candidates = path.components(separatedBy: ":").map { directory in
                let base = directory.hasPrefix("/") ? directory : workingDirectory + (directory.isEmpty ? "" : "/" + directory)
                return base + "/" + name
            }
        }
        var failureNumber: Int32 = ENOENT
        for candidate in candidates {
            var info = stat()
            guard stat(candidate, &info) == 0 else {
                if errno != ENOENT && errno != ENOTDIR { failureNumber = errno }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFREG else { failureNumber = EACCES; continue }
            if access(candidate, X_OK) == 0 { return candidate }
            failureNumber = errno
        }
        throw Failure(category: "launch", description: "executable '" + URL(fileURLWithPath: name).lastPathComponent + "' was not executable on the configured PATH: " + String(cString: strerror(failureNumber)), errorNumber: failureNumber)
    }

    private static func writeMetadata(_ metadata: [String: Any], named name: String, directory: Int32) throws {
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys, .prettyPrinted])
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
    }

    /// Walk from / with openat so no ancestor (not just the leaf) can be a symbolic link.
    private static func openDirectory(_ url: URL) throws -> Int32 {
        guard let fd = try openDirectoryIfPresent(url) else { throw Failure(category: "artifactDiscovery", description: "artifact directory does not exist") }
        return fd
    }

    private static func openDirectoryIfPresent(_ url: URL) throws -> Int32? {
        guard url.isFileURL, url.path.hasPrefix("/"), !CanonicalPath.containsNUL(url.path),
              !url.pathComponents.contains("..") else {
            throw Failure(category: "artifactDiscovery", description: "artifact directory must be an absolute path without parent traversal")
        }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        // The callers pass lexical paths with validated components. Foundation's
        // standardizedFileURL can turn /private/tmp back into the /tmp symlink on
        // Darwin, undoing realpath and making O_NOFOLLOW reject a valid root.
        // Do not resolve links here: project-controlled symlinks must still fail.
        for component in url.pathComponents where component != "/" {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let savedErrno = errno
            close(fd)
            if next < 0, savedErrno == ENOENT { return nil }
            guard next >= 0 else { throw Failure(category: "artifactDiscovery", description: "artifact directory is symbolic or outside the allowed root") }
            fd = next
        }
        return fd
    }

    private static func artifactDirectories(_ inputs: Inputs, packages: URL) throws -> [URL] {
        // The project root itself may have a platform alias (/var -> /private/var); resolve it once.
        guard let root = CanonicalPath.resolve(inputs.projectRoot.path), let work = CanonicalPath.resolve(packages.deletingLastPathComponent().path) else { throw POSIXError(.ENOENT) }
        let directories = [URL(fileURLWithPath: work).appendingPathComponent("package")] + inputs.declaration.artifactDirectories.map {
            $0.split(separator: "/").filter { $0 != "." }.reduce(URL(fileURLWithPath: root)) { $0.appendingPathComponent(String($1)) }
        }
        var seen = Set<String>()
        return directories.filter { seen.insert($0.path).inserted }
    }

    static func snapshot(_ directories: [URL], patterns: [String], cancellation: BuildCancellation) throws -> [String: String] {
        var result: [String: String] = [:]
        for directory in directories {
            // Missing output roots before a command are normal; existing symlinks are not.
            guard let fd = try openDirectoryIfPresent(directory) else { continue }
            defer { close(fd) }
            try walk(fd, path: directory.path, patterns: patterns, result: &result, cancellation: cancellation)
        }
        return result
    }

    private static func walk(_ fd: Int32, path: String, patterns: [String], result: inout [String: String], cancellation: BuildCancellation, depth: Int = 0) throws {
        guard depth < 128 else { throw Failure(category: "artifactDiscovery", description: "artifact directory nesting exceeds the inspection limit") }
        guard let stream = fdopendir(dup(fd)) else { throw POSIXError(.EIO) }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw POSIXError(.EIO) }
                break
            }
            try cancellation.checkCancelled()
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw POSIXError(.EIO) }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFDIR {
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw Failure(category: "artifactDiscovery", description: "artifact directory changed during discovery") }
                defer { close(child) }
                try walk(child, path: path + "/" + name, patterns: patterns, result: &result, cancellation: cancellation, depth: depth + 1)
            } else if patterns.contains(where: { fnmatch($0, name, 0) == 0 }) {
                guard kind == S_IFREG else { throw Failure(category: "artifactDiscovery", description: "matched artifact is not a regular file (symbolic links are not accepted)") }
                let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard file >= 0 else { throw POSIXError(.EIO) }
                defer { close(file) }
                try requirePath(file, path: path + "/" + name)
                result[path + "/" + name] = try digest(file, cancellation: cancellation)
                try requirePath(file, path: path + "/" + name)
            } else if kind == S_IFLNK {
                // Never descend through a link, even a link pointing back into the project.
                continue
            }
        }
    }

    /// F_GETPATH catches a directory moved outside its permitted tree after openat returned.
    private static func requirePath(_ fd: Int32, path: String) throws {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0, String(cString: buffer) == path else {
            throw Failure(category: "artifactDiscovery", description: "artifact moved outside its discovery path")
        }
    }

    private static func digest(_ fd: Int32, destination: FileHandle? = nil, cancellation: BuildCancellation) throws -> String {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        guard info.st_size <= 4 << 30 else { throw Failure(category: "artifactDiscovery", description: "artifact exceeds the 4 GiB inspection limit") }
        var hash = SHA256(), total: Int64 = 0, buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try cancellation.checkCancelled()
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw POSIXError(.EIO) }
            if count == 0 { break }
            total += Int64(count)
            guard total <= 4 << 30 else { throw Failure(category: "artifactDiscovery", description: "artifact exceeds the 4 GiB inspection limit") }
            let data = Data(buffer.prefix(count))
            hash.update(data: data)
            try destination?.write(contentsOf: data)
        }
        var after = stat()
        guard fstat(fd, &after) == 0, total == Int64(info.st_size), info.st_size == after.st_size,
              info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              info.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw Failure(category: "artifactDiscovery", description: "artifact changed during discovery or snapshot copying")
        }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func copyPackage(_ source: URL, to relative: String, work: Int32, cancellation: BuildCancellation) throws -> String {
        let parent = try openDirectory(source.deletingLastPathComponent())
        defer { close(parent) }
        let fd = openat(parent, source.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure(category: "artifactDiscovery", description: "artifact disappeared or became a symbolic link") }
        defer { close(fd) }
        let folder = openat(work, "artifacts", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw POSIXError(.EIO) }
        defer { close(folder) }
        let destination = openat(folder, URL(fileURLWithPath: relative).lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard destination >= 0 else { throw POSIXError(.EIO) }
        let handle = FileHandle(fileDescriptor: destination, closeOnDealloc: true)
        defer { try? handle.close() }
        let snapshotDigest = try digest(fd, destination: handle, cancellation: cancellation)
        try requirePath(fd, path: source.path)
        guard fsync(destination) == 0, fchmod(destination, 0o400) == 0 else { throw POSIXError(.EIO) }
        return snapshotDigest
    }

    /// Install approval digest: control fields minus `Version`, extra control members by hash, and data paths/kinds/modes.
    static func packagingDigest(control: DebianControlFile, contents: DebArchiveReader.Contents) -> String {
        let fields: [JSONDocument] = control.fields.filter { $0.name.caseInsensitiveCompare("Version") != .orderedSame }.map { .array([.string($0.name), .string($0.value)]) }
        let members: [(key: String, value: JSONDocument)] = contents.controlFiles.filter { $0.key != "control" }.sorted { $0.key < $1.key }.map { (key: $0.key, value: .string(CanonicalJSON.sha256Tag($0.value))) }
        let files: [JSONDocument] = contents.entries.map { .array([.string($0.path), .string(kindName($0.kind)), .integer(Int64($0.mode))]) }
        return CanonicalJSON.digest(.object(JSONObject([
            (key: "description", value: .string("apelin.external-packaging")), (key: "version", value: .integer(1)),
            (key: "control", value: .array(fields)), (key: "members", value: .object(JSONObject(members))), (key: "files", value: .array(files)),
        ])))
    }

    private static func kindName(_ kind: DebArchiveReader.EntryKind) -> String {
        switch kind {
        case .file: "file"
        case .directory: "directory"
        case let .symbolicLink(target): "link " + target
        case let .hardLink(target): "hardlink " + target
        case let .other(type): "other \(type)"
        }
    }
}
