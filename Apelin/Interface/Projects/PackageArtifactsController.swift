import ApelinCore
import ApelinProtocol
import UIKit
import UniformTypeIdentifiers

@MainActor
final class PackageArtifactsController: FormTableController, UIDocumentPickerDelegate {
    private let projectName: String
    private var allProjects = false
    private var busy = false
    private var artifacts: [PackageArtifact] = []
    private var status: String?

    init(projectName: String) {
        self.projectName = projectName
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Package Artifacts")
        navigationItem.rightBarButtonItem = .text(String(localized: "Import Package…")) { [weak self] in self?.pickFile() }
        installRefresh { [weak self] in self?.reloadArtifacts() }
        reloadArtifacts()
    }

    @objc private dynamic func updateRows() {
        navigationItem.rightBarButtonItem?.isEnabled = !busy
        var sections = [FormSection("scope", footer: String(localized: "Select a package to inspect it. Importing a package does not build or install it. Only one package is installed per confirmation."), rows: [
            .toggle("all", title: String(localized: "All Projects and Imports"), isOn: allProjects) { [weak self] value in
                guard let self, !busy else { return }
                allProjects = value
                reloadArtifacts()
            },
        ])]
        let rows: [FormRow] = artifacts.map { artifact in
            .value("artifact.\(artifact.artifactID)", title: artifact.filename,
                   detail: "\(artifact.packageID)\n\(artifact.version) — \(artifact.architecture)\n\(artifact.available ? artifact.sourceCategory : String(localized: "Unavailable"))",
                   style: .stacked, textLines: 0, detailLines: 0, accessory: .disclosureIndicator, enabled: !busy,
                   onSelect: { [weak self] in self?.inspect(artifact.artifactID) })
        }
        sections.append(FormSection("artifacts", rows: rows.isEmpty ? [
            .value("empty", title: busy ? String(localized: "Loading…") : String(localized: "No package artifacts"), style: .stacked, textColor: .secondaryLabel),
        ] : rows))
        if let status { sections.append(FormSection("status", rows: [.value("status", title: status, style: .stacked, textLines: 0)])) }
        sections.append(FormSection("refresh", rows: [.action("refresh", title: String(localized: "Refresh"), enabled: !busy) { [weak self] in self?.reloadArtifacts() }]))
        apply(sections)
    }

    @objc private dynamic func reloadArtifacts() {
        guard !busy else { refreshControl?.endRefreshing(); return }
        busy = true
        status = nil
        artifacts = []
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            defer { busy = false; refreshControl?.endRefreshing(); updateRows() }
            do {
                let projectID: String?
                if allProjects {
                    projectID = nil
                } else {
                    projectID = try await DistributionProject.resolve(named: projectName).id
                }
                artifacts = try await ApelinService.app.send(ArtifactListRequest(projectID: projectID)).artifacts
            } catch { status = error.readableMessage }
        }
    }

    private func inspect(_ artifactID: String) {
        guard !busy else { return }
        busy = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            defer { busy = false; updateRows() }
            do {
                let artifact = try await ApelinService.app.send(ArtifactInspectRequest(artifactID: artifactID))
                navigationController?.pushViewController(PackageArtifactDetailsController(artifact: artifact), animated: true)
            } catch { presentNotice(title: "Unable to Inspect Package", message: error.readableMessage) }
        }
    }

    @objc private dynamic func pickFile() {
        guard !busy else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType(filenameExtension: "deb") ?? .item], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        present(picker, animated: true)
    }

    @objc dynamic func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard urls.count == 1, let source = urls.first, !busy else { return }
        busy = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await Self.importPackage(from: source)
                busy = false
                allProjects = true
                reloadArtifacts()
            } catch {
                busy = false
                updateRows()
                presentNotice(title: "Unable to Import Package", message: error.readableMessage)
            }
        }
    }

    private nonisolated static func importPackage(from source: URL) async throws -> PackageArtifact {
        try await Task.detached(priority: .userInitiated) {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let relative = "Imports/" + UUID().uuidString + ".deb"
            let target = DataFolder.app.root.appendingPathComponent(relative)
            try DataFolder.app.makeLevels(to: target.deletingLastPathComponent())
            // copyItem never overwrites. Only this invocation's UUID copy is removed.
            try FileManager.default.copyItem(at: source, to: target)
            defer { try? FileManager.default.removeItem(at: target) }
            return try await ApelinService.app.send(ArtifactImportRequest(path: relative, projectID: nil, filename: source.lastPathComponent))
        }.value
    }
}

