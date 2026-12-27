#!/usr/bin/env python3
"""Source-contract checks only; these do not compile Swift or execute host RPCs."""
import pathlib
import re
import subprocess
import unittest

PACKAGE = pathlib.Path(__file__).resolve().parents[2]
REPO = PACKAGE.parents[1]


def source(path):
    return (PACKAGE / "Sources" / path).read_text()


class ArtifactSourceContracts(unittest.TestCase):
    def test_tool_registration_and_catalog_dispatch(self):
        names = (REPO / "Packages/ApelinKit/Sources/ApelinProtocol/Operations/AgentToolName.swift").read_text()
        catalog = source("ApelinAgent/Tools/ToolCatalog.swift")
        runner = source("ApelinAgent/Tools/ToolRunner.swift")
        for case, name in [("artifactImport", "apelin_artifact_import"), ("artifactInspect", "apelin_artifact_inspect"), ("artifactList", "apelin_artifact_list")]:
            self.assertIn(f'{case} = "{name}"', names)
            self.assertIn(f"case .{case}:", catalog)
            self.assertIn(f"case .{case}:", runner)
        self.assertIn('packageInstall = "apelin_package_install"', names)

    def test_rpc_uses_typed_protocol_without_descriptors_or_fake_build(self):
        host = source("ApelinAgentWorker/HostClient+Artifacts.swift")
        self.assertIn("protocol AgentHost: Sendable", host)
        self.assertIn("extension AgentHost", host)
        self.assertIn("extension HostClient: AgentHost", host)
        for op in ["artifactImport", "artifactInspect", "artifactList"]:
            self.assertIn(f"ApelinError.unimplemented(.{op})", host)
        self.assertIn("service.send(ArtifactImportRequest(path: path, projectID: project.id))", host)
        self.assertIn("service.send(ArtifactInspectRequest(artifactID: artifactID))", host)
        self.assertIn("service.send(ArtifactListRequest(projectID: projectID))", host)
        for forbidden in ["descriptors:", "BuildArtifact(", "BuildStartRequest(", "file:"]:
            self.assertNotIn(forbidden, host)

    def test_import_checks_current_project_and_regular_file(self):
        paths = source("ApelinAgent/Tools/ArtifactTools.swift")
        self.assertIn('!path.hasPrefix("/")', paths)
        self.assertIn('$0 == ".."', paths)
        self.assertIn("!path.utf8.contains(0)", paths)
        self.assertIn("root.resolveExisting(path)", paths)
        self.assertIn("S_IFREG", paths)
        host = source("ApelinAgentWorker/HostClient+Artifacts.swift")
        self.assertLess(host.index("guard !project.isTemporary"), host.index("service.send(ArtifactImportRequest"))

    def test_install_facts_do_not_require_project_build_or_packaging_digest(self):
        facts = source("ApelinAgent/Tools/ToolRunner+Facts.swift").split("case .packageInstall:", 1)[1].split("case .packageRemove:", 1)[0]
        for guard in ["artifactHost.inspectArtifact", "artifact.artifactID == id", "artifact.digest == digest", "artifact.available", ".artifactInstall(artifactID: id, digest: digest)"]:
            self.assertIn(guard, facts)
        for forbidden in ["packagingState", "digests.state", "ProjectBuildSystem.read", "BuildStartRequest"]:
            self.assertNotIn(forbidden, facts)

    def test_incompatible_architecture_refused_before_approval(self):
        facts = source("ApelinAgent/Tools/ToolRunner+Facts.swift").split("case .packageInstall:", 1)[1].split("case .packageRemove:", 1)[0]
        self.assertIn('artifact.compatibility == "incompatibleArchitecture"', facts)
        self.assertIn("artifact.installationArchitecture", facts)
        self.assertIn("no plan API", facts)
        self.assertNotIn("apelin_toolchain_setup", facts)
        self.assertLess(facts.index("incompatibleArchitecture"), facts.index("facts.detail = .artifactInstall"))

    def test_install_asks_in_every_mode_and_wire_binds_exact_bytes(self):
        policy = source("ApelinAgent/Approval/ApprovalPolicy.swift")
        gate = policy.split("if case .local(.packageInstall) = facts.tool", 1)[1].split("guard mode == .confirm", 1)[0]
        self.assertIn("guard case .artifactInstall = facts.detail", gate)
        self.assertIn("return Self.askDetail(facts)", gate)
        wire = source("ApelinAgentWorker/AgentWorker.swift")
        self.assertIn('"artifactInstall": .object(["artifactID": .string(id), "digest": .string(digest)])', wire)
        runner = source("ApelinAgent/Tools/ToolRunner.swift")
        scope = runner.split("static func allowsSessionScope", 1)[1].split("// MARK: - Execution", 1)[0]
        self.assertIn(".packageInstall", scope)
        self.assertIn("default: return false", scope)

    def test_install_intent_is_local_uuid_without_schema_change(self):
        host = source("ApelinAgentWorker/HostClient.swift")
        install = host.split("func install(artifactID:", 1)[1].split("func removePackage", 1)[0]
        self.assertIn("requestID: UUID().uuidString.lowercased()", install)
        self.assertIn("let request = InstallPackageRequest", install)
        self.assertIn("service.send(request)", install)
        catalog = source("ApelinAgent/Tools/ToolCatalog.swift")
        schema = catalog.split("case .packageInstall:", 2)[2].split("case .packageRemove:", 1)[0]
        self.assertNotIn('"request_id"', schema)

    def test_external_approval_contains_configuration_digest(self):
        hints = source("ApelinAgent/Tools/ProjectHints.swift")
        self.assertIn('["script", "executable", "shellCommand"]', hints)
        self.assertIn("modes.count == 1", hints)
        self.assertIn("static func externalJSON", hints)
        self.assertIn("return try? ExternalProfileDigest.digest(object: external)", hints)
        shared = (REPO / "Packages/ApelinKit/Sources/ApelinProtocol/Development/ExternalProfileDigest.swift").read_text()
        self.assertIn("[.sortedKeys, .withoutEscapingSlashes]", shared)
        self.assertIn('return "sha256:" + SHA256.hash(data: bytes)', shared)
        facts = source("ApelinAgent/Tools/ToolRunner+Facts.swift")
        self.assertIn("externalJSON: ProjectBuildSystem.externalJSON(in: root)", facts)
        types = source("ApelinAgent/Approval/ApprovalTypes.swift")
        self.assertIn("var externalJSON: String?", types)

    def test_explicit_internal_mode_overrides_workspace_and_retained_external(self):
        hints = source("ApelinAgent/Tools/ProjectHints.swift")
        self.assertIn('case "internal": return .apelin', hints)
        self.assertLess(hints.index('case "internal": return .apelin'), hints.index('return manifest["kind"]'))
        script = hints.split("static func externalScript", 1)[1].split("static func externalJSON", 1)[0]
        external = hints.split("static func externalJSON", 1)[1].split("static func manifest", 1)[0]
        for helper in [script, external]:
            self.assertIn("guard read(in: root) == .external", helper)
        guidance = source("ApelinAgent/Skills/BuiltIn/ExternalBuild.swift")
        self.assertIn("not a secret store", guidance)
        self.assertIn("values redacted", guidance)

    def test_external_approval_does_not_keep_plaintext_environment(self):
        hints = source("ApelinAgent/Tools/ProjectHints.swift")
        binding = hints.split("static func externalJSON", 1)[1].split("static func manifest", 1)[0]
        self.assertIn("return try? ExternalProfileDigest.digest(object: external)", binding)
        self.assertNotIn("String(decoding: data", binding)
        types = source("ApelinAgent/Approval/ApprovalTypes.swift")
        self.assertNotIn("var environmentSummary", types)
        policy = source("ApelinAgent/Approval/ApprovalPolicy.swift")
        self.assertIn("configuration digest binds arguments, environment", policy)
        self.assertNotIn("b.externalJSON", policy)
        self.assertNotIn("b.environmentSummary", policy)

    def test_guidance_does_not_require_fake_build_or_claim_batch(self):
        prompt = source("ApelinAgent/Session/SystemPrompt.swift")
        skill = source("ApelinAgent/Skills/BuiltIn/ExternalBuild.swift")
        for text in [prompt, skill]:
            self.assertIn("apelin_artifact_import", text)
            self.assertIn("file_edit", text)
            self.assertIn("shellCommand", text)
            self.assertIn("single-package", text)
            self.assertIn("no authoritative", text.lower())
        for stale in ["A package comes only from", "Theos is not available and must not be installed", "the one package it writes"]:
            self.assertNotIn(stale, prompt + skill)

    def test_documented_shell_guard_fails_before_work_without_build_environment(self):
        skill = source("ApelinAgent/Skills/BuiltIn/ExternalBuild.swift")
        script = re.search(r"```sh\n(.*?)```", skill, re.S).group(1)
        script = "\n".join(line[8:] if line.startswith("        ") else line for line in script.splitlines())
        ran = subprocess.run(["sh", "-c", script + '\necho reached-work\n'], env={"PATH": "/usr/bin:/bin"}, capture_output=True, text=True)
        self.assertNotEqual(ran.returncode, 0)
        self.assertIn("run this through apelin_project_build", ran.stderr)
        self.assertNotIn("reached-work", ran.stdout)


if __name__ == "__main__":
    unittest.main()
