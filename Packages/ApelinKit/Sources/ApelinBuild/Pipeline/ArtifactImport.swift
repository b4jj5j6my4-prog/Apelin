import ApelinCore
import ApelinDebArchive
import ApelinDebian
import ApelinProject
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

/// Runs in the mobile build worker. No archive extraction or maintainer-script execution occurs here.
enum PackageArtifacts {
    static let maximumBytes: Int64 = 4 << 30

    static func directory(_ store: ProjectStore) -> URL {
        store.dataFolder.root.appendingPathComponent("Artifacts", isDirectory: true)
    }

    static func importPackage(_ request: ArtifactImportRequest, store: ProjectStore) throws -> PackageArtifact {
        if let filename = request.filename {
            guard !filename.isEmpty, filename.utf8.count <= 1024, !filename.contains("/"),
                  !filename.utf8.contains(0), !filename.contains(where: \.isNewline) else {
                throw ApelinError(.badRequest, "display filename must be one bounded filename")
            }
        }
        let base = try request.projectID.map { try store.root(of: $0).root } ?? store.dataFolder.root
        guard CanonicalPath.isPlainRelative(request.path),
              let root = CanonicalPath.resolve(base.path),
              let source = CanonicalPath.resolve(base.appendingPathComponent(request.path).path),
              CanonicalPath.isCanonical(source, inside: root)
        else { throw ApelinError(.denied, "import source must be inside the selected local scope") }
        let input = open(source, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw ApelinError(.notFound, "import source is unreadable: \(String(cString: strerror(errno)))") }
        defer { close(input) }
        var fdPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var before = stat()
        guard fcntl(input, F_GETPATH, &fdPath) == 0,
              CanonicalPath.resolve(String(cString: fdPath)).map({ CanonicalPath.isCanonical($0, inside: root) }) == true,
              fstat(input, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size > 0, before.st_size <= maximumBytes
        else { throw ApelinError(.badRequest, "import source is not a regular package of at most 4 GiB") }
        guard let dataRoot = CanonicalPath.resolve(store.dataFolder.root.path),
              let parent = try SafeFile.openDirectory(atPath: dataRoot, missingIsNil: false) else {
            throw ApelinError(.denied, "artifact storage root is unavailable")
        }
        defer { close(parent) }
        guard let storage = try SafeFile.openSubdirectory("Artifacts", in: parent, making: true) else {
            throw ApelinError(.denied, "artifact storage cannot be opened")
        }
        defer { close(storage) }
        guard fchmod(storage, 0o700) == 0 else { throw SafeFile.posixError() }
        let id = "import-" + UUID().uuidString.lowercased()
        let output = openat(storage, id + ".deb", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw ApelinError(.internal, "import snapshot could not be created") }
        var saved = false
        defer {
            close(output)
            if !saved { unlinkat(storage, id + ".deb", 0); unlinkat(storage, id + ".json", 0) }
        }
        var hash = SHA256(), total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw ApelinError(.internal, "import source read failed") }
            if count == 0 { break }
            total += Int64(count)
            guard total <= maximumBytes else { throw ApelinError(.badRequest, "import source exceeds 4 GiB") }
            let chunk = Data(buffer.prefix(count))
            hash.update(data: chunk)
            try chunk.withUnsafeBytes { bytes in
                var written = 0
                while written < count {
                    let n = Darwin.write(output, bytes.baseAddress!.advanced(by: written), count - written)
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { throw ApelinError(.internal, "import storage write failed: \(String(cString: strerror(errno)))") }
                    written += n
                }
            }
        }
        var after = stat()
        guard fstat(input, &after) == 0, before.st_size == after.st_size, total == Int64(after.st_size),
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              fsync(output) == 0
        else { throw ApelinError(.conflict, "import source changed while copying, or snapshot could not be flushed; retry import") }
        let contents = try DebArchiveReader.contents(of: .descriptor(output), maximumEntryCount: 100_000)
        let control = try contents.control()
        guard let package = control.package, (2 ... 255).contains(package.utf8.count),
              package.utf8.allSatisfy({ (97 ... 122).contains($0) || (48 ... 57).contains($0) || [43, 45, 46].contains($0) }),
              let first = package.utf8.first, (97 ... 122).contains(first) || (48 ... 57).contains(first),
              let version = control.version, version.utf8.count <= 1024, DebianVersion.isValid(version),
              let architecture = control.architecture, !architecture.isEmpty, architecture.utf8.count <= 128,
              !architecture.contains(where: \.isWhitespace), control.fields.count <= 256,
              control.fields.reduce(0, { $0 + $1.name.utf8.count + $1.value.utf8.count }) <= 1 << 20,
              control.fields.allSatisfy({ $0.name.utf8.count <= 256 && $0.value.utf8.count <= 65536 })
        else { throw ApelinError(.badRequest, "malformed package: invalid Package, Version, Architecture or oversized control fields") }
        let fields = Dictionary(control.fields.map { ($0.name, $0.value) }, uniquingKeysWith: { _, last in last })
        let artifact = PackageArtifact(
            artifactID: id, digest: "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined(),
            byteCount: total, filename: request.filename ?? (request.path as NSString).lastPathComponent,
            packageID: package, version: version, architecture: architecture, sourceCategory: "manualImport",
            projectID: request.projectID, path: "Artifacts/" + id + ".deb", fields: fields,
            maintainerScripts: ["preinst", "postinst", "prerm", "postrm", "config"].filter { contents.controlFiles[$0] != nil },
            packageFiles: Array(contents.files.prefix(BuildArtifact.maximumPackageFiles))
        )
        try SafeFile.writeAtomic(JSONCoding.encoder(pretty: true).encode(artifact), named: id + ".json", in: storage, prefix: ".import-", syncDirectory: true)
        saved = true
        return artifact
    }

    static func inspect(_ id: String, store: ProjectStore) throws -> PackageArtifact {
        let snapshot: URL
        var artifact: PackageArtifact
        if id.hasPrefix("import-"), UUID(uuidString: String(id.dropFirst(7))) != nil {
            guard let root = CanonicalPath.resolve(store.dataFolder.root.path),
                  let bytes = BoundedFile.read(directory(store).appendingPathComponent(id + ".json").path, inside: root, limit: 4 << 20) else {
                throw ApelinError(.badRequest, "imported artifact metadata is unreadable or oversized")
            }
            artifact = try JSONCoding.decode(PackageArtifact.self, from: bytes)
            snapshot = directory(store).appendingPathComponent(id + ".deb")
        } else {
            let built = try ArtifactStore(store: store).load(id)
            snapshot = URL(fileURLWithPath: built.path)
            artifact = PackageArtifact(artifactID: built.artifactID, digest: built.digest, byteCount: built.byteCount,
                                       filename: snapshot.lastPathComponent, packageID: built.packageID, version: built.packageVersion,
                                       architecture: built.architecture, sourceCategory: built.buildSystem == .external ? "externalBuild" : "internalBuild",
                                       buildID: built.buildID, projectID: built.projectID, createdAt: built.createdAt, path: built.path)
        }
        artifact.available = FileManager.default.isReadableFile(atPath: snapshot.path)
        guard artifact.available else { return artifact }
        let fd = open(snapshot.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ApelinError(.notFound, "artifact snapshot is unavailable") }
        defer { close(fd) }
        var metadata = stat()
        var openedPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard let root = CanonicalPath.resolve(store.dataFolder.root.path),
              fcntl(fd, F_GETPATH, &openedPath) == 0,
              CanonicalPath.resolve(String(cString: openedPath)).map({ CanonicalPath.isCanonical($0, inside: root) }) == true,
              fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size <= maximumBytes else {
            throw ApelinError(.badRequest, "artifact snapshot is not a bounded regular package")
        }
        var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 1 << 20), total: Int64 = 0
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { throw ApelinError(.internal, "artifact read failed") }
            if n == 0 { break }
            total += Int64(n)
            guard total <= maximumBytes else { throw ApelinError(.badRequest, "artifact exceeds inspection limit") }
            hash.update(data: Data(buffer.prefix(n)))
        }
        let digest = "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == artifact.digest else { throw ApelinError(.conflict, "artifact integrity mismatch; reimport or rebuild explicitly") }
        let contents = try DebArchiveReader.contents(of: .descriptor(fd), maximumEntryCount: 100_000)
        let control = try contents.control()
        var after = stat()
        guard fstat(fd, &after) == 0, metadata.st_size == after.st_size,
              metadata.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, metadata.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              metadata.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, metadata.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              control.package == artifact.packageID, control.version == artifact.version, control.architecture == artifact.architecture else {
            throw ApelinError(.conflict, "artifact changed during inspection; reimport explicitly")
        }
        artifact.fields = Dictionary(control.fields.map { ($0.name, $0.value) }, uniquingKeysWith: { _, last in last })
        artifact.maintainerScripts = ["preinst", "postinst", "prerm", "postrm", "config"].filter { contents.controlFiles[$0] != nil }
        artifact.packageFiles = Array(contents.files.prefix(BuildArtifact.maximumPackageFiles))
        return artifact
    }
}