/// An inspected snapshot selected explicitly by the user; there is no implicit first artifact.
@MainActor
private final class PackageArtifactDetailsController: FormTableController {
    private let artifact: PackageArtifact
    private var installing = false
    private var installHandle: TaskHandle?
    private var installRequestID: String?
    private var cursor = EventSeq.start
    private var finished = false
    private var status: String?
    private var logLines: [String] = []
    private weak var logPage: TaskLogController?

    private var incompatibleArchitecture: Bool {
        artifact.compatibility == "incompatibleArchitecture"
    }

    private var compatibilityText: String {
        switch artifact.compatibility {
        case "incompatibleArchitecture":
            String(localized: "This package does not match the current installation architecture.")
        case "architectureMatches; dependencies and conflicts decided by installer":
            String(localized: "Architecture matches. The installer decides dependencies and conflicts.")
        default:
            String(localized: "Unavailable")
        }
    }

    init(artifact: PackageArtifact) {
        self.artifact = artifact
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = artifact.filename
        navigationItem.largeTitleDisplayMode = .never
        updateRows()
    }

    @objc private dynamic func updateRows() {
        navigationController?.isModalInPresentation = installing
        navigationItem.hidesBackButton = installing
        var sections = [FormSection("package", rows: [
            .value("id", title: String(localized: "Package"), detail: artifact.packageID, style: .stacked),
            .value("version", title: String(localized: "Version"), detail: artifact.version),
            .value("architecture", title: String(localized: "Architecture"), detail: artifact.architecture),
            .value("size", title: String(localized: "Size"), detail: ByteCountFormatter.string(fromByteCount: artifact.byteCount, countStyle: .file)),
            .value("source", title: String(localized: "Source"), detail: artifact.sourceCategory),
            .value("created", title: String(localized: "Created"), detail: artifact.createdAt.formatted(), style: .stacked),
            .value("digest", title: String(localized: "SHA-256"), detail: artifact.digest, style: .stacked, detailLines: 0, copyText: artifact.digest),
        ])]
        sections.append(FormSection("compatibility", footer: String(localized: "The backend provides no authoritative installation plan, dependency resolution preview, or batch transaction. These are static package details, not an execution plan."), rows: [
            .value("installationArchitecture", title: String(localized: "Current Installation Architecture"), detail: artifact.installationArchitecture ?? String(localized: "Unavailable"), style: .stacked),
            .value("compatibility", title: String(localized: "Compatibility"), detail: compatibilityText, style: .stacked, detailLines: 0),
        ]))
        sections.append(FormSection("control", header: String(localized: "Package Fields"), rows: artifact.fields.keys.sorted().map { key in
            .value("field.\(key)", title: key, detail: artifact.fields[key], style: .stacked, detailLines: 0)
        }))
        sections.append(FormSection("contents", rows: [
            .value("scripts", title: String(localized: "Maintainer Scripts"), detail: artifact.maintainerScripts.joined(separator: "\n"), style: .stacked, detailLines: 0),
            .action("files", title: String(localized: "Package Files")) { [weak self] in
                guard let self else { return }
                let page = TaskLogController(lines: artifact.packageFiles)
                page.title = String(localized: "Package Files")
                navigationController?.pushViewController(page, animated: true)
            },
        ]))
        let action = installRequestID == nil ? String(localized: "Install Package") : String(localized: "Resume Installation Tracking")
        sections.append(FormSection("install", footer: String(localized: "This installs only the inspected package and may run its maintainer scripts. Installation does not verify runtime behavior."), rows: [
            .action("install", title: action, enabled: artifact.available && !incompatibleArchitecture && !installing && !finished) { [weak self] in self?.confirmInstall() },
        ]))
        if !artifact.available { sections.append(FormSection("unavailable", rows: [.value("unavailable", title: String(localized: "Unavailable"))])) }
        if let status { sections.append(FormSection("status", rows: [.value("status", title: status, style: .stacked, textLines: 0)])) }
        if !logLines.isEmpty {
            sections.append(FormSection("log", rows: [.action("log", title: String(localized: "Installation Log")) { [weak self] in
                guard let self else { return }
                let page = TaskLogController(lines: logLines)
                page.title = String(localized: "Installation Log")
                logPage = page
                navigationController?.pushViewController(page, animated: true)
            }]))
        }
        apply(sections)
    }

