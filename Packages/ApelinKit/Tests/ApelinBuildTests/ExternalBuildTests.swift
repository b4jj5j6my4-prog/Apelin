@testable import ApelinBuild
import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

final class ExternalBuildTests: XCTestCase {
    private var scratch: URL!
    private var worker: BuildWorker!

    override func setUpWithError() throws {
        scratch = try scratchDirectory("apelin-external-build")
        // The Mac's own /bin/sh stands in for the bootstrap's.
        (_, worker) = try makeWorker(in: scratch, installRoot: "/", extensions: false)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func workspace(script: String, external: String? = #"{"script": "apelin/build.sh"}"#) throws -> (id: String, root: URL) {
        let template = try XCTUnwrap(worker.extensionList().extensions.first { $0.kind == .workspace }?.templates.first)
        let created = try worker.projectCreate(ProjectCreateRequest(templateID: template.id, name: "Imported \(UUID().uuidString.prefix(8))"))
        let root = URL(fileURLWithPath: created.path, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("apelin"), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: root.appendingPathComponent("apelin/build.sh"))
        if let external {
            try editManifest(at: root) { $0["external"] = try JSONSerialization.jsonObject(with: Data(external.utf8), options: .fragmentsAllowed) }
        }
        return (created.projectID, root)
    }

    private func package(_ layout: PackageLayout, id: String = "com.example.imported", version: String = "1.0.1", depends: String = "mobilesubstrate") throws -> URL {
        var control = DebianControlFile(package: id, version: version, architecture: layout.architecture, description: "Imported")
        control["Depends"] = depends
        var writer = DebPackageWriter(control: control)
        writer.entries = try [
            .file(layout.tweakLibrary(named: "Imported"), contents: Data(repeating: 0xCF, count: 64), mode: 0o755),
            .file(layout.tweakFilter(named: "Imported"), contents: Data("{ Filter = { Bundles = ( \"com.apple.springboard\" ); }; }\n".utf8)),
        ]
        let url = scratch.appendingPathComponent("\(UUID().uuidString)-sample.deb")
        try writer.write(toPath: url.path)
        return url
    }

    private func build(_ projectID: String, configuration: BuildConfiguration = .debug, bootstrap: BuildBootstrap = .roothide) throws -> (TaskID, BuildEvents) {
        try runWorkerBuild(worker, BuildStartRequest(projectID: projectID, configuration: configuration, bootstrap: bootstrap), timeout: 60)
    }

    func testDeclarationIsReadStrictly() throws {
        let root = scratch.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try Data("exit 0\n".utf8).write(to: root.appendingPathComponent("scripts/build.sh"))
        func read(_ external: String) throws -> ExternalBuildDeclaration? {
            try ExternalBuildDeclaration.read(StrictJSON.parse(Data(#"{"kind": "workspace", "external": \#(external)}"#.utf8)), root: root)
        }
        XCTAssertEqual(try read(#"{"script": "scripts/build.sh", "interpreter": "bash", "arguments": ["--fast"]}"#), ExternalBuildDeclaration(script: "scripts/build.sh", interpreter: .bash, arguments: ["--fast"]))
        XCTAssertEqual(try read(#"{"script": "scripts/build.sh"}"#)?.interpreter, .sh)
        XCTAssertNil(try ExternalBuildDeclaration.read(StrictJSON.parse(Data(#"{"kind": "workspace"}"#.utf8)), root: root))
        for (external, field) in [
            (#""scripts/build.sh""#, "/external "), (#"{"interpreter": "sh"}"#, "/external/script"),
            (#"{"script": "../outside.sh"}"#, "/external/script"), (#"{"script": "/bin/sh"}"#, "/external/script"),
            (#"{"script": "scripts/missing.sh"}"#, "/external/script"),
            (#"{"script": "scripts"}"#, "/external/script"), (#"{"script": "scripts/build.sh", "command": "make"}"#, "/external/command"),
            (#"{"script": "scripts/build.sh", "interpreter": "ruby"}"#, "/external/interpreter"),
            (#"{"script": "scripts/build.sh", "arguments": "--fast"}"#, "/external/arguments"),
            (#"{"script": "scripts/build.sh", "arguments": ["a\nb"]}"#, "/external/arguments/0"),
        ] {
            XCTAssertThrowsError(try read(external), external) { XCTAssertTrue("\($0)".contains(field), "\(external): \($0)") }
        }
        let many = "[" + Array(repeating: #""x""#, count: 33).joined(separator: ",") + "]"
        XCTAssertThrowsError(try read(#"{"script": "scripts/build.sh", "arguments": \#(many)}"#))
    }

    func testCheckSaysExternalAndWhetherABuildIsDeclared() throws {
        let undeclared = try workspace(script: "exit 0\n", external: nil)
        let bare = try worker.projectCheck(ProjectCheckRequest(projectID: undeclared.id))
        XCTAssertEqual(bare.buildSystem, .external)
        XCTAssertTrue(!bare.passed && bare.diagnostics.first?.field == "/external" && bare.descriptionDigests == nil)

        let declared = try workspace(script: "exit 0\n")
        let checked = try worker.projectCheck(ProjectCheckRequest(projectID: declared.id))
        XCTAssertTrue(checked.buildSystem == .external && checked.passed && checked.descriptionDigests == nil, "\(checked.diagnostics)")

        XCTAssertThrowsError(try worker.buildStart(BuildStartRequest(projectID: undeclared.id), taskID: TaskID.make()) { _, _, _ in }) {
            XCTAssertEqual(($0 as? ApelinError)?.code, .badRequest)
        }
    }

    /// A workspace rewritten by hand as a description answers its SDK switch with field-by-field diagnostics.
    func testASwitchOnAWorkspaceRewrittenAsADescriptionAnswersItsCheck() throws {
        let imported = try workspace(script: "exit 0\n")
        try editManifest(at: imported.root) { $0["kind"] = "tweak"; $0["buildSystem"] = nil; $0["external"] = nil }
        let check = try worker.projectCheck(ProjectCheckRequest(projectID: imported.id, environment: ProjectEnvironmentChoice(sdkID: "iPhoneOS18.2-aaaaaaaa")))
        XCTAssertTrue(!check.passed && check.environment == nil && check.buildSystem == nil)
        let invalid = check.diagnostics.filter { $0.code == "project.invalid" }
        for missing in ["missing template", "missing environment"] {
            XCTAssertTrue(invalid.contains { $0.field == "/" && $0.message == missing }, "\(missing): \(check.diagnostics)")
        }
    }

    func testBuildRunsTheScriptAndRegistersItsOnePackage() throws {
        let deb = try package(.roothide)
        let project = try workspace(script: "env > \"$APELIN_PROJECT_ROOT/env.txt\"\necho building\ncp \"$1\" \"$APELIN_PACKAGE_DIR/\"\n", external: #"{"script": "apelin/build.sh", "arguments": ["\#(deb.path)"]}"#)
        let (taskID, events) = try build(project.id)
        let last = try XCTUnwrap(events.last)
        XCTAssertEqual(events.state, "succeeded", "\(last) \(events.logLines)")
        XCTAssertTrue(last["artifactID"]?.stringValue == taskID.rawValue && last["packageID"]?.stringValue == "com.example.imported" && last["version"]?.stringValue == "1.0.1" && last["bootstrap"]?.stringValue == "roothide")
        XCTAssertEqual(events.stages, ["script", "verify"])
        XCTAssertTrue(events.logLines.contains("building"))

        let artifact = try events.artifact()
        let work = worker.store.workDirectory(projectID: project.id, buildID: taskID.rawValue)
        XCTAssertTrue(artifact.projectID == project.id && artifact.buildID == taskID.rawValue && artifact.path == work.appendingPathComponent("artifacts/\(taskID.rawValue).deb").path)
        XCTAssertEqual(artifact.digest, try CanonicalJSON.sha256Tag(Data(contentsOf: deb)))
        XCTAssertEqual(artifact.packageFiles, ["/Library/MobileSubstrate/DynamicLibraries/Imported.dylib", "/Library/MobileSubstrate/DynamicLibraries/Imported.plist"])

        let record = try ArtifactStore(store: worker.store).load(taskID.rawValue)
        XCTAssertTrue(record.buildSystem == .external && record.buildDigest == nil && record.packagingDigest == artifact.packagingDigest && record.architecture == "iphoneos-arm64e")
        XCTAssertNil(record.loadCheck)
        XCTAssertEqual(last["artifactIDs"], .array([.string(taskID.rawValue)]))
        XCTAssertEqual(events.payloads("artifactDiscovery").first?["count"]?.doubleValue, 1)

        let envLines = try String(contentsOf: project.root.appendingPathComponent("env.txt"), encoding: .utf8).split(separator: "\n")
        for line in ["APELIN_BUILD_ID=\(taskID.rawValue)", "APELIN_BOOTSTRAP=roothide", "APELIN_ARCHITECTURE=iphoneos-arm64e", "APELIN_PREFIX=", "APELIN_CONFIGURATION=debug", "APELIN_PACKAGE_DIR=\(work.appendingPathComponent("package").path)"] {
            XCTAssertTrue(envLines.contains(Substring(line)), "Missing expected build environment entry: \(line)")
        }
    }

    func testExternalBuildNeverFormatsTheManifest() throws {
        let project = try workspace(script: "cp apelin-project.json \"$APELIN_PACKAGE_DIR/../seen.json\"\n")
        let manifest = project.root.appendingPathComponent("apelin-project.json")
        XCTAssertEqual(chmod(manifest.path, 0o640), 0)
        let original = try Data(contentsOf: manifest)
        let inode = try FileManager.default.attributesOfItem(atPath: manifest.path)[.systemFileNumber]
        let (taskID, first) = try build(project.id)
        XCTAssertEqual(first.state, "succeeded", "\(first.logLines)")
        XCTAssertEqual(try Data(contentsOf: manifest), original)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: manifest.path)[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: manifest.path)[.systemFileNumber] as? NSNumber, inode as? NSNumber)
        let work = worker.store.workDirectory(projectID: project.id, buildID: taskID.rawValue)
        XCTAssertEqual(try Data(contentsOf: work.appendingPathComponent("seen.json")), original)
        XCTAssertFalse(first.logLines.contains { $0.contains("formatted apelin-project.json") })
        XCTAssertEqual(first.last?["artifactIDs"], .array([]))
        XCTAssertNil(first.last?["artifactID"])
    }

    func testPackageFilesKeepTheShallowestWhenCapped() throws {
        var writer = DebPackageWriter(control: DebianControlFile(package: "com.example.big", version: "1", architecture: "iphoneos-arm64e", description: "Big"))
        writer.entries = (0 ..< 300).map { .file(String(format: "/Applications/Big.app/Assets/a%03d", $0), contents: Data()) }
            + [.file("/Applications/Big.app/Big", contents: Data(), mode: 0o755), .symbolicLink("/usr/bin/big", target: "../../Applications/Big.app/Big")]
        let files = try ArtifactRecord.packageFiles(of: DebArchiveReader.contents(of: .data(writer.data())))
        XCTAssertEqual(files.count, BuildArtifact.maximumPackageFiles)
        XCTAssertEqual(Array(files.prefix(3)), ["/Applications/Big.app/Big", "/usr/bin/big", "/Applications/Big.app/Assets/a000"])
        XCTAssertFalse(files.contains("/Applications/Big.app"))
    }

    func testReleaseBuildReportsWhatThePackageShouldNotCarry() throws {
        let local = try package(.roothide, id: "local.apelin.imported"), rootless = try package(.rootless, id: "com.example.other")
        let project = try workspace(script: "if [ \"$APELIN_BOOTSTRAP\" = rootless ]; then cp \"$2\" \"$APELIN_PACKAGE_DIR/\"; else cp \"$1\" \"$APELIN_PACKAGE_DIR/\"; fi\n", external: #"{"script": "apelin/build.sh", "arguments": ["\#(local.path)", "\#(rootless.path)"]}"#)
        func findings(_ events: BuildEvents) -> [String] {
            XCTAssertEqual(events.state, "succeeded", "\(events.logLines)")
            return events.payloads("diagnostic").compactMap { $0["code"]?.stringValue }.filter { $0.hasPrefix("distribution.") }
        }
        XCTAssertEqual(try findings(build(project.id).1), [])
        XCTAssertEqual(try findings(build(project.id, configuration: .release).1), ["distribution.package.id.local"])
        XCTAssertEqual(try findings(build(project.id, configuration: .release).1), ["distribution.package.id.local", "distribution.version.packaged"])
        let other = try build(project.id, configuration: .release, bootstrap: .rootless).1
        XCTAssertEqual(findings(other), ["distribution.package.id.differs"])
        XCTAssertEqual(other.payloads("diagnostic").first?["severity"]?.stringValue, "warning")
    }

    func testPackagingDigestIgnoresTheVersionButNotTheControlOrPaths() throws {
        func digest(_ url: URL) throws -> String {
            let contents = try DebArchiveReader.contents(of: .path(url.path))
            return try ExternalBuild.packagingDigest(control: contents.control(), contents: contents)
        }
        let first = try digest(package(.roothide))
        XCTAssertEqual(try digest(package(.roothide, version: "1.0.2")), first)
        XCTAssertNotEqual(try digest(package(.roothide, depends: "mobilesubstrate, preferenceloader")), first)
        XCTAssertNotEqual(try digest(package(.rootless)), first)
    }

    func testBuildFailsWithWhy() throws {
        for (script, arguments, expected) in [
            ("echo broken >&2\nexit 3\n", "[]", "external command failed with status 3"),
            ("echo not a package > \"$APELIN_PACKAGE_DIR/x.deb\"\n", "[]", "is not a package Apelin can read"),
        ] {
            let project = try workspace(script: script, external: #"{"script": "apelin/build.sh", "arguments": \#(arguments)}"#)
            let (_, events) = try build(project.id)
            let message = events.last?["message"]?.stringValue ?? ""
            XCTAssertTrue(events.state == "failed" && message.contains(expected), "\(script): \(message)")
        }
    }

    private func metadata(_ name: String, taskID: TaskID, projectID: String) throws -> [String: Any] {
        let work = worker.store.workDirectory(projectID: projectID, buildID: taskID.rawValue)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: work.appendingPathComponent(name))) as? [String: Any])
    }

    func testDirectModeUsesConfiguredPATHAndPreservesArgumentsAndCWD() throws {
        let project = try workspace(script: "", external: #"{"executable":"capture","arguments":["a b","$HOME;$(id)",""],"workingDirectory":"sub","inheritEnvironment":false,"environment":{"PATH":"../tools:/bin:/usr/bin","SDKROOT":"caller-sdk","TOKEN":"do-not-log-me"}}"#)
        let tools = project.root.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project.root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let capture = tools.appendingPathComponent("capture")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$#\" \"$1\" \"$2\" \"$3\" \"$SDKROOT\" > \"$APELIN_PROJECT_ROOT/captured\"\n".utf8).write(to: capture)
        XCTAssertEqual(chmod(capture.path, 0o755), 0)
        let (task, events) = try build(project.id)
        XCTAssertEqual(events.state, "succeeded", "\(events.last as Any)")
        let lines = try String(contentsOf: project.root.appendingPathComponent("captured"), encoding: .utf8)
        XCTAssertEqual(lines, project.root.appendingPathComponent("sub").path + "\n3\na b\n$HOME;$(id)\n\ncaller-sdk\n")
        let command = try metadata("command.json", taskID: task, projectID: project.id)
        XCTAssertEqual(command["mode"] as? String, "executable")
        XCTAssertEqual(command["workingDirectory"] as? String, "sub")
        XCTAssertTrue((command["environmentNames"] as? [String] ?? []).contains("TOKEN"))
        XCTAssertFalse(String(describing: command).contains("do-not-log-me"))
        XCTAssertFalse(events.logLines.joined().contains("do-not-log-me"))
        XCTAssertTrue((command["environmentNames"] as? [String] ?? []).contains("APELIN_BUILD_ID"))
        XCTAssertEqual(try metadata("result.json", taskID: task, projectID: project.id)["category"] as? String, "succeeded")
    }

    func testExplicitShellCAndZeroPackagesSucceed() throws {
        let project = try workspace(script: "", external: #"{"shellCommand":"printf '%s' shell > result.txt; printf '%s' output","shell":"/bin/sh","inheritEnvironment":false}"#)
        let (_, events) = try build(project.id)
        XCTAssertEqual(events.state, "succeeded")
        XCTAssertEqual(try String(contentsOf: project.root.appendingPathComponent("result.txt"), encoding: .utf8), "shell")
        XCTAssertEqual(events.last?["artifactIDs"], .array([]))
        XCTAssertEqual(events.payloads("artifactDiscovery").first?["count"]?.doubleValue, 0)
        XCTAssertTrue(events.payloads("artifact").isEmpty)
    }

    func testMultiPackageDiscoveryKeepsRealArchitecturesAndSnapshots() throws {
        let a = try package(.roothide), b = try package(.rootless, id: "com.example.second")
        let project = try workspace(script: "mkdir -p out/nested\ncp \"$1\" out/a.deb\ncp \"$2\" out/nested/b.deb\ncp \"$1\" out/ignored.pkg\n", external: #"{"script":"apelin/build.sh","arguments":["\#(a.path)","\#(b.path)"],"artifactDirectories":["out"],"artifactPatterns":["*.deb"]}"#)
        let (task, events) = try build(project.id)
        XCTAssertEqual(events.state, "succeeded", "\(events.last as Any)")
        let ids = try XCTUnwrap(events.last?["artifactIDs"]).decode([String].self)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertFalse(ids.contains(task.rawValue))
        XCTAssertTrue(ids.allSatisfy { UUID(uuidString: $0) != nil })
        XCTAssertNil(events.last?["artifactID"])
        XCTAssertEqual(events.payloads("artifact").count, 2)
        let records = try ids.map { try ArtifactStore(store: worker.store).load($0) }
        XCTAssertEqual(Set(records.map(\.architecture)), ["iphoneos-arm64", "iphoneos-arm64e"])
        XCTAssertEqual(Set(records.map(\.bootstrap)), ["roothide", "rootless"])
        XCTAssertTrue(records.allSatisfy { ($0.architecture == "iphoneos-arm64e") == ($0.bootstrap == "roothide") })
        XCTAssertTrue(records.allSatisfy { $0.buildID == task.rawValue && $0.loadCheck == nil && $0.path.contains("/artifacts/") })
        try FileManager.default.removeItem(at: project.root.appendingPathComponent("out"))
        for record in records { XCTAssertEqual(record.digest, try CanonicalJSON.sha256Tag(Data(contentsOf: URL(fileURLWithPath: record.path)))) }
    }

    func testDefaultPackageDirectorySupportsMultipleArtifactsAndResumeNeverReplaysCommand() throws {
        let deb = try package(.roothide)
        let project = try workspace(script: "cp \"$1\" \"$APELIN_PACKAGE_DIR/a.deb\"\ncp \"$1\" \"$APELIN_PACKAGE_DIR/b.deb\"\n", external: #"{"script":"apelin/build.sh","arguments":["\#(deb.path)"]}"#)
        let (task, first) = try build(project.id)
        XCTAssertEqual(first.state, "succeeded")
        let oldIDs = try XCTUnwrap(first.last?["artifactIDs"]).decode([String].self)
        XCTAssertEqual(oldIDs.count, 2)
        let original = worker.store.workDirectory(projectID: project.id, buildID: task.rawValue)
        let oldLog = try Data(contentsOf: original.appendingPathComponent("build.log"))
        let recordBytes = try oldIDs.map { try Data(contentsOf: ArtifactStore(store: worker.store).url(of: $0)) }
        try Data("echo replayed > replayed.txt\n".utf8).write(to: project.root.appendingPathComponent("apelin/build.sh"))
        XCTAssertThrowsError(try worker.buildStart(BuildStartRequest(projectID: project.id), taskID: task, resumed: true) { _, _, _ in }) {
            XCTAssertEqual(($0 as? ApelinError)?.code, .conflict)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.root.appendingPathComponent("replayed.txt").path))
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("build.log")), oldLog)
        for (id, bytes) in zip(oldIDs, recordBytes) {
            XCTAssertEqual(try Data(contentsOf: ArtifactStore(store: worker.store).url(of: id)), bytes)
        }
        // Recovery is an explicit fresh invocation, not silent replay of the interrupted task.
        let (_, fresh) = try build(project.id)
        XCTAssertEqual(fresh.state, "succeeded")
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.root.appendingPathComponent("replayed.txt").path))
    }

    func testSameProjectConcurrentBuildReturnsConflictAndOtherProjectCanRun() throws {
        let project = try workspace(script: "sleep 30\n")
        let task = TaskID.make(), first = BuildEvents()
        try worker.buildStart(BuildStartRequest(projectID: project.id), taskID: task) { first.append($0, $1, $2) }
        defer { worker.cancel(task) }
        XCTAssertThrowsError(try worker.buildStart(BuildStartRequest(projectID: project.id), taskID: TaskID.make()) { _, _, _ in }) {
            XCTAssertEqual(($0 as? ApelinError)?.code, .conflict)
        }
        let unrelated = try workspace(script: "printf independent\n")
        XCTAssertEqual(try build(unrelated.id).1.state, "succeeded")
        worker.cancel(task)
        XCTAssertEqual(first.finished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(first.state, "cancelled")
        try Data("exit 0\n".utf8).write(to: project.root.appendingPathComponent("apelin/build.sh"))
        XCTAssertEqual(try build(project.id).1.state, "succeeded")
    }

    func testApprovedExternalSnapshotRejectsChangesBeforeRunningAndAcceptsFormattingDifferences() throws {
        let project = try workspace(script: "printf ran > ran.txt\n", external: #"{"script":"apelin/build.sh","environment":{"TOKEN":"current-secret"}}"#)
        for approved in [
            #"{"script":"apelin/build.sh","environment":{"TOKEN":"old-secret"}}"#,
            #"{"shellCommand":"printf replaced"}"#,
            "{invalid", "null",
        ] {
            var request = BuildStartRequest(projectID: project.id)
            request.approvedExternalJSON = approved
            let task = TaskID.make()
            XCTAssertThrowsError(try worker.buildStart(request, taskID: task) { _, _, _ in XCTFail("rejected build must not emit execution events") }) {
                XCTAssertEqual(($0 as? ApelinError)?.code, .conflict)
                XCTAssertFalse(String(describing: $0).contains("old-secret"))
                XCTAssertFalse(String(describing: $0).contains("current-secret"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: project.root.appendingPathComponent("ran.txt").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: worker.store.workDirectory(projectID: project.id, buildID: task.rawValue).path))
        }
        var approved = BuildStartRequest(projectID: project.id)
        approved.approvedExternalJSON = "{\n  \"environment\": {\"TOKEN\": \"current-secret\"},\n  \"script\": \"apelin/build.sh\"\n}"
        let (_, events) = try runWorkerBuild(worker, approved)
        XCTAssertEqual(events.state, "succeeded")
        XCTAssertEqual(try String(contentsOf: project.root.appendingPathComponent("ran.txt"), encoding: .utf8), "ran")
        // The normal application path deliberately has no agent approval snapshot.
        XCTAssertEqual(try build(project.id).1.state, "succeeded")
    }

    func testFailedBuildSetupReleasesProjectLease() throws {
        let project = try workspace(script: "exit 0\n", external: nil)
        XCTAssertThrowsError(try worker.buildStart(BuildStartRequest(projectID: project.id), taskID: TaskID.make()) { _, _, _ in }) {
            XCTAssertEqual(($0 as? ApelinError)?.code, .badRequest)
        }
        try editManifest(at: project.root) { $0["external"] = ["script": "apelin/build.sh"] }
        XCTAssertEqual(try build(project.id).1.state, "succeeded")
    }

    func testUnchangedOldPackagesAreNotCollectedButChangedDigestIs() throws {
        let a = try package(.roothide), b = try package(.rootless)
        let project = try workspace(script: "exit 0\n", external: #"{"script":"apelin/build.sh","artifactDirectories":["out"]}"#)
        let out = project.root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let existing = out.appendingPathComponent("old.deb")
        try FileManager.default.copyItem(at: a, to: existing)
        let (_, first) = try build(project.id)
        XCTAssertEqual(first.state, "succeeded")
        XCTAssertEqual(first.last?["artifactIDs"], .array([]))
        try Data("cp \"$1\" out/old.deb\n".utf8).write(to: project.root.appendingPathComponent("apelin/build.sh"))
        try editManifest(at: project.root) { object in
            var declaration = try XCTUnwrap(object["external"] as? [String: Any])
            declaration["arguments"] = [b.path]
            object["external"] = declaration
        }
        let (_, second) = try build(project.id)
        XCTAssertEqual(second.state, "succeeded")
        let record = try ArtifactStore(store: worker.store).load(try second.artifact().artifactID)
        XCTAssertEqual(record.architecture, "iphoneos-arm64")
    }

    func testCanonicalTemporaryRootIsNotRewrittenToSystemAlias() throws {
        let directory = scratch.appendingPathComponent("canonical 输出")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let deb = try package(.roothide)
        try FileManager.default.copyItem(at: deb, to: directory.appendingPathComponent("sample.deb"))
        let discovered = try ExternalBuild.snapshot([directory], patterns: ["*.deb"], cancellation: BuildCancellation())
        XCTAssertEqual(discovered.count, 1)
        XCTAssertEqual(discovered[directory.appendingPathComponent("sample.deb").path], try CanonicalJSON.sha256Tag(Data(contentsOf: deb)))
        // Foundation may standardize /private/tmp to /tmp. This assertion exercises
        // the real canonical path while the existing link-escape tests stay strict.
        XCTAssertEqual(CanonicalPath.resolve(directory.path), directory.path)
    }

    func testDiscoveryRejectsSymbolicFilesAndRoots() throws {
        let a = try package(.roothide)
        for script in [
            "ln -s \"$1\" \"$APELIN_PACKAGE_DIR/link.deb\"\n",
            "mkdir -p real; cp \"$1\" real/a.deb; ln -s real out\n",
        ] {
            let project = try workspace(script: script, external: #"{"script":"apelin/build.sh","arguments":["\#(a.path)"],"artifactDirectories":["out"]}"#)
            let (_, events) = try build(project.id)
            XCTAssertEqual(events.state, "failed", "\(events.last as Any)")
            XCTAssertEqual(events.last?["category"]?.stringValue, "artifactDiscovery")
            XCTAssertEqual(events.payloads("artifactDiscovery").first?["status"]?.stringValue, "failed")
            XCTAssertTrue(events.payloads("artifact").isEmpty)
        }
    }

    func testDiscoveryCannotEscapeThroughMissingLeafUnderLink() throws {
        let directory = scratch.appendingPathComponent("discovery")
        let outside = scratch.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertThrowsError(try ExternalBuild.snapshot([directory.appendingPathComponent("link/missing")], patterns: ["*.deb"], cancellation: BuildCancellation()))
    }

    func testTimeoutAndCancellationHaveDifferentTerminalStates() throws {
        let project = try workspace(script: "sleep 30 & wait\n", external: #"{"script":"apelin/build.sh","timeoutSeconds":1}"#)
        let (task, timeout) = try build(project.id)
        XCTAssertEqual(timeout.state, "failed")
        XCTAssertEqual(timeout.last?["category"]?.stringValue, "timeout")
        XCTAssertEqual(try metadata("result.json", taskID: task, projectID: project.id)["category"] as? String, "timeout")
        let events = BuildEvents(), cancelled = TaskID.make()
        try worker.buildStart(BuildStartRequest(projectID: project.id), taskID: cancelled) { events.append($0, $1, $2) }
        worker.cancel(cancelled)
        XCTAssertEqual(events.finished.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(events.state, "cancelled")
    }

    func testRawLogIsCompleteWhileOutputAndLineBuffersAreBounded() throws {
        let cancellation = BuildCancellation()
        let invocation = ToolInvocation(executable: "/bin/sh", arguments: ["-c", "dd if=/dev/zero bs=65536 count=40 2>/dev/null; printf tail"], workingDirectory: scratch.path, environment: ["PATH": "/bin:/usr/bin"])
        var raw = Data(), largestLine = 0
        let result = try ToolRunner.run(invocation, cancellation: cancellation, onLine: { largestLine = max(largestLine, $0.utf8.count) }, onData: { raw.append($0) })
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(raw.count, 40 * 65536 + 4)
        XCTAssertLessThanOrEqual(result.output.utf8.count, ToolRunner.outputLimit)
        XCTAssertLessThanOrEqual(largestLine, ToolRunner.lineLimit)
        XCTAssertTrue(result.output.hasSuffix("tail"))

        let project = try workspace(script: "printf 'one\\n'; printf two >&2; printf '\\377'\n")
        let (task, events) = try build(project.id)
        XCTAssertEqual(events.state, "succeeded")
        let work = worker.store.workDirectory(projectID: project.id, buildID: task.rawValue)
        XCTAssertEqual(try Data(contentsOf: work.appendingPathComponent("build.log")), Data([111, 110, 101, 10, 116, 119, 111, 255]))
    }

    func testMissingExecutableIsStructuredAndDoesNotLeakEnvironment() throws {
        let project = try workspace(script: "", external: #"{"executable":"not-an-apelin-tool","inheritEnvironment":false,"environment":{"PATH":"/definitely/missing","TOKEN":"secret-value"}}"#)
        let (task, events) = try build(project.id)
        XCTAssertEqual(events.state, "failed")
        XCTAssertEqual(events.last?["category"]?.stringValue, "launch")
        XCTAssertFalse(String(describing: events.last).contains("secret-value"))
        XCTAssertTrue(events.last?["message"]?.stringValue?.contains("not-an-apelin-tool") == true)
        let result = try metadata("result.json", taskID: task, projectID: project.id)
        XCTAssertEqual(result["errno"] as? Int, Int(ENOENT))
        XCTAssertEqual(result["workingDirectory"] as? String, ".")
        XCTAssertEqual(result["inheritEnvironment"] as? Bool, false)
        XCTAssertEqual(result["terminationReason"] as? String, "error")
        XCTAssertNotNil(result["startTime"])
        XCTAssertNotNil(result["finishTime"])
        XCTAssertFalse(String(describing: result).contains("secret-value"))
    }

    func testEnvironmentInheritanceIsOptionalAndManagedPreparationIsOptIn() throws {
        let project = try workspace(script: "exit 0\n")
        var inputs = ExternalBuild.Inputs(buildID: UUID().uuidString, projectID: project.id, projectRoot: project.root, declaration: ExternalBuildDeclaration(script: "apelin/build.sh"), configuration: .debug, bootstrap: .roothide, workDirectory: scratch.appendingPathComponent("env-work"), installRoot: "/", home: scratch.path)
        let packages = scratch.appendingPathComponent("packages"), temporary = scratch.appendingPathComponent("temporary")
        func environment() -> [String: String] {
            ExternalBuild.environment(inputs, projectRoot: project.root.path, packages: packages, temporary: temporary)
        }
        if let inheritedPATH = ProcessInfo.processInfo.environment["PATH"] { XCTAssertEqual(environment()["PATH"], inheritedPATH) }
        inputs.declaration.inheritEnvironment = false
        let isolated = environment()
        XCTAssertNil(isolated["SDKROOT"])
        XCTAssertNil(isolated["APELIN_TOOLCHAIN_BIN"])
        XCTAssertEqual(isolated["APELIN_BUILD_ID"], inputs.buildID)
        XCTAssertEqual(isolated["APELIN_CONFIGURATION"], "debug")
        inputs.configuration = .release
        XCTAssertEqual(environment()["APELIN_CONFIGURATION"], "release")
        inputs.configuration = .debug
        inputs.declaration.useManagedEnvironment = true
        // This fixture has no registry. Opt-in preparation is optional, never a registry requirement.
        XCTAssertNotNil(environment()["PATH"])
        let prepared = ExternalBuild.preparedEnvironment(inputs, projectRoot: project.root.path, packages: packages, temporary: temporary)
        XCTAssertEqual(prepared.metadata["requested"] as? Bool, true)
        XCTAssertNil(prepared.metadata["toolchain"])
        XCTAssertNil(prepared.metadata["sdk"])
        inputs.declaration.environment = ["PATH": "/custom/bin", "SDKROOT": "configured-sdk"]
        XCTAssertEqual(environment()["PATH"], "/custom/bin")
        XCTAssertEqual(environment()["SDKROOT"], "configured-sdk")
    }

    func testLegacyBuildIDAndLifecycleMetadataDoNotRequireBinaryMarker() throws {
        let project = try workspace(script: "set -eu\n: \"${APELIN_BUILD_ID:?}\"\nprintf '%s' \"$APELIN_BUILD_ID\" > identity.txt\n", external: #"{"script":"apelin/build.sh","inheritEnvironment":false,"useManagedEnvironment":true}"#)
        let (task, events) = try build(project.id)
        XCTAssertEqual(events.state, "succeeded")
        XCTAssertEqual(try String(contentsOf: project.root.appendingPathComponent("identity.txt"), encoding: .utf8), task.rawValue)
        let command = try metadata("command.json", taskID: task, projectID: project.id)
        let managed = try XCTUnwrap(command["managedEnvironment"] as? [String: Any])
        XCTAssertEqual(managed["requested"] as? Bool, true)
        XCTAssertNil(managed["toolchain"])
        XCTAssertNil(managed["sdk"])
        let result = try metadata("result.json", taskID: task, projectID: project.id)
        XCTAssertEqual(result["terminationReason"] as? String, "exit")
        XCTAssertEqual(result["exitStatus"] as? Int, 0)
        let formatter = ISO8601DateFormatter()
        let started = try XCTUnwrap((command["startTime"] as? String).flatMap { formatter.date(from: $0) })
        let finished = try XCTUnwrap((result["finishTime"] as? String).flatMap { formatter.date(from: $0) })
        XCTAssertGreaterThanOrEqual(finished, started)
    }

    func testSpawnFailureRetainsErrnoWithoutEchoingArgv() throws {
        let project = try workspace(script: "", external: #"{"executable":"./invalid","arguments":["secret-argument"],"inheritEnvironment":false}"#)
        let invalid = project.root.appendingPathComponent("invalid")
        try Data("not an executable image\n".utf8).write(to: invalid)
        XCTAssertEqual(chmod(invalid.path, 0o755), 0)
        let (task, events) = try build(project.id)
        XCTAssertEqual(events.state, "failed")
        XCTAssertEqual(events.last?["category"]?.stringValue, "launch")
        let result = try metadata("result.json", taskID: task, projectID: project.id)
        XCTAssertEqual(result["operation"] as? String, "posix_spawn")
        XCTAssertNotNil(result["errno"])
        XCTAssertNotNil(result["systemReason"])
        XCTAssertFalse(String(describing: result).contains("secret-argument"))
        XCTAssertFalse(events.logLines.joined().contains("secret-argument"))
    }

    func testFinishedTimeoutDoesNotCancelTheNextToolAndLogFailureReapsGroup() throws {
        let cancellation = BuildCancellation()
        let quick = ToolInvocation(executable: "/bin/sh", arguments: ["-c", "printf ready"], workingDirectory: scratch.path, environment: ["PATH": "/bin:/usr/bin"])
        let first = try cancellation.withTimeout(0.1, failure: ExternalBuild.Failure(category: "timeout", description: "late timer")) {
            try ToolRunner.run(quick, cancellation: cancellation)
        }
        XCTAssertEqual(first.status, 0)
        var next = quick
        next.arguments = ["-c", "sleep 0.3; printf next"]
        XCTAssertEqual(try ToolRunner.run(next, cancellation: cancellation).output, "next")
        enum WriteFailure: Error { case full }
        next.arguments = ["-c", "printf data; sleep 30 & wait"]
        let started = Date()
        XCTAssertThrowsError(try ToolRunner.run(next, cancellation: BuildCancellation(), onData: { _ in throw WriteFailure.full })) {
            XCTAssertTrue($0 is WriteFailure)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testExistingWorkDirectoryIsNotDeletedOrFollowed() throws {
        let project = try workspace(script: "exit 0\n")
        let outside = scratch.appendingPathComponent("preserved")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let sentinel = outside.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        let work = scratch.appendingPathComponent("linked-work")
        try FileManager.default.createSymbolicLink(at: work, withDestinationURL: outside)
        let inputs = ExternalBuild.Inputs(buildID: UUID().uuidString, projectID: project.id, projectRoot: project.root, declaration: ExternalBuildDeclaration(script: "apelin/build.sh"), configuration: .debug, bootstrap: .roothide, workDirectory: work, installRoot: "/", home: scratch.path)
        XCTAssertThrowsError(try ExternalBuild.run(inputs: inputs, store: worker.store, reporter: Collector(), cancellation: BuildCancellation()))
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "keep")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["sentinel"])
    }

    func testTheTimeoutStopsTheScript() throws {
        let project = try workspace(script: "sleep 30\n")
        let inputs = ExternalBuild.Inputs(buildID: TaskID.make().rawValue, projectID: project.id, projectRoot: project.root, declaration: ExternalBuildDeclaration(script: "apelin/build.sh"), configuration: .debug, bootstrap: .roothide, workDirectory: scratch.appendingPathComponent("timeout-work"), installRoot: "/", home: scratch.appendingPathComponent("home").path, timeout: 1)
        let started = Date()
        XCTAssertThrowsError(try ExternalBuild.run(inputs: inputs, store: worker.store, reporter: Collector(), cancellation: BuildCancellation())) {
            XCTAssertEqual(($0 as? ExternalBuild.Failure)?.category, "timeout")
            XCTAssertFalse($0 is BuildCancelled)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }
}
