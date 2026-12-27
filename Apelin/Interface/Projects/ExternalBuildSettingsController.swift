import ApelinCore
import ApelinProject
import ApelinProtocol
import Darwin
import UIKit

/// Edits declarations only. Saving never starts a build or rewrites a source file.
@MainActor
final class ExternalBuildSettingsController: FormTableController {
    private let projectName: String
    private var original: Data?
    private var document: JSONObject?
    private var mode = "external"
    private var commandKey = "executable"
    private var managed = false
    private var fields: [String: UITextView] = [:]
    private var cells: [String: UITableViewCell] = [:]
    private lazy var saveItem = UIBarButtonItem.text(String(localized: "Save")) { [weak self] in self?.save() }

    init(projectName: String) {
        self.projectName = projectName
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Build Settings")
        navigationItem.rightBarButtonItem = saveItem
        saveItem.isEnabled = false
        tableView.keyboardDismissMode = .interactive
        tableView.selfSizingInvalidation = .enabledIncludingConstraints
        do {
            let data = try Data(contentsOf: manifestURL())
            guard data.count <= ProjectManifestFormat.maximumBytes,
                  case let .object(object) = try StrictJSON.parse(data) else {
                throw ApelinError(.badRequest, String(localized: "The project manifest is not a supported JSON object."))
            }
            original = data
            document = object
            mode = object["buildSystem"]?.stringValue ?? (object["kind"]?.stringValue == "workspace" ? "external" : "internal")
            let external = object["external"]?.objectValue ?? JSONObject()
            commandKey = ["script", "executable", "shellCommand"].first { external[$0] != nil } ?? "executable"
            managed = external["useManagedEnvironment"]?.boolValue ?? false
            addField("name", title: String(localized: "Profile Name"), text: external["name"]?.stringValue ?? "")
            addField("command", title: String(localized: "Command"), text: external[commandKey]?.stringValue ?? "")
            addField("arguments", title: String(localized: "Arguments (JSON)"), text: json(external["arguments"] ?? .array([])))
            addField("workingDirectory", title: String(localized: "Working Directory"), text: external["workingDirectory"]?.stringValue ?? ".")
            addField("artifactDirectories", title: String(localized: "Artifact Directories (JSON)"), text: json(external["artifactDirectories"] ?? .array([])))
            addField("environment", title: String(localized: "Environment (JSON)"), text: json(external["environment"] ?? .object(JSONObject())))
            updateRows()
            saveItem.isEnabled = true
        } catch {
            presentNotice(title: "Unable to Load Build Settings", message: error.readableMessage)
        }
    }

    private func addField(_ key: String, title: String, text: String) {
        let field = PlaceholderTextView(placeholder: title, accessibilityLabel: title)
        field.text = text
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        fields[key] = field
        cells[key] = .formField(field, minHeight: key == "environment" ? 96 : 64)
    }

    private func fieldSection(_ key: String, title: String) -> FormSection {
        FormSection(key, header: title, rows: cells[key].map { [.view(key, cell: $0)] } ?? [])
    }

    @objc private dynamic func updateRows() {
        var sections = [FormSection(
            "mode", header: String(localized: "Build Mode"),
            footer: String(localized: "Saving changes only the manifest. Internal build settings and unedited fields are kept. Nothing is built or installed."),
            rows: [
                .checkmark("internal", title: String(localized: "Internal"), selected: mode == "internal") { [weak self] in self?.mode = "internal"; self?.updateRows() },
                .checkmark("external", title: String(localized: "External"), selected: mode == "external") { [weak self] in self?.mode = "external"; self?.updateRows() },
            ],
        )]
        if mode == "external" {
            sections.append(fieldSection("name", title: String(localized: "Profile Name")))
            sections.append(FormSection("commandType", header: String(localized: "Command Type"), rows: [
                commandRow("executable", title: String(localized: "Executable")),
                commandRow("script", title: String(localized: "Script")),
                commandRow("shellCommand", title: String(localized: "Shell Command")),
            ]))
            sections.append(fieldSection("command", title: String(localized: "Command")))
            if commandKey != "shellCommand" { sections.append(fieldSection("arguments", title: String(localized: "Arguments (JSON)"))) }
            sections.append(fieldSection("workingDirectory", title: String(localized: "Working Directory")))
            sections.append(fieldSection("artifactDirectories", title: String(localized: "Artifact Directories (JSON)")))
            sections.append(fieldSection("environment", title: String(localized: "Environment (JSON)")))
            sections.append(FormSection("managed", footer: String(localized: "Off by default. Enable only when this command needs Apelin’s managed toolchain and SDK environment."), rows: [
                .toggle("managed", title: String(localized: "Use Managed Environment"), isOn: managed) { [weak self] in self?.managed = $0 },
            ]))
        }
        apply(sections, animatingDifferences: false)
    }

