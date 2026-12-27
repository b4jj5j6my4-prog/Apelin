import Darwin
import Foundation

/// The agent imports only a file in its own project; never an application-data path or FD.
enum ArtifactTools {
    static func importPath(_ path: String, in root: ScopedRoot) throws -> String {
        guard !path.isEmpty, !path.hasPrefix("/"),
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == ".." || $0.isEmpty }),
              !path.utf8.contains(0) else {
            throw ToolArgumentError("path must be a current-project-relative package file without .., empty components or NUL.")
        }
        let resolved = try root.resolveExisting(path)
        var info = stat()
        guard stat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ToolArgumentError("path must name an existing regular package file, not a directory or device.")
        }
        return resolved
    }
}
