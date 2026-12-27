extension BuiltInSkills {
    static let externalBuild = SkillDocument(
        name: "apelin-external-build",
        description: "Building a workspace with its own script, executable or shell command; configuring environment and artifact discovery through file_edit, importing existing packages, and installing exact registered snapshots.",
        body: """
        # Building a workspace

        A workspace keeps its repository's build system. Apelin can run its
        declared external command and collect packages; it does not rewrite
        the project as an internal build, compile, sign or package for it.
        Existing packages need no build: import them as described below.

        ## Declare the command
        Read apelin-project.json, then use file_edit to set its external object.
        There is no separate tool-profile configuration RPC. Keep projectID,
        kind and buildSystem unchanged; the UI build mode remains internal/external.
        Declare exactly one command mode:
        - Script: `"external": {"script":"Scripts/build.sh","interpreter":"sh","arguments":[]}`.
          script is project-relative. interpreter is sh (default), bash, zsh,
          python3 or perl. arguments is an optional array of at most 32 strings.
        - Executable: `"external": {"executable":"make","arguments":["package"]}`.
          A bare executable uses PATH; paths may be absolute or project-relative.
          Arguments stay separate argv elements, not shell syntax.
        - Shell: `"external": {"shellCommand":"make package && echo ready","shell":"sh"}`.
          shell defaults to sh. Put all shell syntax in shellCommand; no arguments
          or interpreter in this mode. Do not wrap executable arguments in shell syntax.
        Optional members are name, workingDirectory (project-relative, default .),
        environment (string map), inheritEnvironment (default true),
        useManagedEnvironment (default false), timeoutSeconds (1...86400),
        artifactDirectories (project-relative directories) and artifactPatterns
        (filename globs, default ["*.deb"]). interpreter is only for script;
        shell is only for shellCommand. The host validates the declaration.
        Do not put API keys, passwords, tokens or other secrets in environment,
        arguments or shellCommand. The legacy approval field externalJSON contains
        only sha256:<hex> of the complete sorted external declaration, not raw JSON
        or environment values. This binds configuration without saving those values
        into approval events; it is not a secret store. UI and AI-facing logs must
        not dump raw configuration: show environment names with values redacted.
        The displayed script/command is still literal, so never embed credentials
        in it. Build output can also expose secrets; do not print them.

        ## Environment and existing tools
        By default the command uses the external environment, not a mandatory
        Apelin toolchain/SDK binding. useManagedEnvironment opts into the prepared
        managed environment. Missing tools are a real blocker: inspect the
        declared command and reported environment, do not download anything
        without asking. Preserve an existing Theos or other repository workflow
        when its required tools are available; internal Objective-C limitations
        do not apply to an external command. Do not invent an internal build.
        A shell_run can diagnose the repository's own command; it does not register
        the resulting package or create an Apelin build record.

        apelin_project_build asks for approval of the complete external declaration
        in every mode, including command arguments, environment and working directory.
        The runner provides APELIN_BUILD_ID, APELIN_BOOTSTRAP,
        APELIN_ARCHITECTURE, APELIN_PREFIX (empty on roothide),
        APELIN_CONFIGURATION, APELIN_PROJECT_ROOT and APELIN_PACKAGE_DIR.
        The command runs as mobile without interactive input, in workingDirectory,
        and stdout/stderr become its build log. Inspect the repository before
        launching a Mac-only command. Use relative compiler paths or the runtime
        variables, never a resolved random jbroot path.

        ## Its first lines
        For a script using Apelin's build directories, fail before touching a path
        when a required variable is absent or empty:
        ```sh
        #!/bin/sh
        set -eu
        : "${APELIN_PACKAGE_DIR:?run this through apelin_project_build}"
        : "${APELIN_PROJECT_ROOT:?}" "${APELIN_BOOTSTRAP:?}" "${APELIN_ARCHITECTURE:?}"
        : "${APELIN_BUILD_ID:?}" "${TMPDIR:?}"
        : "${APELIN_PREFIX?}" # set, and empty on roothide
        stage="$(mktemp -d "${TMPDIR:?}stage.XXXXXX")"
        trap 'rm -rf -- "${stage:?}"' EXIT
        ```
        Every later remove, move or overwrite with a path variable checks it too
        (`${name:?}`). Never remove under APELIN_PREFIX alone. Sign every Mach-O
        before packaging (apelin-device-executables); the installer does not sign it.

        ## Collect or import packages
        apelin_project_build runs the declared command, checks its exit status,
        and discovers package outputs in APELIN_PACKAGE_DIR plus the declared
        artifactDirectories, using artifactPatterns. Read the returned diagnostics
        and artifact IDs/digests; do not assume a fixed filename or one package.
        Inspect every candidate before deciding which single package to install.
        For an existing .deb (user-provided or produced by the repository), use
        apelin_artifact_import with its current-project-relative path. No FD,
        absolute path or other project's path is accepted by the agent import tool.
        The host validates and snapshots its bytes and returns PackageArtifact:
        artifactID, digest, packageID/version/architecture, sourceCategory,
        optional buildID/projectID, metadata and available. Import does not
        install, claim a successful build, or manufacture debug symbols.
        apelin_artifact_list lists registered artifacts from every source by
        default; project optionally filters it. apelin_artifact_inspect checks
        a specific ID's metadata and availability, including historical and
        other projects' packages. Neither requires a current project build.

        ## Install and verify
        Pass the exact artifact ID and digest to apelin_package_install. Each
        installation asks for one-time approval of those exact bytes in every
        mode; a project packaging approval is not consent to another artifact.
        The host stages and verifies bytes before Irisin's single-package
        submitInstall. There is no authoritative installation plan, atomic batch,
        independent upgrade operation or dependency resolver exposed here.
        Sequential single-package calls are not a batch. Report backend failures
        honestly; never claim a planned operation or dependency resolution ran.
        Same-ID upgrades use that same install entry point; reserved/Essential
        package protections remain. Do not rename a package to bypass a refusal.
        apelin_package_list lists installation records, not available artifacts.
        Use apelin_package_remove only for a record marked removable.
        A build/install success is not a load or runtime test. Confirm a tweak
        with apelin_package_confirm_loaded only when its build has the marker
        `ApelinLoaded <APELIN_BUILD_ID>`; an imported package may have no marker
        or matching dSYM. Do not invent either. Write verified build/run/test
        instructions in AGENTS.md when setup works.

        ## Distribution
        apelin_package_publish and apelin_package_release still require actual
        release build records; an imported package is not a release build.
        Build release once per intended bootstrap and inspect diagnostics first.
        Do not infer that a command retargeted its output merely because a target
        was requested. Never rename a package to masquerade as another architecture.
        """,
    )
}
