import CoreState
import Foundation

enum AntigravityLaunchInstrumentation {
    struct Arguments {
        let executable: String
        var model: String?
        var conversationID: String?
        var prompt: String?
    }

    static func isExecutableArgument(_ value: String) -> Bool {
        value == "agy" || (value.hasPrefix("/") && URL(fileURLWithPath: value).lastPathComponent == "agy")
    }

    static func launchArguments(_ argv: [String]) -> Arguments? {
        guard let executable = argv.first, isExecutableArgument(executable) else { return nil }
        var result = Arguments(executable: executable)
        var arguments = argv.dropFirst().makeIterator()
        while let flag = arguments.next() {
            guard let value = arguments.next() else { return nil }
            switch flag {
            case "--model":
                guard result.model == nil, let variant = AntigravityTaskModel.variant(model: value, effort: nil) else {
                    return nil
                }
                result.model = variant
            case "--conversation":
                guard result.conversationID == nil, let id = UUID(uuidString: value) else { return nil }
                result.conversationID = id.uuidString.lowercased()
            case "--prompt-interactive":
                guard result.prompt == nil else { return nil }
                result.prompt = value
            default:
                return nil
            }
        }
        return result
    }

    static func prepare(
        argv: [String],
        cliExecutablePath: String,
        sessionID: String,
        workingDirectory: String?,
        fileManager: FileManager,
        artifactStore: ManagedAgentLaunchArtifactStore?,
        skillsIntegration: ClaudeSkillsLaunchConfiguration?,
        userSkillsRootPath: String?
    ) throws -> PreparedAgentLaunchCommand {
        guard let arguments = launchArguments(argv), let artifactStore else {
            throw AgentLaunchError.invalidLaunchOverride(
                parameter: "profile", message: "Toastty could not prepare a managed Antigravity launch"
            )
        }
        let artifacts = try artifactStore.makeDirectory(agent: .antigravity, sessionID: sessionID, lifetime: .agentProcess)
        let directory = artifacts.directoryURL
        do {
            guard let ownerURL = artifacts.ownerRecordURL else { throw CocoaError(.fileWriteUnknown) }
            // agy discovers .agents/plugins in each directory in its workspace.
            // Keep only the generated plugins in the additional directory.
            let overlay = customizationDirectory(in: directory)
            let pluginDirectory = overlay.appendingPathComponent(".agents/plugins", isDirectory: true)
            let shippedPlugin = try createPlugin(
                "toastty-managed", in: pluginDirectory, skillsRootPath: skillsIntegration?.skillsRootPath,
                fileManager: fileManager
            )
            if let userSkillsRootPath {
                _ = try createPlugin(
                    "toastty-managed-user", in: pluginDirectory, skillsRootPath: userSkillsRootPath,
                    fileManager: fileManager
                )
            }
            let tierReceipt = directory.appendingPathComponent("subscription")
            let hook = shippedPlugin.appendingPathComponent("scripts/toastty-hook")
            try fileManager.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
            try AgentLaunchInstrumentation.writeExecutableScript(
                hookScript(
                    cli: cliExecutablePath, sessionID: sessionID, tierReceipt: tierReceipt,
                    conversationReceipt: directory.appendingPathComponent("conversation"),
                    expectedConversationID: arguments.conversationID
                ),
                to: hook,
                fileManager: fileManager
            )
            let handlers = Dictionary(uniqueKeysWithValues: ["SessionStart", "PreInvocation", "Stop"].map {
                ($0, [["type": "command", "command": "./scripts/toastty-hook \($0)", "timeout": 5]])
            })
            try writeJSON(["toastty-task-lifecycle": handlers], to: shippedPlugin.appendingPathComponent("hooks.json"))

            let titleScript = directory.appendingPathComponent("toastty-title")
            try AgentLaunchInstrumentation.writeExecutableScript(
                titleCommand(cli: cliExecutablePath, sessionID: sessionID, tierReceipt: tierReceipt),
                to: titleScript,
                fileManager: fileManager
            )
            let settings = directory.appendingPathComponent("settings.json")
            var sessionSettings: [String: Any] = [
                "modelProvider": "",
                "useG1Credits": false,
                "title": ["type": "command", "command": quote(titleScript.path), "enabled": true],
            ]
            // agy asks whether to trust each folder it has not seen, and
            // every new task worktree is one. Trust the task's own folder
            // for this launch only; agy never saves --settings values.
            let trustedFolders = trustedWorkspaces(for: workingDirectory)
            if !trustedFolders.isEmpty {
                sessionSettings["trustedWorkspaces"] = trustedFolders
            }
            try writeJSON(sessionSettings, to: settings)

            let launcher = directory.appendingPathComponent("launch")
            try AgentLaunchInstrumentation.writeExecutableScript(
                launchScript(ownerURL: ownerURL),
                to: launcher,
                fileManager: fileManager
            )
            var prepared = ["/bin/sh", launcher.path, arguments.executable, "--settings", settings.path, "--add-dir", overlay.path]
            if let id = arguments.conversationID {
                prepared += ["--conversation", id]
            }
            if let model = arguments.model ?? (arguments.conversationID == nil
                ? AntigravityTaskModel.variant(model: nil, effort: nil) : nil) {
                prepared += ["--model", model]
            }
            if let prompt = arguments.prompt {
                // agy handles a standalone --help or --version before it
                // parses flag values. Keep a prompt with that text attached.
                prepared.append("\(Self.promptOptionPrefix)\(prompt)")
            }
            var environment: [String: String] = [:]
            if skillsIntegration != nil {
                environment[ToasttyLaunchContextEnvironment.skillsRootKey] = shippedPlugin.appendingPathComponent("skills").path
            }
            return PreparedAgentLaunchCommand(
                argv: prepared, environment: environment,
                artifacts: PreparedAgentLaunchArtifacts(
                    directory: artifacts, codexSessionLogURL: nil, cleanupPolicy: .retainAfterSessionStop
                )
            )
        } catch {
            artifactStore.removeAbandoned(artifacts)
            throw error
        }
    }