    @objc private dynamic func confirmInstall() {
        guard !installing, !finished, artifact.available, !incompatibleArchitecture else { return }
        if installRequestID != nil { install(); return }
        let message = "\(artifact.filename)\n\(artifact.packageID)\n\(artifact.version) — \(artifact.architecture)\n\(artifact.digest)\n\n" + String(localized: "Only this package will be installed. Its maintainer scripts may run. This does not verify runtime behavior.")
        presentConfirmation(title: "Install This Package?", message: "\(message)", confirmTitle: "Install") { [weak self] in
            guard let self else { return }
            if installRequestID == nil { installRequestID = UUID().uuidString.lowercased() }
            install()
        }
    }

    @objc private dynamic func install() {
        guard !installing, !finished, artifact.available, !incompatibleArchitecture, let token = installRequestID else { return }
        installing = true
        status = String(localized: "Installing Package…")
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            defer { installing = false; updateRows() }
            do {
                let handle: TaskHandle
                if let existing = installHandle {
                    handle = existing
                } else {
                    handle = try await ApelinService.app.send(InstallPackageRequest(artifactID: artifact.artifactID, digest: artifact.digest, requestID: token))
                    installHandle = handle
                }
                var terminal: TaskState?
                var failure: String?
                while terminal == nil {
                    let batch = try await ApelinService.app.attach(handle, afterSeq: cursor)
                    for event in batch.events where event.seq > cursor {
                        cursor = event.seq
                        let line = event.payload?["line"]?.stringValue ?? event.payload?["text"]?.stringValue ?? event.payload?["message"]?.stringValue
                        if let line {
                            logLines.append(line)
                        } else if event.kind == "conflict" || event.kind == "result", let payload = event.payload {
                            let data = try JSONCoding.encoder(pretty: true).encode(payload)
                            logLines.append(String(decoding: data, as: UTF8.self))
                        }
                        if event.kind == TaskEvent.stateKind { failure = event.payload?["message"]?.stringValue }
                    }
                    logPage?.update(logLines)
                    cursor = max(cursor, batch.lastSeq)
                    status = batch.state == .waitingForApproval ? String(localized: "Waiting") : String(localized: "Installing Package…")
                    updateRows()
                    if batch.finished {
                        terminal = batch.state
                        break
                    }
                }
                if let terminal {
                    finished = true
                    status = terminal == .succeeded
                        ? String(localized: "Package installed. Runtime behavior has not been verified.")
                        : failure ?? String(localized: "Installation did not succeed. Check the installation log.")
                } else {
                    status = String(localized: "Installation tracking ended without a final result. Resume tracking to check the existing task; do not install it again.")
                }
            } catch {
                status = error.readableMessage
                presentNotice(title: "Unable to Complete Installation Tracking", message: error.readableMessage)
            }
        }
    }
}
