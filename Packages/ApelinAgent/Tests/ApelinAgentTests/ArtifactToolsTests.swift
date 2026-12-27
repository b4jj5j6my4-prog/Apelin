@testable import ApelinAgentWorker
import ApelinCore
import ApelinProtocol
import CryptoKit
import Foundation
import KWWKAI
import Testing

@Suite("Artifact tools and exact-byte installation")
struct ArtifactToolsTests {
    private static func artifact(id: String = "import-1", digest: String = "sha256:abc", projectID: String? = nil, source: String = "manualImport", buildID: String? = nil, available: Bool = true) -> PackageArtifact {
        PackageArtifact(artifactID: id, digest: digest, byteCount: 42, filename: "demo.deb", packageID: "com.example.demo", version: "1.0", architecture: "iphoneos-arm64e", sourceCategory: source, buildID: buildID, projectID: projectID, path: "/snapshot/demo.deb", fields: ["Description": "Demo"], maintainerScripts: ["postinst"], packageFiles: ["usr/bin/demo"], available: available)
    }

    @Test
    func `import sends current project relative path without build and preserves artifact metadata`() async throws {
        let h = try ToolHarness()
        defer { h.remove() }
        try h.home.write("output/demo.deb", "package fixture")
        let artifact = Self.artifact(projectID: h.home.project.id)
        h.fake.on(.artifactImport, reply: artifact)
        let result = try await h.json(.artifactImport, ["path": "output/demo.deb"])
        let request = try #require(h.fake.requests(ArtifactImportRequest.self).last)
        #expect(request.path == "output/demo.deb" && request.projectID == h.home.project.id)
        #expect(result["artifactID"] as? String == artifact.artifactID)
        #expect(result["digest"] as? String == artifact.digest)
        #expect(result["buildID"] == nil && result["sourceCategory"] as? String == "manualImport")
        #expect(h.fake.requests(BuildStartRequest.self).isEmpty && h.fake.requests(InstallPackageRequest.self).isEmpty)
        #expect(h.asked.isEmpty)
    }

