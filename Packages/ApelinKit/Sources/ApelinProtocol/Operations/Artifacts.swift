import ApelinCore
import Foundation

/// Identity belongs to the immutable package snapshot, not to a build or project.
public struct PackageArtifact: Codable, Sendable, Equatable {
    public var artifactID: String
    public var digest: String
    public var byteCount: Int64
    public var filename: String
    public var packageID: String
    public var version: String
    public var architecture: String
    public var sourceCategory: String
    public var buildID: String?
    public var projectID: String?
    public var createdAt: Date
    public var path: String
    public var fields: [String: String]
    public var maintainerScripts: [String]
    public var packageFiles: [String]
    public var available: Bool
    public var installationArchitecture: String? = nil
    public var compatibility: String? = nil
    /// Static inspection is not a dependency/conflict solver or an executable backend plan.
    public var authoritativePlanAvailable: Bool? = nil

    public init(artifactID: String, digest: String, byteCount: Int64, filename: String, packageID: String, version: String, architecture: String, sourceCategory: String, buildID: String? = nil, projectID: String? = nil, createdAt: Date = Date(), path: String, fields: [String: String] = [:], maintainerScripts: [String] = [], packageFiles: [String] = [], available: Bool = true) {
        self.artifactID = artifactID; self.digest = digest; self.byteCount = byteCount; self.filename = filename
        self.packageID = packageID; self.version = version; self.architecture = architecture; self.sourceCategory = sourceCategory
        self.buildID = buildID; self.projectID = projectID; self.createdAt = createdAt; self.path = path
        self.fields = fields; self.maintainerScripts = maintainerScripts; self.packageFiles = packageFiles; self.available = available
    }
}

public struct ArtifactImportRequest: OperationRequest {
    public typealias Response = PackageArtifact
    public static let operation = AppOperation.artifactImport
    /// With projectID, path is relative to that project. Otherwise it is relative to the application's data folder (app only).
    public var path: String
    public var projectID: String?
    public var filename: String?
    public init(path: String, projectID: String? = nil, filename: String? = nil) { self.path = path; self.projectID = projectID; self.filename = filename }
}

public struct ArtifactInspectRequest: OperationRequest {
    public typealias Response = PackageArtifact
    public static let operation = AppOperation.artifactInspect
    public var artifactID: String
    public init(artifactID: String) { self.artifactID = artifactID }
}

public struct ArtifactListRequest: OperationRequest {
    public typealias Response = ArtifactListResponse
    public static let operation = AppOperation.artifactList
    public var projectID: String?
    public init(projectID: String? = nil) { self.projectID = projectID }
}

public struct ArtifactListResponse: Codable, Sendable {
    public var artifacts: [PackageArtifact]
    public init(artifacts: [PackageArtifact]) { self.artifacts = artifacts }
}
