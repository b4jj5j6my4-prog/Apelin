import ApelinCore
@testable import ApelinProject
import Foundation
import XCTest

final class ExternalBuildDeclarationTests: XCTestCase {
    private func read(_ external: [String: Any], in root: URL) throws -> ExternalBuildDeclaration {
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "kind": "workspace", "external": external])
        // Evaluate parsing before XCTUnwrap: a rejected input is expected by reject().
        // XCTUnwrap's throwing autoclosure otherwise records a failure even when
        // the outer XCTAssertThrowsError correctly catches the parser error.
        let declaration = try ExternalBuildDeclaration.read(StrictJSON.parse(data), root: root)
        return try XCTUnwrap(declaration)
    }

    private func reject(_ external: [String: Any], field: String, in root: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try read(external, in: root), file: file, line: line) { error in
            XCTAssertTrue(String(describing: error).contains(field), "\(error)", file: file, line: line)
        }
    }

    private func script(in root: URL, path: String = ".构建 目录/build script.sh") throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("exit 0\n".utf8).write(to: url)
    }

    func testLegacyAPIAndDefaults() throws {
        try withScratch { root in
            try script(in: root)
            let path = ".构建 目录/build script.sh"
            let declaration = try read(["script": path, "interpreter": "bash", "arguments": ["--fast", "中文 空格", ""]], in: root)
            XCTAssertEqual(declaration, ExternalBuildDeclaration(script: path, interpreter: .bash, arguments: ["--fast", "中文 空格", ""]))
            let legacyInitializer: (String, ProjectDocument.ScriptInterpreter, [String]) -> ExternalBuildDeclaration = ExternalBuildDeclaration.init(script:interpreter:arguments:)
            XCTAssertEqual(legacyInitializer(path, .bash, ["--fast", "中文 空格", ""]), declaration)
            XCTAssertEqual(declaration.script, path)
            XCTAssertEqual(declaration.interpreter, .bash)
            let minimal = try read(["script": path], in: root)
            XCTAssertEqual(minimal.interpreter, .sh)
            XCTAssertEqual(minimal.arguments, [])
            XCTAssertNil(minimal.executable)
            XCTAssertNil(minimal.shellCommand)
            XCTAssertNil(minimal.name)
            XCTAssertEqual(minimal.shell, "sh")
            XCTAssertEqual(minimal.workingDirectory, ".")
            XCTAssertEqual(minimal.environment, [:])
            XCTAssertTrue(minimal.inheritEnvironment)
            XCTAssertFalse(minimal.useManagedEnvironment)
            XCTAssertNil(minimal.timeoutSeconds)
            XCTAssertEqual(minimal.artifactDirectories, [])
            XCTAssertEqual(minimal.artifactPatterns, ["*.deb"])
            let command = try declaration.commandLine(in: root)
            XCTAssertEqual(command.executable, "bash")
            XCTAssertEqual(command.arguments, [root.appendingPathComponent(path).path, "--fast", "中文 空格", ""])
            XCTAssertEqual(try minimal.resolvedWorkingDirectory(in: root).path, root.path)
            for interpreter in ["sh", "bash", "zsh", "python3", "perl"] {
                XCTAssertEqual(try read(["script": path, "interpreter": interpreter], in: root).interpreter.rawValue, interpreter)
            }
            let manifest = try StrictJSON.parse(Data(#"{"schemaVersion":1,"kind":"workspace"}"#.utf8))
            XCTAssertNil(try ExternalBuildDeclaration.read(manifest, root: root))
        }
    }

    func testDirectModePreservesArgvAndAllowsUnavailableExecutables() throws {
        try withScratch { root in
            let arguments = ["a b", "中文", "$(touch nope); echo no", "", "'quoted'"]
            for executable in ["make", "工具 名", "./.工具 目录/未生成", "/unavailable/tool name"] {
                let declaration = try read(["executable": executable, "arguments": arguments], in: root)
                XCTAssertEqual(declaration.script, "")
                XCTAssertEqual(declaration.executable, executable)
                let command = try declaration.commandLine(in: root)
                XCTAssertEqual(command.arguments, arguments)
                let expected = executable.hasPrefix("./") ? root.appendingPathComponent(".工具 目录/未生成").path : executable
                XCTAssertEqual(command.executable, expected)
            }
        }
    }

    func testShellModeUsesChosenExecutableAndOneCommandArgument() throws {
        try withScratch { root in
            let text = "printf '%s\\n' '中文 空格'\nmake && echo \"$HOME\""
            let declaration = try read(["shellCommand": text], in: root)
            XCTAssertEqual(declaration.shell, "sh")
            XCTAssertEqual(try declaration.commandLine(in: root).executable, "sh")
            XCTAssertEqual(try declaration.commandLine(in: root).arguments, ["-c", text])
            for shell in ["fish", "/unavailable/custom shell", "./.工具/shell name"] {
                let chosen = try read(["shellCommand": text, "shell": shell], in: root)
                XCTAssertEqual(chosen.shell, shell)
                let expected = shell.hasPrefix("./") ? root.appendingPathComponent(".工具/shell name").path : shell
                XCTAssertEqual(try chosen.commandLine(in: root).executable, expected)
                XCTAssertEqual(try chosen.commandLine(in: root).arguments, ["-c", text])
            }
        }
    }

    func testProfileEnvironmentAndArtifactOptions() throws {
        try withScratch { root in
            let declaration = try read([
                "executable": "make", "name": "发布 构建", "workingDirectory": ".工作 目录",
                "environment": ["THEOS": "工具 路径", "EMPTY": "", "LINES": "a\nb=c"],
                "inheritEnvironment": false, "useManagedEnvironment": true, "timeoutSeconds": 3600,
                "artifactDirectories": [".输出/debs", "包 目录", ".输出/debs"], "artifactPatterns": ["*.deb", "包 *.deb"],
            ], in: root)
            XCTAssertEqual(declaration.name, "发布 构建")
            XCTAssertEqual(declaration.environment, ["THEOS": "工具 路径", "EMPTY": "", "LINES": "a\nb=c"])
            XCTAssertFalse(declaration.inheritEnvironment)
            XCTAssertTrue(declaration.useManagedEnvironment)
            XCTAssertEqual(declaration.timeoutSeconds, 3600)
            XCTAssertEqual(declaration.artifactPatterns, ["*.deb", "包 *.deb"])
            XCTAssertEqual(try declaration.resolvedWorkingDirectory(in: root).path, root.appendingPathComponent(".工作 目录").path)
            // Trusted pipeline output is not constrained to the project. Do not create it.
            let packages = root.deletingLastPathComponent().appendingPathComponent("pipeline-\(UUID().uuidString)")
            XCTAssertEqual(try declaration.resolvedArtifactDirectories(in: root, packageDirectory: packages).map(\.path), [
                packages.path, root.appendingPathComponent(".输出/debs").path, root.appendingPathComponent("包 目录").path,
            ])
            let defaults = try read(["executable": "make"], in: root)
            XCTAssertEqual(try defaults.resolvedArtifactDirectories(in: root, packageDirectory: packages), [packages])
            XCTAssertNoThrow(try read(["executable": "make", "workingDirectory": "./.hidden"], in: root))
            XCTAssertNoThrow(try read(["executable": "make", "artifactDirectories": [".", "./.hidden"]], in: root))
        }
    }

    func testStrictModeExclusivityAndUnknownMembers() throws {
        try withScratch { root in
            try script(in: root, path: "build.sh")
            let modes: [(String, Any)] = [("script", "build.sh"), ("executable", "make"), ("shellCommand", "make")]
            for left in modes.indices {
                for right in modes.indices where left < right {
                    reject([modes[left].0: modes[left].1, modes[right].0: modes[right].1], field: "/external", in: root)
                }
            }
            reject(["script": "build.sh", "executable": "make", "shellCommand": "make"], field: "/external", in: root)
            reject([:], field: "/external/script", in: root)
            for mode in modes {
                reject([mode.0: NSNull()], field: "/external/\(mode.0)", in: root)
                reject([mode.0: 42], field: "/external/\(mode.0)", in: root)
                reject([mode.0: ""], field: "/external/\(mode.0)", in: root)
                reject([mode.0: mode.1, "unknownOption": true], field: "/external/unknownOption", in: root)
                if mode.0 != "script" {
                    reject([mode.0: mode.1, "interpreter": "sh"], field: "/external/interpreter", in: root)
                }
                if mode.0 != "shellCommand" {
                    reject([mode.0: mode.1, "shell": "sh"], field: "/external/shell", in: root)
                }
            }
            reject(["shellCommand": "make", "arguments": []], field: "/external/arguments", in: root)
            reject(["script": "build.sh", "interpreter": "ruby"], field: "/external/interpreter", in: root)
            for external in ["null", "[]", "true", "42", #""build.sh""#] {
                let manifest = try StrictJSON.parse(Data("{\"external\":\(external)}".utf8))
                XCTAssertThrowsError(try ExternalBuildDeclaration.read(manifest, root: root))
            }
            XCTAssertThrowsError(try StrictJSON.parse(Data(#"{"external":{"executable":"make","executable":"other"}}"#.utf8)))
            // No new top-level/schema policy: this reader only owns /external.
            XCTAssertNotNil(try ExternalBuildDeclaration.read(StrictJSON.parse(Data(#"{"future":true,"external":{"executable":"make"}}"#.utf8)), root: root))
        }
    }

    func testWrongTypesAndEnvironmentValidation() throws {
        try withScratch { root in
            let bad: [(String, Any)] = [
                ("arguments", "x"), ("arguments", [1]), ("shell", 1), ("name", true),
                ("workingDirectory", 1), ("environment", []), ("environment", ["K": 1]),
                ("inheritEnvironment", 1), ("inheritEnvironment", "true"), ("useManagedEnvironment", NSNull()),
                ("timeoutSeconds", "60"), ("timeoutSeconds", true), ("timeoutSeconds", NSNull()),
                ("artifactDirectories", "."), ("artifactDirectories", [false]), ("artifactPatterns", "*.deb"), ("artifactPatterns", [1]),
                ("environment", ["": "x"]), ("environment", ["A=B": "x"]), ("environment", ["A\0B": "x"]), ("environment", ["A": "x\0y"]),
                ("name", " \n "), ("name", "a\nb"), ("name", "a\rb"), ("name", "a\0b"),
            ]
            for (key, value) in bad { reject(["executable": "make", key: value], field: "/external/\(key)", in: root) }
            for shell in [1, NSNull()] as [Any] {
                reject(["shellCommand": "true", "shell": shell], field: "/external/shell", in: root)
            }
            let equivalentKeys = try StrictJSON.parse(Data(#"{"external":{"executable":"make","environment":{"\u00e9":"a","e\u0301":"b"}}}"#.utf8))
            XCTAssertThrowsError(try ExternalBuildDeclaration.read(equivalentKeys, root: root))
            let minimumTimeout = try StrictJSON.parse(Data(#"{"external":{"executable":"make","timeoutSeconds":1}}"#.utf8))
            XCTAssertEqual(try ExternalBuildDeclaration.read(minimumTimeout, root: root)?.timeoutSeconds, 1)
            XCTAssertThrowsError(try StrictJSON.parse(Data(#"{"external":{"executable":"make","timeoutSeconds":1.5}}"#.utf8)))
        }
    }

    func testReasonableLimitsAndBoundaryValues() throws {
        try withScratch { root in
            let good: [(String, Any)] = [
                ("arguments", Array(repeating: String(repeating: "a", count: 1024), count: 32)),
                ("environment", Dictionary(uniqueKeysWithValues: (0 ..< 128).map { ("K\($0)", "v") })),
                ("environment", [String(repeating: "K", count: 256): String(repeating: "v", count: 8192)]),
                ("name", String(repeating: "n", count: 256)), ("timeoutSeconds", 86400),
                ("artifactDirectories", Array(repeating: ".", count: 32)),
                ("artifactPatterns", Array(repeating: String(repeating: "p", count: 256), count: 32)),
            ]
            for (key, value) in good { XCTAssertNoThrow(try read(["executable": "make", key: value], in: root), key) }
            let bad: [(String, Any)] = [
                ("arguments", Array(repeating: "x", count: 33)), ("arguments", [String(repeating: "中", count: 342)]),
                ("arguments", ["a\0b"]), ("arguments", ["a\nb"]),
                ("environment", Dictionary(uniqueKeysWithValues: (0 ..< 129).map { ("K\($0)", "v") })),
                ("environment", [String(repeating: "K", count: 257): "v"]), ("environment", ["K": String(repeating: "v", count: 8193)]),
                ("environment", Dictionary(uniqueKeysWithValues: (0 ..< 8).map { ("K\($0)", String(repeating: "v", count: 8192)) })),
                ("name", String(repeating: "中", count: 86)), ("timeoutSeconds", 0), ("timeoutSeconds", -1), ("timeoutSeconds", 86401),
                ("artifactDirectories", Array(repeating: ".", count: 33)), ("artifactPatterns", Array(repeating: "*.deb", count: 33)),
                ("artifactPatterns", []), ("artifactPatterns", [String(repeating: "p", count: 257)]),
                ("workingDirectory", String(repeating: "p", count: 4097)),
            ]
            for (key, value) in bad { reject(["executable": "make", key: value], field: "/external/\(key)", in: root) }
            XCTAssertNoThrow(try read(["shellCommand": String(repeating: "x", count: 32768)], in: root))
            for command in [" \n", "a\0b", String(repeating: "x", count: 32769)] {
                reject(["shellCommand": command], field: "/external/shellCommand", in: root)
            }
            reject(["executable": String(repeating: "x", count: 4097)], field: "/external/executable", in: root)
        }
    }

    func testUnsafePathsAndLegacyFileChecks() throws {
        try withScratch { root in
            for path in ["..", "../outside", "sub/../outside", "sub/../../outside", "bad\0path"] {
                reject(["executable": path], field: "/external/executable", in: root)
                reject(["shellCommand": "true", "shell": path], field: "/external/shell", in: root)
            }
            for path in ["", "..", "../outside", "sub/../outside", "/absolute", "bad\0path", "a//b"] {
                reject(["script": path], field: "/external/script", in: root)
                reject(["executable": "make", "workingDirectory": path], field: "/external/workingDirectory", in: root)
                reject(["executable": "make", "artifactDirectories": [path]], field: "/external/artifactDirectories/0", in: root)
            }
            for pattern in ["", ".", "..", "../*.deb", "sub/*.deb", "sub\\*.deb", "bad\0glob"] {
                reject(["executable": "make", "artifactPatterns": [pattern]], field: "/external/artifactPatterns/0", in: root)
            }
            reject(["script": "missing.sh"], field: "/external/script", in: root)
            reject(["script": "."], field: "/external/script", in: root)
            try script(in: root, path: "file.sh")
            reject(["executable": "make", "workingDirectory": "file.sh"], field: "/external/workingDirectory", in: root)
            reject(["executable": "make", "artifactDirectories": ["file.sh/child"]], field: "/external/artifactDirectories/0", in: root)
        }
    }

    func testSymlinkContainmentAndRevalidation() throws {
        try withScratch { scratch in
            let root = scratch.appendingPathComponent("project"), outside = scratch.appendingPathComponent("project-sibling")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try script(in: root, path: ".inside/build.sh")
            try script(in: outside, path: "build.sh")
            let link = root.appendingPathComponent("linked")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent(".inside"))
            let internalLink = try read(["script": "linked/build.sh", "workingDirectory": "linked", "artifactDirectories": ["linked/new packages"]], in: root)
            XCTAssertEqual(try internalLink.resolvedWorkingDirectory(in: root).path, root.appendingPathComponent(".inside").path)
            XCTAssertEqual(try internalLink.commandLine(in: root).arguments, [root.appendingPathComponent(".inside/build.sh").path])
            let direct = try read(["executable": "./linked/not-yet-built"], in: root)
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertThrowsError(try internalLink.commandLine(in: root))
            XCTAssertThrowsError(try internalLink.resolvedWorkingDirectory(in: root))
            XCTAssertThrowsError(try internalLink.resolvedArtifactDirectories(in: root, packageDirectory: scratch))
            XCTAssertThrowsError(try direct.commandLine(in: root))
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("dangling"), withDestinationURL: outside.appendingPathComponent("missing"))
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("loop").path, withDestinationPath: "loop")
            for prefix in ["linked", "dangling", "loop"] {
                reject(["script": "\(prefix)/build.sh"], field: "/external/script", in: root)
                reject(["executable": "./\(prefix)/missing"], field: "/external/executable", in: root)
                reject(["shellCommand": "true", "shell": "./\(prefix)/missing"], field: "/external/shell", in: root)
                reject(["executable": "make", "workingDirectory": prefix], field: "/external/workingDirectory", in: root)
                reject(["executable": "make", "artifactDirectories": ["\(prefix)/new"]], field: "/external/artifactDirectories/0", in: root)
            }
        }
    }

    func testExplicitBuildSystemOverridesLegacyWorkspaceKind() throws {
        for (text, expected) in [
            (#"{"kind":"workspace"}"#, true),
            (#"{"kind":"workspace","buildSystem":"external"}"#, true),
            (#"{"kind":"workspace","buildSystem":"internal"}"#, false),
            (#"{"kind":"app","buildSystem":"external"}"#, true),
            (#"{"kind":"tweak","buildSystem":"external"}"#, true),
            (#"{"kind":"app","buildSystem":"internal"}"#, false),
            (#"{"kind":"tweak"}"#, false),
        ] {
            XCTAssertEqual(Workspace.isWorkspace(try StrictJSON.parse(Data(text.utf8))), expected, text)
        }
        try withStore { _, _, store in
            let workspace = try store.createEmpty(name: "No internal description")
            let root = URL(fileURLWithPath: workspace.path)
            let manifest = root.appendingPathComponent(ProjectStore.projectFileName)
            var object = try XCTUnwrap(StrictJSON.parse(contentsOf: manifest).objectValue)
            object["buildSystem"] = .string("internal")
            try ProjectManifestFormat.data(.object(object)).write(to: manifest)
            XCTAssertNil(Workspace.manifest(at: root))
            let problems = ProjectValidation.errors(.object(object))
            XCTAssertFalse(problems.isEmpty)
            XCTAssertTrue(problems.contains { $0.contains("products") })
            XCTAssertTrue(problems.contains { $0.contains("package") })
            XCTAssertThrowsError(try store.locate(workspace.projectID))
        }
    }

    func testInternalExternalMigrationRoundTripPreservesDescriptionsAndProfiles() throws {
        let catalog = ExtensionCatalog(directory: Repository.extensions)
        for template in ["wiki.qaq.apelin.dev.app/uikit-objc", "wiki.qaq.apelin.dev.tweak/objc-hook"] {
            try withStore { _, _, store in
                let created = try store.create(templateID: template, name: "Round trip", values: [:], catalog: catalog, registry: sampleRegistry())
                let manifest = created.root.appendingPathComponent(ProjectStore.projectFileName)
                let initial = try store.locate(created.projectID)
                var object = try XCTUnwrap(initial.document.objectValue)
                let profile = try StrictJSON.parse(Data(#"{"executable":"make","arguments":["中文 target"],"name":"发布","workingDirectory":".cache/build","environment":{"CUSTOM":"keep"},"inheritEnvironment":false,"useManagedEnvironment":true,"timeoutSeconds":30,"artifactDirectories":[".out/debs"],"artifactPatterns":["*.deb"]}"#.utf8))
                object["external"] = profile
                for mode in ["external", "internal", "external", "internal"] {
                    object["buildSystem"] = .string(mode)
                    let document = JSONDocument.object(object)
                    let data = ProjectManifestFormat.data(document)
                    try data.write(to: manifest)
                    let loaded = try ProjectValidation.load(data)
                    XCTAssertEqual(loaded.document, document)
                    XCTAssertEqual(loaded.project, initial.project)
                    XCTAssertEqual(try ProjectDocument(document: document), initial.project)
                    XCTAssertEqual(ProjectValidation.errors(document), [])
                    XCTAssertEqual(try store.locate(created.projectID).project, initial.project)
                    XCTAssertEqual(try store.locate(created.projectID).document, document)
                    XCTAssertEqual(Workspace.isWorkspace(document), mode == "external")
                    XCTAssertEqual(Workspace.manifest(at: created.root) != nil, mode == "external")
                    // The read/validation projection never rewrites the stored JSON.
                    XCTAssertEqual(try Data(contentsOf: manifest), data)
                    XCTAssertEqual(loaded.document["external"], profile)
                    for key in ["products", "build", "package", "configurations", "architectures", "environment", "template", "kind"] {
                        XCTAssertEqual(loaded.document[key], initial.document[key], key)
                    }
                    XCTAssertNotNil(try ExternalBuildDeclaration.read(document, root: created.root))
                }
                // A dormant legacy profile may reference a removed script without preventing
                // an internal build from decoding its unrelated products/settings.
                object["external"] = .object(JSONObject([("script", .string("missing-old-script.sh"))]))
                object["buildSystem"] = .string("internal")
                XCTAssertNoThrow(try ProjectValidation.load(ProjectManifestFormat.data(.object(object))))
                // The old script-mode editing/launch availability contract remains unchanged.
                XCTAssertThrowsError(try ExternalBuildDeclaration.read(.object(object), root: created.root))
            }
        }
    }

    func testInternalProjectionKeepsStrictUnknownAndSchemaRules() throws {
        try withStore { _, _, store in
            let created = try store.create(templateID: "wiki.qaq.apelin.dev.tweak/objc-hook", name: "Strict projection", values: [:], catalog: ExtensionCatalog(directory: Repository.extensions), registry: sampleRegistry())
            let original = try XCTUnwrap(store.locate(created.projectID).document.objectValue)
            for mode in [JSONDocument.string("other"), .bool(true), .null, .integer(1)] {
                var object = original
                object["buildSystem"] = mode
                XCTAssertTrue(ProjectValidation.errors(.object(object)).contains { $0.contains("/buildSystem") })
                XCTAssertThrowsError(try ProjectDocument(document: .object(object)))
            }
            var object = original
            object["buildSystem"] = .string("internal")
            object["external"] = .object(JSONObject([("executable", .string("make")), ("typo", .bool(true))]))
            XCTAssertTrue(ProjectValidation.errors(.object(object)).contains { $0.contains("/external/typo") })
            object["external"] = .null
            XCTAssertTrue(ProjectValidation.errors(.object(object)).contains { $0.contains("/external") })
            object["external"] = .object(JSONObject([("executable", .string("make"))]))
            object["unexpected"] = .bool(true)
            XCTAssertFalse(ProjectValidation.errors(.object(object)).isEmpty)
            object["unexpected"] = nil
            var package = try XCTUnwrap(object["package"]?.objectValue)
            package["unexpected"] = .bool(true)
            object["package"] = .object(package)
            XCTAssertTrue(ProjectValidation.errors(.object(object)).contains { $0.contains("package") })
            object["package"] = original["package"]
            object["products"] = nil
            XCTAssertTrue(ProjectValidation.errors(.object(object)).contains { $0.contains("products") })
        }
    }

    func testProgrammaticDeclarationsCannotBypassHelperValidation() throws {
        try withScratch { root in
            var declaration = try read(["executable": "make"], in: root)
            declaration.shellCommand = "make"
            XCTAssertThrowsError(try declaration.commandLine(in: root))
            declaration.shellCommand = nil
            declaration.environment["BAD=KEY"] = "x"
            XCTAssertThrowsError(try declaration.resolvedWorkingDirectory(in: root))
            declaration.environment = [:]
            for timeout in [TimeInterval.nan, .infinity, -.infinity, 0, 86401] {
                declaration.timeoutSeconds = timeout
                XCTAssertThrowsError(try declaration.validate(in: root))
            }
            for timeout in [0.1, 1.5] {
                declaration.timeoutSeconds = timeout
                XCTAssertNoThrow(try declaration.validate(in: root))
            }
            declaration.timeoutSeconds = nil
            declaration.artifactDirectories = ["../outside"]
            XCTAssertThrowsError(try declaration.resolvedArtifactDirectories(in: root, packageDirectory: root))
        }
    }
}