    static let promptOptionPrefix = "--prompt-interactive="

    static func customizationDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent("customizations", isDirectory: true)
    }

    /// The paths that agy can report for `workingDirectory`. agy names its
    /// folder by `PWD` when that names the folder, else by the path without
    /// links, and it matches trusted folders by that exact path. A trusted
    /// parent folder does not cover a folder inside it.
    static func trustedWorkspaces(for workingDirectory: String?) -> [String] {
        guard let workingDirectory, workingDirectory.hasPrefix("/") else { return [] }
        // `path` drops a trailing slash and keeps every name as written.
        let named = URL(fileURLWithPath: workingDirectory, isDirectory: true).path
        guard let resolved = realpath(named, nil) else { return [named] }
        defer { free(resolved) }
        let withoutLinks = String(cString: resolved)
        return withoutLinks == named ? [named] : [named, withoutLinks]
    }

    private static func createPlugin(
        _ name: String, in directory: URL, skillsRootPath: String?, fileManager: FileManager
    ) throws -> URL {
        let plugin = directory.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: plugin, withIntermediateDirectories: true)
        try writeJSON(["name": name, "version": "1.0.0"], to: plugin.appendingPathComponent("plugin.json"))
        if let skillsRootPath {
            try fileManager.copyItem(atPath: skillsRootPath, toPath: plugin.appendingPathComponent("skills").path)
        }
        return plugin
    }

    private static func writeJSON(_ object: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url, options: .atomic)
    }

    private static func quote(_ value: String) -> String {
        AgentLaunchInstrumentation.shellQuote(value)
    }

    private static func launchScript(ownerURL: URL) -> String {
        """
        #!/bin/sh
        set -eu
        umask 077
        printf '%s\\n' "$$" > \(quote(ownerURL.path))
        agy="$1"
        shift
        if [ "$agy" = agy ]; then
          agy=$(command -v agy) || agy="${HOME}/.local/bin/agy"
        fi
        if [ ! -x "$agy" ]; then
          printf '%s\\n' 'Toastty: Install Google Antigravity CLI (agy) to run this task.' >&2
          exit 1
        fi
        unset GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_GEMINI_BASE_URL AGY_ACCOUNT AGY_ADC_AUTH
        unset AGY_LLM_GATEWAY_URL AGY_LLM_GATEWAY_MODELS AGY_LLM_GATEWAY_EXTRA_MODELS
        unset GOOGLE_APPLICATION_CREDENTIALS GOOGLE_CLOUD_QUOTA_PROJECT GOOGLE_CLOUD_LOCATION
        settings="${HOME}/.gemini/antigravity-cli/settings.json"
        cloud_project=$(/usr/bin/plutil -extract gcp.project raw -o - "$settings" 2>/dev/null || :)
        if [ -n "$cloud_project" ]; then
          printf '%s\\n' 'Toastty: Antigravity tasks require personal Google AI subscription sign-in. This CLI profile is configured for Google Cloud.' >&2
          exit 1
        fi
        version=$("$agy" --version)
        if ! printf '%s\\n' "$version" | /usr/bin/awk -F. '
          /^[0-9]+\\.[0-9]+\\.[0-9]+$/ { ok = $1 > 1 || ($1 == 1 && ($2 > 5 || ($2 == 5 && $3 >= 26))) }
          END { exit !ok }
        '; then
          printf '%s\\n' 'Toastty: Google Antigravity tasks require agy 1.5.26 or later.' >&2
          exit 1
        fi
        unset TOASTTY_MANAGED_AGENT_SHIM_BYPASS
        exec "$agy" "$@"
        """
    }

    private static func hookScript(
        cli: String, sessionID: String, tierReceipt: URL, conversationReceipt: URL, expectedConversationID: String?
    ) -> String {
        let mismatch = #"{"terminationBehavior":"terminate","injectSteps":[{"errorMessage":{"userMessage":"Toastty could not confirm this Antigravity conversation."}}]}"#
        let rejected = #"{"terminationBehavior":"terminate","injectSteps":[{"errorMessage":{"userMessage":"Toastty requires an eligible personal Google AI Pro or Ultra subscription. Check your Antigravity sign-in and retry."}}]}"#
        let wrongModel = #"{"terminationBehavior":"terminate","injectSteps":[{"errorMessage":{"userMessage":"Toastty tasks require Gemini 4 Neon. Select it in Antigravity and retry."}}]}"#
        return """
        #!/bin/sh
        allow_hook() {
          case "$1" in Stop) printf '{"decision":""}\\n' ;; *) printf '{}\\n' ;; esac
        }
        if [ "${TOASTTY_SESSION_ID:-}" != \(quote(sessionID)) ]; then
          /bin/cat >/dev/null
          allow_hook "$1"
          exit 0
        fi
        payload=$(/bin/cat)
        extract() { printf '%s' "$payload" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        expected=\(quote(expectedConversationID ?? ""))
        if [ "$1" = SessionStart ] && [ -z "$expected" ]; then
          id=$(extract conversationId | /usr/bin/tr '[:upper:]' '[:lower:]')
          if printf '%s\\n' "$id" | /usr/bin/grep -Eq '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'; then
            # A later conversation in the same terminal cannot replace
            # the root UUID reported by SessionStart.
            (umask 077; set -C; printf '%s\\n' "$id" > \(quote(conversationReceipt.path))) 2>/dev/null || :
          fi
        fi
        if [ "$1" = PreInvocation ]; then
          if [ -z "$expected" ]; then
            expected=$(/bin/cat \(quote(conversationReceipt.path)) 2>/dev/null)
          fi
          id=$(extract conversationId | /usr/bin/tr '[:upper:]' '[:lower:]')
          if [ -z "$expected" ] || [ "$id" != "$expected" ]; then
            printf '%s\\n' \(quote(mismatch))
            exit 0
          fi
          # Give the native title command time to publish the signed-in tier
          # when agy starts the initial prompt during its first redraw.
          for attempt in 1 2 3 4 5 6 7 8 9 10; do
            [ -f \(quote(tierReceipt.path)) ] && break
            /bin/sleep 0.2
          done
          if [ ! -f \(quote(tierReceipt.path)) ]; then
            printf '%s\\n' \(quote(rejected))
            exit 0
          fi
          model=$(extract modelName | /usr/bin/tr '[:upper:]' '[:lower:]')
          case "$model" in
            gemini-4-neon|gemini-4-neon-low|gemini-4-neon-medium|gemini-4-neon-high|gemini-4-neon-xhigh|"gemini 4 neon ("*")") ;;
            *) printf '%s\\n' \(quote(wrongModel)); exit 0 ;;
          esac
        fi
        printf '%s' "$payload" | \(quote(cli)) session ingest-agent-event --source antigravity-hooks >/dev/null 2>&1
        allow_hook "$1"
        """
    }

    private static func titleCommand(cli: String, sessionID: String, tierReceipt: URL) -> String {
        """
        #!/bin/sh
        umask 077
        payload=$(/bin/cat)
        extract() { printf '%s' "$payload" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        if [ "${TOASTTY_SESSION_ID:-}" = \(quote(sessionID)) ]; then
          case "$(extract plan_tier)" in
            Pro|Ultra|"Google AI Pro"|"Google AI Ultra") : > \(quote(tierReceipt.path)) ;;
            *) /bin/rm -f \(quote(tierReceipt.path)) ;;
          esac
          printf '%s' "$payload" | \(quote(cli)) session ingest-agent-event --source antigravity-title >/dev/null 2>&1
        fi
        # Keep the user's existing terminal title behavior, including disabled
        # and missing commands. The native status line is left alone.
        user_settings="${HOME}/.gemini/antigravity-cli/settings.json"
        enabled=$(/usr/bin/plutil -extract title.enabled raw -o - "$user_settings" 2>/dev/null)
        case "$enabled" in false|0) exit 0 ;; esac
        command=$(/usr/bin/plutil -extract title.command raw -o - "$user_settings" 2>/dev/null)
        if [ -n "$command" ]; then
          printf '%s' "$payload" | /bin/sh -c "$command"
        fi
        """
    }
}