    private func commandRow(_ key: String, title: String) -> FormRow {
        .checkmark("type.\(key)", title: title, selected: commandKey == key) { [weak self] in self?.commandKey = key; self?.updateRows() }
    }

    private func text(_ key: String) -> String { fields[key]?.text ?? "" }
    private func json(_ value: JSONDocument) -> String { String(decoding: ProjectManifestFormat.data(value), as: UTF8.self) }

    private func stringList(_ key: String) throws -> JSONDocument {
        let value = try StrictJSON.parse(Data(text(key).utf8))
        guard let array = value.arrayValue, array.allSatisfy({ $0.stringValue != nil }) else {
            throw ApelinError(.badRequest, String(localized: "Arguments and artifact directories must be JSON arrays of strings."))
        }
        return value
    }

    private func manifestURL() throws -> URL {
        let directory = try ProjectActions.directory(named: projectName)
        let path = directory + "/apelin-project.json"
        guard CanonicalPath.resolve(path) == path else {
            throw ApelinError(.notFound, String(localized: "This project is no longer available."))
        }
        return URL(fileURLWithPath: path)
    }

    @objc private dynamic func save() {
        guard let original, var object = document else { return }
        view.endEditing(true)
        do {
            let url = try manifestURL()
            object["buildSystem"] = .string(mode)
            if mode == "external" {
                var profile = object["external"]?.objectValue ?? JSONObject()
                let command = text("command")
                guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ApelinError(.badRequest, String(localized: "Enter a command before saving external build settings."))
                }
                for key in ["script", "executable", "shellCommand"] where key != commandKey { profile[key] = nil }
                if commandKey != "script" { profile["interpreter"] = nil }
                if commandKey != "shellCommand" { profile["shell"] = nil }
                profile[commandKey] = .string(command)
                profile["name"] = text("name").isEmpty ? nil : .string(text("name"))
                if commandKey == "shellCommand" {
                    profile["arguments"] = nil
                } else {
                    profile["arguments"] = try stringList("arguments")
                }
                profile["workingDirectory"] = .string(text("workingDirectory"))
                profile["artifactDirectories"] = try stringList("artifactDirectories")
                let environment = try StrictJSON.parse(Data(text("environment").utf8))
                guard let entries = environment.objectValue, entries.entries.allSatisfy({ $0.value.stringValue != nil }) else {
                    throw ApelinError(.badRequest, String(localized: "Environment must be a JSON object with string values."))
                }
                profile["environment"] = environment
                profile["useManagedEnvironment"] = .bool(managed)
                // Validate known options without dropping extensions this editor does not understand.
                let known: Set<String> = ["script", "interpreter", "arguments", "executable", "shellCommand", "shell", "name", "workingDirectory", "environment", "inheritEnvironment", "useManagedEnvironment", "timeoutSeconds", "artifactDirectories", "artifactPatterns"]
                let validation = JSONObject(profile.entries.filter { known.contains($0.key) })
                _ = try ExternalBuildDeclaration.read(.object(JSONObject([("external", .object(validation))])), root: url.deletingLastPathComponent())
                object["external"] = .object(profile)
            }
            let updated = ProjectManifestFormat.data(.object(object))
            // A no-op save must not reformat an existing manifest.
            if try StrictJSON.parse(original) != .object(object) {
                try replaceManifest(at: url, original: original, with: updated)
                ProjectSummary.invalidateCache()
                NotificationCenter.default.post(name: .apelinProjectsChanged, object: nil)
            }
            dismissOrPop()
        } catch {
            presentNotice(title: "Unable to Save Build Settings", message: error.readableMessage)
        }
    }

    private func replaceManifest(at url: URL, original: Data, with data: Data) throws {
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw SafeFile.posixError() }
        defer { close(directory) }
        let fd = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw SafeFile.posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnsupportedScheme) }
        let replaced = try SafeFile.writeAtomic(data, named: url.lastPathComponent, in: directory, prefix: ".apelin-build-settings-", mode: info.st_mode & 0o777, beforeRename: {
            var latest = stat()
            try handle.seek(toOffset: 0)
            return try fstatat(directory, url.lastPathComponent, &latest, AT_SYMLINK_NOFOLLOW) == 0
                && latest.st_dev == info.st_dev && latest.st_ino == info.st_ino && handle.readToEnd() == original
        })
        guard replaced else { throw ApelinError(.conflict, String(localized: "Build settings changed in another window. Reopen them before saving.")) }
    }
}