    @Test
    func `import rejects absolute traversal escaping links missing files and directories before RPC`() async throws {
        let h = try ToolHarness()
        defer { h.remove() }
        try h.home.write("ok.deb", "package fixture")
        let outside = h.home.home.appendingPathComponent("outside.deb")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: h.home.projectURL.appendingPathComponent("escape.deb"), withDestinationURL: outside)
        for path in ["/tmp/demo.deb", "../outside.deb", "a/../ok.deb", "a//x.deb", "escape.deb", "missing.deb", ".", "bad\u{0}.deb"] {
            await #expect(throws: (any Error).self) { _ = try await h.run(.artifactImport, ["path": .string(path)]) }
        }
        #expect(h.fake.requests(ArtifactImportRequest.self).isEmpty)
        #expect(h.fake.requests(BuildStartRequest.self).isEmpty)
    }

    @Test
    func `list is global by default can filter another project and inspect preserves provenance`() async throws {
        let h = try ToolHarness()
        defer { h.remove() }
        let other = try h.home.addProject(name: "Other", id: "p-other")
        let artifact = Self.artifact(projectID: other.id, source: "externalBuild", buildID: "historical-build")
        h.fake.on(.artifactList, reply: ArtifactListResponse(artifacts: [artifact]))
        h.fake.on(.artifactInspect, reply: artifact)
        #expect(try await h.text(.artifactList).contains("historical-build"))
        #expect(h.fake.requests(ArtifactListRequest.self).last?.projectID == nil)
        _ = try await h.run(.artifactList, ["project": "Other"])
        #expect(h.fake.requests(ArtifactListRequest.self).last?.projectID == other.id)
        let inspected = try await h.json(.artifactInspect, ["artifact_id": "import-1"])
        #expect(inspected["projectID"] as? String == other.id && inspected["buildID"] as? String == "historical-build")
        #expect(h.fake.requests(ArtifactInspectRequest.self).last?.artifactID == "import-1" && h.asked.isEmpty)
    }

    @Test
    func `all provenance and modes require exact artifact approval every time without a current build`() async throws {
        for mode in [ApprovalMode.confirm, .relaxed, .full] {
            let h = try ToolHarness(mode: mode, decision: .approve(.session))
            defer { h.remove() }
            try h.home.write("apelin-project.json", #"{"kind":"workspace"}"#)
            let artifacts = [
                Self.artifact(),
                Self.artifact(projectID: "other-project", source: "externalBuild", buildID: "other-build"),
                Self.artifact(projectID: h.home.project.id, source: "externalBuild", buildID: "historical-build"),
            ]
            for artifact in artifacts {
                h.fake.on(.artifactInspect, reply: artifact)
                let args: KWWKAI.JSONValue = ["artifact_id": .string(artifact.artifactID), "artifact_digest": .string(artifact.digest)]
                for _ in 0 ..< 2 {
                    let before = h.asked.count
                    _ = try await h.run(.packageInstall, args)
                    let request = try #require(h.asked.last)
                    #expect(h.asked.count == before + 1 && !request.allowsSessionScope)
                    #expect(request.detail == .artifactInstall(artifactID: artifact.artifactID, digest: artifact.digest))
                }
            }
            #expect(h.fake.requests(BuildStartRequest.self).isEmpty)
            #expect(h.fake.requests(InstallPackageRequest.self).count == 6)
        }
    }

    @Test
    func `digest identity availability and denial fail before submitInstall`() async throws {
        let h = try ToolHarness(mode: .full, decision: .deny(reason: "not these bytes"))
        defer { h.remove() }
        let args: KWWKAI.JSONValue = ["artifact_id": "import-1", "artifact_digest": "sha256:abc"]
        for artifact in [Self.artifact(id: "different"), Self.artifact(digest: "sha256:changed"), Self.artifact(available: false)] {
            h.fake.on(.artifactInspect, reply: artifact)
            await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.packageInstall, args) }
        }
        #expect(h.asked.isEmpty)
        h.fake.fail(.artifactInspect, ApelinError(.unavailable, "registry unavailable"))
        await #expect(throws: ApelinError.self) { _ = try await h.run(.packageInstall, args) }
        h.fake.on(.artifactInspect, reply: Self.artifact())
        await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.packageInstall, args) }
        #expect(h.asked.count == 1 && h.fake.requests(InstallPackageRequest.self).isEmpty)
    }

    @Test
    func `incompatible architecture is refused before approval without suggesting toolchain setup`() async throws {
        let h = try ToolHarness(mode: .full, decision: .approve(.once))
        defer { h.remove() }
        var artifact = Self.artifact()
        artifact.compatibility = "incompatibleArchitecture"
        artifact.installationArchitecture = "iphoneos-arm64"
        artifact.authoritativePlanAvailable = false
        h.fake.on(.artifactInspect, reply: artifact)
        do {
            _ = try await h.run(.packageInstall, ["artifact_id": "import-1", "artifact_digest": "sha256:abc"])
            Issue.record("incompatible package must not install")
        } catch let error as ToolArgumentError {
            let message = error.localizedDescription
            #expect(message.contains("iphoneos-arm64e") && message.contains("iphoneos-arm64"))
            #expect(message.contains("no plan API") && !message.contains("apelin_toolchain_setup"))
        }
        #expect(h.asked.isEmpty && h.fake.requests(InstallPackageRequest.self).isEmpty)
        let inspected = try await h.json(.artifactInspect, ["artifact_id": "import-1"])
        #expect(inspected["compatibility"] as? String == "incompatibleArchitecture")
        #expect(inspected["authoritativePlanAvailable"] as? Bool == false)
    }

    @Test
    func `optional host capability defaults fail honestly`() async throws {
        struct UnsupportedHost: AgentHost {}
        let host = UnsupportedHost()
        await #expect(throws: ApelinError.self) { _ = try await host.importArtifact(path: "a.deb") }
        await #expect(throws: ApelinError.self) { _ = try await host.inspectArtifact(artifactID: "a") }
        await #expect(throws: ApelinError.self) { _ = try await host.listArtifacts(projectID: nil) }
    }

    @Test
    func `external build binds environment and arguments in every approval mode`() async throws {
        for mode in [ApprovalMode.confirm, .relaxed, .full] {
            let h = try ToolHarness(mode: mode, decision: .approve(.session))
            defer { h.remove() }
            try h.home.write("apelin-project.json", #"{"kind":"workspace","external":{"executable":"make","arguments":["package"],"environment":{"MODE":"safe"},"workingDirectory":"src","artifactDirectories":["out"],"artifactPatterns":["*.deb"]}}"#)
            for _ in 0 ..< 2 { _ = try await h.run(.projectBuild) }
            #expect(h.asked.count == 2 && h.asked.allSatisfy { !$0.allowsSessionScope })
            guard case let .externalBuild(card) = h.asked.last?.detail else { Issue.record("missing complete external approval"); continue }
            let binding = try #require(card.externalJSON)
            let canonical = #"{"arguments":["package"],"artifactDirectories":["out"],"artifactPatterns":["*.deb"],"environment":{"MODE":"safe"},"executable":"make","workingDirectory":"src"}"#
            let expected = "sha256:" + SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
            #expect(binding == expected)
            #expect(!binding.contains("safe") && binding.count == 71)
        }
    }

    @Test
    func `external approval persists only digest without environment plaintext`() async throws {
        let h = try ToolHarness(decision: .approve(.once))
        defer { h.remove() }
        let raw = #"{"executable":"make","environment":{"TOKEN":"sensitive-fixture","MODE":"release"}}"#
        try h.home.write("apelin-project.json", #"{"kind":"workspace","external":\#(raw)}"#)
        _ = try await h.run(.projectBuild)
        let request = try #require(h.asked.last)
        guard case let .externalBuild(build) = request.detail else { Issue.record("missing external approval"); return }
        let digest = try #require(build.externalJSON)
        #expect(digest.hasPrefix("sha256:") && digest.count == 71)
        let payload = EventRelay.approvalPayload(request)
        let serialized = try JSONEncoder().encode(request)
        #expect(!String(decoding: serialized, as: UTF8.self).contains("sensitive-fixture"))
        #expect(!request.reason.contains("sensitive-fixture") && !request.reason.contains(raw))
        #expect(payload["detail"]?["externalBuild"]?["externalJSON"] == .string(digest))
        let root = try ScopedRoot(h.home.projectURL)
        try h.home.write("apelin-project.json", #"{"kind":"workspace","external":{"environment":{"MODE":"release","TOKEN":"sensitive-fixture"},"executable":"make"}}"#)
        #expect(ProjectBuildSystem.externalJSON(in: root) == digest)
        try h.home.write("apelin-project.json", #"{"kind":"workspace","external":{"executable":"make","environment":{"TOKEN":"different-fixture","MODE":"release"}}}"#)
        #expect(ProjectBuildSystem.externalJSON(in: root) != digest)
    }

    @Test
    func `explicit internal mode ignores retained external command and workspace legacy default`() async throws {
        let h = try ToolHarness(decision: .approve(.once))
        defer { h.remove() }
        let root = try ScopedRoot(h.home.projectURL)
        for kind in ["workspace", "app"] {
            try h.home.write("apelin-project.json", #"{"kind":"\#(kind)","buildSystem":"internal","external":{"executable":"make","environment":{"MODE":"safe"}}}"#)
            #expect(ProjectBuildSystem.read(in: root) == .apelin)
            #expect(ProjectBuildSystem.externalScript(in: root) == nil)
            #expect(ProjectBuildSystem.externalJSON(in: root) == nil)
            let facts = try await h.runner.gatherFacts(.local(.projectBuild), arguments: [:])
            #expect(facts.detail == .none && facts.description != nil)
            _ = try await h.run(.projectBuild)
        }
        #expect(h.asked.isEmpty)
        try h.home.write("apelin-project.json", #"{"kind":"app","buildSystem":"external","external":{"executable":"make"}}"#)
        #expect(ProjectBuildSystem.read(in: root) == .external)
        #expect(ProjectBuildSystem.externalScript(in: root) == "make")
        try h.home.write("apelin-project.json", #"{"kind":"workspace","external":{"executable":"make"}}"#)
        #expect(ProjectBuildSystem.read(in: root) == .external)
        #expect(ProjectBuildSystem.externalScript(in: root) == "make")
    }

    @Test
    func `external command display accepts all three modes and refuses ambiguous declarations`() async throws {
        let h = try ToolHarness(decision: .approve(.once))
        defer { h.remove() }
        for (key, value) in [("script", "Scripts/build.sh"), ("executable", "make"), ("shellCommand", "make package && echo done")] {
            try h.home.write("apelin-project.json", #"{"kind":"workspace","external":{"\#(key)":"\#(value)"}}"#)
            let root = try ScopedRoot(h.home.projectURL)
            #expect(ProjectBuildSystem.externalScript(in: root) == value)
            _ = try await h.run(.projectBuild)
            guard case let .externalBuild(card) = h.asked.last?.detail else { Issue.record("missing external command approval"); continue }
            #expect(card.script == value)
            let digest = try #require(card.externalJSON)
            let canonical = try JSONSerialization.data(withJSONObject: [key: value], options: [.sortedKeys, .withoutEscapingSlashes])
            let expected = "sha256:" + SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
            #expect(digest == expected)
        }
        for external in [#"{}"#, #"{"script":"a","executable":"make"}"#, #"{"shellCommand":" "}"#] {
            try h.home.write("apelin-project.json", #"{"kind":"workspace","external":\#(external)}"#)
            await #expect(throws: ToolDeniedError.self) { _ = try await h.run(.projectBuild) }
        }
    }
}
