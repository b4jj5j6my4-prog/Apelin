import ApelinProtocol

/// Artifact capabilities are optional for hosts used by tests or older integrations.
protocol AgentHost: Sendable {
    func importArtifact(path: String) async throws -> PackageArtifact
    func inspectArtifact(artifactID: String) async throws -> PackageArtifact
    func listArtifacts(projectID: String?) async throws -> ArtifactListResponse
}

extension AgentHost {
    func importArtifact(path _: String) async throws -> PackageArtifact {
        throw ApelinError.unimplemented(.artifactImport)
    }

    func inspectArtifact(artifactID _: String) async throws -> PackageArtifact {
        throw ApelinError.unimplemented(.artifactInspect)
    }

    func listArtifacts(projectID _: String?) async throws -> ArtifactListResponse {
        throw ApelinError.unimplemented(.artifactList)
    }
}

extension HostClient: AgentHost {
    func importArtifact(path: String) async throws -> PackageArtifact {
        guard !project.isTemporary else {
            throw ToolArgumentError("Import a package in a project's conversation, not General Chat.")
        }
        _ = try ArtifactTools.importPath(path, in: ScopedRoot(projectURL))
        return try await service.send(ArtifactImportRequest(path: path, projectID: project.id))
    }

    func inspectArtifact(artifactID: String) async throws -> PackageArtifact {
        try await service.send(ArtifactInspectRequest(artifactID: artifactID))
    }

    func listArtifacts(projectID: String?) async throws -> ArtifactListResponse {
        try await service.send(ArtifactListRequest(projectID: projectID))
    }
}
