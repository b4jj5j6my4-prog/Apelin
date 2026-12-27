@testable import ApelinBuild
import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinProject
import ApelinProtocol
import Foundation
import XCTest

final class ArtifactImportTests: XCTestCase {
    private var scratch: URL!
    private var store: ProjectStore!

    override func setUpWithError() throws {
        scratch = try scratchDirectory("artifact-import")
        (_, store) = try makeHome(in: scratch)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func package(_ version: String) throws -> Data {
        var writer = DebPackageWriter(control: DebianControlFile(package: "com.example.fixture", version: version, architecture: "iphoneos-arm64e", description: "Fixture"))
        writer.entries = [.file("/usr/share/fixture/value.txt", contents: Data(version.utf8))]
        return try writer.data()
    }

    func testIndependentSnapshotSurvivesReplacingSourceAndSameFilenameDoesNotCollide() throws {
        let incoming = store.dataFolder.root.appendingPathComponent("Imports")
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        let source = incoming.appendingPathComponent("same name.deb")
        let firstBytes = try package("1")
        try firstBytes.write(to: source)
        let first = try PackageArtifacts.importPackage(.init(path: "Imports/same name.deb"), store: store)
        XCTAssertNil(first.buildID)
        XCTAssertNil(first.projectID)
        XCTAssertEqual(first.sourceCategory, "manualImport")
        XCTAssertEqual(first.digest, CanonicalJSON.sha256Tag(firstBytes))
        try package("2").write(to: source)
        let second = try PackageArtifacts.importPackage(.init(path: "Imports/same name.deb"), store: store)
        XCTAssertNotEqual(first.artifactID, second.artifactID)
        XCTAssertNotEqual(first.digest, second.digest)
        XCTAssertEqual(try Data(contentsOf: store.dataFolder.root.appendingPathComponent(first.path)), firstBytes)
        XCTAssertEqual(try PackageArtifacts.inspect(first.artifactID, store: store).version, "1")
    }

    func testMalformedAndEscapingSourceAreControlledErrors() throws {
        let bad = store.dataFolder.root.appendingPathComponent("bad.deb")
        try Data("not a deb".utf8).write(to: bad)
        XCTAssertThrowsError(try PackageArtifacts.importPackage(.init(path: "bad.deb"), store: store))
        XCTAssertThrowsError(try PackageArtifacts.importPackage(.init(path: "../outside.deb"), store: store))
        let records = (try? FileManager.default.contentsOfDirectory(atPath: PackageArtifacts.directory(store).path)) ?? []
        XCTAssertTrue(records.isEmpty)
    }

    func testTamperedSnapshotIsRejectedRatherThanRebuilt() throws {
        let source = store.dataFolder.root.appendingPathComponent("fixture.deb")
        try package("1").write(to: source)
        let first = try PackageArtifacts.importPackage(.init(path: "fixture.deb"), store: store)
        try package("2").write(to: store.dataFolder.root.appendingPathComponent(first.path))
        XCTAssertThrowsError(try PackageArtifacts.inspect(first.artifactID, store: store)) { error in
            XCTAssertEqual((error as? ApelinError)?.code, .conflict)
        }
    }

    func testStorageSymlinkIsNotFollowed() throws {
        let source = store.dataFolder.root.appendingPathComponent("fixture.deb")
        try package("1").write(to: source)
        let elsewhere = scratch.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: PackageArtifacts.directory(store), withDestinationURL: elsewhere)
        XCTAssertThrowsError(try PackageArtifacts.importPackage(.init(path: "fixture.deb"), store: store))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    func testMissingBytesKeepAnUnavailableRecord() throws {
        let source = store.dataFolder.root.appendingPathComponent("fixture.deb")
        try package("1").write(to: source)
        let first = try PackageArtifacts.importPackage(.init(path: "fixture.deb"), store: store)
        try FileManager.default.removeItem(at: store.dataFolder.root.appendingPathComponent(first.path))
        XCTAssertFalse(try PackageArtifacts.inspect(first.artifactID, store: store).available)
    }
}
