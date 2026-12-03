import ProjectDescription
import Foundation

let ghosttyDebugXCFrameworkRelativePath = "Dependencies/GhosttyKit.Debug.xcframework"
let ghosttyReleaseXCFrameworkRelativePath = "Dependencies/GhosttyKit.Release.xcframework"
let environment = ProcessInfo.processInfo.environment

// These values are materialized in the generated, gitignored Release scheme
// and inherited by Toastty's child processes. Keep this list limited to
// non-secret runtime configuration that intentionally escapes worktree state
// isolation; build credentials must never be added here.
let localReleaseRuntimeEnvironmentKeys = [
    (
        manifestKey: "TUIST_TOASTTY_TERMINAL_PROFILES_PATH",
        runtimeKey: "TOASTTY_TERMINAL_PROFILES_PATH"
    ),
]

func resolvedLocalReleaseRuntimeEnvironmentVariables() -> [String: EnvironmentVariable] {
    var resolvedVariables: [String: EnvironmentVariable] = [:]

    for forwarding in localReleaseRuntimeEnvironmentKeys {
        guard let rawValue = environment[forwarding.manifestKey] else { continue }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty == false else {
            fatalError("\(forwarding.manifestKey) must not be empty when set at `tuist generate` time.")
        }
        guard value.contains("$") == false else {
            fatalError("\(forwarding.manifestKey) must not contain '$' because Xcode expands scheme values.")
        }
        guard resolvedVariables[forwarding.runtimeKey] == nil else {
            fatalError("Duplicate local Release runtime key: \(forwarding.runtimeKey)")
        }
        resolvedVariables[forwarding.runtimeKey] = .environmentVariable(
            value: value,
            isEnabled: true
        )
    }

    return resolvedVariables
}

// Report invalid inputs without a Swift trap so Tuist includes the diagnostic.
func failManifestInput(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

// Fail fast if both the manifest-visible and compatibility env names are set
// but disagree, so release metadata cannot silently drift during generation.
func resolvedManifestEnvironmentValue(
    manifestKey: String,
    compatibilityKey: String,
    defaultValue: String
) -> String {
    let manifestValue = environment[manifestKey]
    let compatibilityValue = environment[compatibilityKey]

    if let manifestValue, manifestValue.isEmpty {
        failManifestInput("\(manifestKey) must not be empty when set at `tuist generate` time.")
    }
    if let compatibilityValue, compatibilityValue.isEmpty {
        failManifestInput("\(compatibilityKey) must not be empty when set at `tuist generate` time.")
    }
    if
        let manifestValue,
        let compatibilityValue,
        manifestValue != compatibilityValue
    {
        failManifestInput("\(manifestKey) and \(compatibilityKey) must match when both are set at `tuist generate` time.")
    }

    return manifestValue ?? compatibilityValue ?? defaultValue
}

func resolvedOptionalManifestEnvironmentValue(
    manifestKey: String,
    compatibilityKey: String
) -> String {
    let manifestValue = environment[manifestKey]
    let compatibilityValue = environment[compatibilityKey]

    if let manifestValue, manifestValue.isEmpty {
        failManifestInput("\(manifestKey) must not be empty when set at `tuist generate` time.")
    }
    if let compatibilityValue, compatibilityValue.isEmpty {
        failManifestInput("\(compatibilityKey) must not be empty when set at `tuist generate` time.")
    }
    if
        let manifestValue,
        let compatibilityValue,
        manifestValue != compatibilityValue
    {
        failManifestInput("\(manifestKey) and \(compatibilityKey) must match when both are set at `tuist generate` time.")
    }

    return manifestValue ?? compatibilityValue ?? ""
}

// Tuist manifest evaluation reliably exposes TUIST_* variables. Keep the plain
// TOASTTY_* names as a compatibility fallback for contexts where they still pass through.
let marketingVersion = resolvedManifestEnvironmentValue(
    manifestKey: "TUIST_TOASTTY_VERSION",
    compatibilityKey: "TOASTTY_VERSION",
    defaultValue: "0.1.0"
)
let buildNumber = resolvedManifestEnvironmentValue(
    manifestKey: "TUIST_TOASTTY_BUILD_NUMBER",
    compatibilityKey: "TOASTTY_BUILD_NUMBER",
    defaultValue: "1"
)
let diagnosticsUploadEndpoint = resolvedOptionalManifestEnvironmentValue(
    manifestKey: "TUIST_TOASTTY_DIAGNOSTICS_ENDPOINT",
    compatibilityKey: "TOASTTY_DIAGNOSTICS_ENDPOINT"
)
let diagnosticsUploadKey = resolvedOptionalManifestEnvironmentValue(
    manifestKey: "TUIST_TOASTTY_DIAGNOSTICS_UPLOAD_KEY",
    compatibilityKey: "TOASTTY_DIAGNOSTICS_UPLOAD_KEY"
)
// These toggles are consumed by this manifest, not by Tuist itself.
let distributionSigning = environment["TUIST_DISTRIBUTION_SIGNING"] == "1"
let disablePushValue = environment["TUIST_TOASTTY_DISABLE_PUSH"] ?? ""
guard ["", "0", "1"].contains(disablePushValue) else {
    failManifestInput("TUIST_TOASTTY_DISABLE_PUSH must be 0 or 1 when set.")
}
let disablePush = disablePushValue == "1"
if disablePush && distributionSigning {
    failManifestInput("Distribution builds cannot disable push. Configure the production push relay instead.")
}
// An explicit test-build opt-out takes precedence over settings injected by sv.
// Keep the previous no-push plist shape for runtime readers.
let defaultPushRelayID = "toastty-push-dev-v1"
let defaultPushAPNsEnvironment = "development"
let pushRelayURL = disablePush ? "" : resolvedOptionalManifestEnvironmentValue(
    manifestKey: "TUIST_TOASTTY_PUSH_RELAY_URL", compatibilityKey: "TOASTTY_PUSH_RELAY_URL"
)
let pushRelayID = disablePush ? defaultPushRelayID : resolvedManifestEnvironmentValue(
    manifestKey: "TUIST_TOASTTY_PUSH_RELAY_ID", compatibilityKey: "TOASTTY_PUSH_RELAY_ID", defaultValue: defaultPushRelayID
)
let pushAPNsEnvironment = disablePush ? defaultPushAPNsEnvironment : resolvedManifestEnvironmentValue(
    manifestKey: "TUIST_TOASTTY_PUSH_APNS_ENVIRONMENT", compatibilityKey: "TOASTTY_PUSH_APNS_ENVIRONMENT", defaultValue: defaultPushAPNsEnvironment
)
if !disablePush {
    guard !pushRelayURL.isEmpty else {
        failManifestInput("Configure the Mac push relay with TUIST_TOASTTY_PUSH_RELAY_URL and matching relay ID/environment. Use `sv exec -- tuist generate --no-open` to load stored settings, or set TUIST_TOASTTY_DISABLE_PUSH=1 for an intentional no-push build.")
    }
    // Mirror RemotePushConfiguration's runtime checks; values it rejects disable push silently.
    guard pushRelayURL.utf8.count <= 512, let url = URL(string: pushRelayURL), url.scheme == "https", url.host?.isEmpty == false,
          url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
          url.path.isEmpty || url.path == "/" else {
        failManifestInput("TUIST_TOASTTY_PUSH_RELAY_URL must be an HTTPS origin.")
    }
    guard pushRelayID.utf8.count <= 128,
          pushRelayID.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
        failManifestInput("TUIST_TOASTTY_PUSH_RELAY_ID may contain only letters, digits, '.', '_', and '-' (128 bytes max).")
    }
    guard (pushAPNsEnvironment == "development" && pushRelayID == "toastty-push-dev-v1")
        || (pushAPNsEnvironment == "production" && pushRelayID != "toastty-push-dev-v1") else {
        failManifestInput("Push relay identity and APNs environment must select the same deployment.")
    }
}
let sparkleFeedURL = "https://updates.toastty.dev/appcast.xml"
let sparklePublicEDKey = "TmgFEcjPjqplsktNMX2rJSj+2YjJyVX5UvGMvSBHjlM="
let ghosttyMacOSSliceDirectoryCandidates = [
    "macos-arm64_x86_64",
    "macos-arm64",
    "macos-x86_64",
]
let ghosttyStaticLibraryFilenameCandidates = [
    "libghostty-internal.a",
    "libghostty.a",
    "libghostty-fat.a",
    "ghostty-internal.a",
]
let ghosttyIntegrationDisabled = {
    // Tuist manifest evaluation reliably exposes TUIST_* env vars; keep TOASTTY_* as best-effort compatibility.
    return environment["TUIST_DISABLE_GHOSTTY"] == "1"
        || environment["TOASTTY_DISABLE_GHOSTTY"] == "1"
}()
let manifestRootPath = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .path
let workingDirectoryRootPath = FileManager.default.currentDirectoryPath
func ghosttyPathExists(relativePath: String) -> Bool {
    let candidatePaths = [
        "\(manifestRootPath)/\(relativePath)",
        "\(workingDirectoryRootPath)/\(relativePath)",
    ]

    return candidatePaths.contains { FileManager.default.fileExists(atPath: $0) }
}

struct GhosttyLibrarySelection {
    let sliceRelativePath: String
    let libraryRelativePath: String
}

func resolveGhosttyLibrarySelection(xcframeworkRelativePath: String) -> GhosttyLibrarySelection? {
    for sliceDirectory in ghosttyMacOSSliceDirectoryCandidates {
        let sliceRelativePath = "\(xcframeworkRelativePath)/\(sliceDirectory)"
        let moduleMapRelativePath = "\(sliceRelativePath)/Headers/module.modulemap"

        guard ghosttyPathExists(relativePath: moduleMapRelativePath) else {
            continue
        }

        for libraryFilename in ghosttyStaticLibraryFilenameCandidates {
            let libraryRelativePath = "\(sliceRelativePath)/\(libraryFilename)"
            if ghosttyPathExists(relativePath: libraryRelativePath) {
                return GhosttyLibrarySelection(
                    sliceRelativePath: sliceRelativePath,
                    libraryRelativePath: libraryRelativePath
                )
            }
        }
    }

    return nil
}

let ghosttyDebugVariantSelection = resolveGhosttyLibrarySelection(
    xcframeworkRelativePath: ghosttyDebugXCFrameworkRelativePath
)
let ghosttyReleaseVariantSelection = resolveGhosttyLibrarySelection(
    xcframeworkRelativePath: ghosttyReleaseXCFrameworkRelativePath
)
let ghosttyDebugSelection = ghosttyDebugVariantSelection ?? ghosttyReleaseVariantSelection
let ghosttyReleaseSelection = ghosttyReleaseVariantSelection ?? ghosttyDebugVariantSelection
let hasGhosttyXCFrameworkArtifact = ghosttyDebugSelection != nil && ghosttyReleaseSelection != nil
let hasGhosttyXCFramework = hasGhosttyXCFrameworkArtifact && !ghosttyIntegrationDisabled
let debugFishShellPath = [
    "/opt/homebrew/bin/fish",
    "/usr/local/bin/fish",
].first(where: { FileManager.default.fileExists(atPath: $0) }) ?? "/path/to/fish"
var localReleaseRunEnvironmentVariables: [String: EnvironmentVariable] = [
    "TOASTTY_DEV_WORKTREE_ROOT": .environmentVariable(value: "$(SRCROOT)", isEnabled: true),
    "TOASTTY_DEBUG_LOGIN_SHELL": .environmentVariable(value: debugFishShellPath, isEnabled: false),
]
for (key, value) in resolvedLocalReleaseRuntimeEnvironmentVariables() {
    guard localReleaseRunEnvironmentVariables[key] == nil else {
        fatalError("Local Release runtime key conflicts with an isolated scheme value: \(key)")
    }
    localReleaseRunEnvironmentVariables[key] = value
}

func applyGhosttyVariantModuleSettings(
    configurationName: String,
    sliceRelativePath: String,
    settings: inout SettingsDictionary
) {
    let headersPath = "$(SRCROOT)/\(sliceRelativePath)/Headers"
    let moduleMapPath = "\(headersPath)/module.modulemap"

    settings["HEADER_SEARCH_PATHS[config=\(configurationName)]"] = .array([
        "$(inherited)",
        headersPath,
    ])
    settings["OTHER_SWIFT_FLAGS[config=\(configurationName)]"] = .array([
        "$(inherited)",
        "-Xcc",
        "-fmodule-map-file=\(moduleMapPath)",
    ])
}

func applyGhosttyVariantLinkSettings(
    configurationName: String,
    sliceRelativePath: String,
    libraryRelativePath: String,
    settings: inout SettingsDictionary
) {
    applyGhosttyVariantModuleSettings(
        configurationName: configurationName,
        sliceRelativePath: sliceRelativePath,
        settings: &settings
    )

    let libraryPath = "$(SRCROOT)/\(libraryRelativePath)"
    settings["OTHER_LDFLAGS[config=\(configurationName)]"] = .array([
        "$(inherited)",
        libraryPath,
    ])
}

var appDependencies: [TargetDependency] = [
    .target(name: "CodexReconciliation"),
    .target(name: "ConversationUI"),
    .target(name: "CoreState"),
    .target(name: "RemoteProtocol"),
    .target(name: "toastty"),
    .target(name: "toastty-agent-shim"),
    .external(name: "Sparkle"),
]

let bundleToasttyHelpersScript = """
set -euo pipefail

helpers_dir="${CODESIGNING_FOLDER_PATH}/Contents/Helpers"
mkdir -p "$helpers_dir"

sign_helper_if_needed() {
  local helper_path="$1"

  if [[ "${CODE_SIGNING_ALLOWED:-NO}" != "YES" ]]; then
    return
  fi

  local sign_identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
  if [[ -z "$sign_identity" ]]; then
    sign_identity="${CODE_SIGN_IDENTITY:-}"
  fi
  if [[ -z "$sign_identity" || "$sign_identity" == "Don't Code Sign" ]]; then
    return
  fi

  /usr/bin/codesign --force --sign "$sign_identity" --timestamp=none "$helper_path"
}

copy_helper() {
  local label="$1"
  local destination_name="$2"
  shift 2

  local source_path=""
  local source_name
  for source_name in "$@"; do
    local candidate="${BUILT_PRODUCTS_DIR}/${source_name}"
    if [[ -x "$candidate" ]]; then
      source_path="$candidate"
      break
    fi
  done

  if [[ -z "$source_path" ]]; then
    echo "error: expected built ${label} at one of:" >&2
    for source_name in "$@"; do
      echo "  ${BUILT_PRODUCTS_DIR}/${source_name}" >&2
    done
    exit 1
  fi

  local destination_path="${helpers_dir}/${destination_name}"
  chmod 755 "$source_path"
  sign_helper_if_needed "$source_path"
  rm -f "$destination_path"
  ditto "$source_path" "$destination_path"
  chmod 755 "$destination_path"
}

copy_helper "Toastty CLI" "toastty" "toastty"
copy_helper "agent shim" "toastty-agent-shim" "toastty-agent-shim" "toastty_agent_shim"
"""

var appTestTargetSettingsBase: SettingsDictionary = [
    "CODE_SIGNING_ALLOWED": "YES",
]
// Apple Development signing is required for UNUserNotificationCenter — macOS won't
// register unsigned or ad-hoc signed apps in the Notifications preferences pane.
// The project-level CODE_SIGNING_ALLOWED=NO is intentional for framework/test targets;
// we override it here for the app target only.
// Set TUIST_DEVELOPMENT_TEAM env var at `tuist generate` time for Apple Development
// signing (required for UNUserNotificationCenter). Falls back to ad-hoc when unset.
let developmentTeam = environment["TUIST_DEVELOPMENT_TEAM"]
if distributionSigning && developmentTeam == nil {
    fatalError("TUIST_DISTRIBUTION_SIGNING=1 requires TUIST_DEVELOPMENT_TEAM to be set at `tuist generate` time.")
}

var appTargetSettingsBase: SettingsDictionary = [
    "CODE_SIGNING_ALLOWED": "YES",
    // Child processes launched from Toastty inherit the host app's TCC identity
    // for terminal-style prompts, so the app bundle needs explicit camera/mic
    // entitlements in addition to the usage descriptions below.
    "CODE_SIGN_ENTITLEMENTS": "Tuist/Toastty.entitlements",
    "MARKETING_VERSION": SettingValue(stringLiteral: marketingVersion),
    "CURRENT_PROJECT_VERSION": SettingValue(stringLiteral: buildNumber),
    "ENABLE_HARDENED_RUNTIME[config=Debug]": "NO",
    "ENABLE_HARDENED_RUNTIME[config=Release]": distributionSigning ? "YES" : "NO",
    // Keep the Swift module name as "ToasttyApp" even though the product is "Toastty",
    // so @testable import ToasttyApp and the struct ToasttyApp: App name stay consistent.
    "PRODUCT_MODULE_NAME": "ToasttyApp",
]
if let developmentTeam {
    appTargetSettingsBase["DEVELOPMENT_TEAM"] = SettingValue(stringLiteral: developmentTeam)
    appTargetSettingsBase["CODE_SIGN_IDENTITY[config=Debug]"] = "Apple Development"
    appTargetSettingsBase["CODE_SIGN_STYLE[config=Debug]"] = "Automatic"
    if distributionSigning {
        appTargetSettingsBase["CODE_SIGN_IDENTITY[config=Release]"] = "Developer ID Application"
        appTargetSettingsBase["CODE_SIGN_STYLE[config=Release]"] = "Manual"
        appTargetSettingsBase["PROVISIONING_PROFILE_SPECIFIER[config=Release]"] = ""
    } else {
        appTargetSettingsBase["CODE_SIGN_IDENTITY[config=Release]"] = "Apple Development"
        appTargetSettingsBase["CODE_SIGN_STYLE[config=Release]"] = "Automatic"
    }

    appTestTargetSettingsBase["DEVELOPMENT_TEAM"] = SettingValue(stringLiteral: developmentTeam)
    appTestTargetSettingsBase["CODE_SIGN_IDENTITY[config=Debug]"] = "Apple Development"
    appTestTargetSettingsBase["CODE_SIGN_STYLE[config=Debug]"] = "Automatic"
    appTestTargetSettingsBase["CODE_SIGN_IDENTITY[config=Release]"] = "Apple Development"
    appTestTargetSettingsBase["CODE_SIGN_STYLE[config=Release]"] = "Automatic"
} else {
    appTargetSettingsBase["CODE_SIGN_IDENTITY"] = "-"
    appTestTargetSettingsBase["CODE_SIGN_IDENTITY"] = "-"
}
var appTestDependencies: [TargetDependency] = [
    .target(name: "ToasttyApp"),
    .target(name: "CodexReconciliation"),
    .target(name: "ConversationUI"),
    .target(name: "CoreState"),
    .target(name: "RemoteProtocol"),
]

if hasGhosttyXCFramework {
    if
        let ghosttyDebugSelection,
        let ghosttyReleaseSelection
    {
        // Tuist validates dependency paths during manifest loading, so selecting
        // config-specific artifacts is handled through per-config linker/module-map settings.
        applyGhosttyVariantLinkSettings(
            configurationName: "Debug",
            sliceRelativePath: ghosttyDebugSelection.sliceRelativePath,
            libraryRelativePath: ghosttyDebugSelection.libraryRelativePath,
            settings: &appTargetSettingsBase
        )
        applyGhosttyVariantLinkSettings(
            configurationName: "Release",
            sliceRelativePath: ghosttyReleaseSelection.sliceRelativePath,
            libraryRelativePath: ghosttyReleaseSelection.libraryRelativePath,
            settings: &appTargetSettingsBase
        )
        applyGhosttyVariantLinkSettings(
            configurationName: "Debug",
            sliceRelativePath: ghosttyDebugSelection.sliceRelativePath,
            libraryRelativePath: ghosttyDebugSelection.libraryRelativePath,
            settings: &appTestTargetSettingsBase
        )
        applyGhosttyVariantLinkSettings(
            configurationName: "Release",
            sliceRelativePath: ghosttyReleaseSelection.sliceRelativePath,
            libraryRelativePath: ghosttyReleaseSelection.libraryRelativePath,
            settings: &appTestTargetSettingsBase
        )
    }
    appTargetSettingsBase["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "$(inherited) TOASTTY_HAS_GHOSTTY_KIT"
    appTestTargetSettingsBase["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "$(inherited) TOASTTY_HAS_GHOSTTY_KIT"
    // Ghostty's static archive includes C++ objects and macOS text-input symbols.
    appTargetSettingsBase["OTHER_LDFLAGS"] = .array([
        "$(inherited)",
        "-lc++",
        "-framework",
        "Carbon",
    ])
    appTestTargetSettingsBase["OTHER_LDFLAGS"] = .array([
        "$(inherited)",
        "-lc++",
        "-framework",
        "Carbon",
    ])
    appTestTargetSettingsBase["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "$(inherited) TOASTTY_HAS_GHOSTTY_KIT"
} else if ghosttyIntegrationDisabled {
    // Record the explicit fallback request in the generated test target so
    // direct xcodebuild runs satisfy the same coverage contract as check.sh.
    appTestTargetSettingsBase["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "$(inherited) TOASTTY_EXPLICIT_GHOSTTY_TEST_FALLBACK"
}

let appTargetSettings: Settings = .settings(base: appTargetSettingsBase)
let appTestTargetSettings: Settings = .settings(base: appTestTargetSettingsBase)
let cliTargetSettings: Settings = .settings(
    base: [
        "CREATE_INFOPLIST_SECTION_IN_BINARY": "YES",
        "TOASTTY_DIAGNOSTICS_UPLOAD_ENDPOINT": SettingValue(stringLiteral: diagnosticsUploadEndpoint),
        "TOASTTY_DIAGNOSTICS_UPLOAD_KEY": SettingValue(stringLiteral: diagnosticsUploadKey),
    ]
)

let project = Project(
    name: "toastty",
    settings: .settings(
        base: [
            "CODE_SIGNING_ALLOWED": "NO",
            "SWIFT_VERSION": "6.0",
        ]
    ),
    targets: [
        .target(
            name: "ToasttyApp",
            destinations: .macOS,
            product: .app,
            productName: "Toastty",
            bundleId: "com.GiantThings.toastty",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .extendingDefault(with: [
                "CFBundleShortVersionString": .string("$(MARKETING_VERSION)"),
                "CFBundleVersion": .string("$(CURRENT_PROJECT_VERSION)"),
                "LSApplicationCategoryType": .string("public.app-category.developer-tools"),
                "LSMinimumSystemVersion": .string("14.0"),
                "NSCameraUsageDescription": .string("A program running within Toastty would like to use the camera."),
                "NSHumanReadableCopyright": .string("Copyright © 2026 Vishal Kapur. All rights reserved."),
                "NSMicrophoneUsageDescription": .string("Toastty uses your microphone for coordinator dictation. Programs running inside Toastty may also request access."),
                "ToasttyPushRelayURL": .string(pushRelayURL),
                "ToasttyPushRelayID": .string(pushRelayID),
                "ToasttyPushAPNsEnvironment": .string(pushAPNsEnvironment),
                "SUFeedURL": .string(sparkleFeedURL),
                "SUPublicEDKey": .string(sparklePublicEDKey),
            ]),
            sources: ["Sources/App/**"],
            resources: [
                .glob(
                    pattern: "Sources/App/Resources/**",
                    excluding: [
                        "Sources/App/Resources/Setup/**",
                        "Sources/App/Resources/WebPanels/**",
                        "Sources/App/Resources/RemoteWebClient/**",
                    ]
                ),
                .folderReference(path: "Sources/App/Resources/Setup"),
                .folderReference(path: "Sources/App/Resources/WebPanels"),
                .folderReference(path: "Sources/App/Resources/RemoteWebClient"),
                "docs/keyboard-shortcuts.md",
            ],
            copyFiles: [
                .resources(
                    name: "Bundle Toastty Agent Plugin Marketplace",
                    subpath: "ToasttyAgentPluginBundle/.agents/plugins",
                    files: [".agents/plugins/marketplace.json"]
                ),
                .resources(
                    name: "Bundle Toastty Agent Plugin",
                    subpath: "ToasttyAgentPluginBundle/plugins",
                    files: [.folderReference(path: "plugins/toastty")]
                ),
            ],
            scripts: [
                .post(
                    script: bundleToasttyHelpersScript,
                    name: "Bundle Toastty Helper Executables",
                    basedOnDependencyAnalysis: false
                ),
            ],
            dependencies: appDependencies,
            settings: appTargetSettings
        ),
        .target(
            name: "CodexReconciliation",
            destinations: .macOS,
            product: .staticFramework,
            bundleId: "com.GiantThings.toastty.codex-reconciliation",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Sources/CodexReconciliation/**"]
        ),
        .target(
            name: "RemoteProtocol",
            destinations: .macOS,
            product: .staticFramework,
            bundleId: "com.GiantThings.toastty.remote-protocol",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Sources/RemoteProtocol/**"]
        ),
        // The conversation renderer, which the iOS graph also builds.
        .target(
            name: "ConversationUI",
            destinations: .macOS,
            product: .staticFramework,
            bundleId: "com.GiantThings.toastty.conversation-ui",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Sources/ConversationUI/**"],
            dependencies: [.target(name: "RemoteProtocol")]
        ),
        .target(
            name: "CoreState",
            destinations: .macOS,
            product: .staticFramework,
            bundleId: "com.GiantThings.toastty.core",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Sources/Core/**"],
            dependencies: [
                .target(name: "RemoteProtocol"),
            ]
        ),
        .target(
            name: "ToasttyCLIKit",
            destinations: .macOS,
            product: .staticFramework,
            bundleId: "com.GiantThings.toastty.clikit",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Sources/CLIKit/**"],
            dependencies: [
                .target(name: "CoreState"),
                .target(name: "RemoteProtocol"),
            ]
        ),
        .target(
            name: "toastty",
            destinations: .macOS,
            product: .commandLineTool,
            bundleId: "com.GiantThings.toastty.cli",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .extendingDefault(with: [
                "ToasttyDiagnosticsEndpoint": .string("$(TOASTTY_DIAGNOSTICS_UPLOAD_ENDPOINT)"),
                "ToasttyDiagnosticsUploadKey": .string("$(TOASTTY_DIAGNOSTICS_UPLOAD_KEY)"),
            ]),
            sources: ["Sources/CLI/**"],
            dependencies: [
                .target(name: "ToasttyCLIKit"),
            ],
            settings: cliTargetSettings
        ),
        .target(
            name: "toastty-agent-shim",
            destinations: .macOS,
            product: .commandLineTool,
            bundleId: "com.GiantThings.toastty.agent-shim",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Sources/AgentShim/**"],
            dependencies: [
                .target(name: "CoreState"),
                .target(name: "RemoteProtocol"),
            ]
        ),
        .target(
            name: "CodexReconciliationTests",
            destinations: .macOS,
            product: .unitTests,
            bundleId: "com.GiantThings.toastty.codex-reconciliation.tests",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Tests/CodexReconciliation/**"],
            dependencies: [
                .target(name: "CodexReconciliation"),
            ]
        ),
        .target(
            name: "CoreStateTests",
            destinations: .macOS,
            product: .unitTests,
            bundleId: "com.GiantThings.toastty.core.tests",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Tests/Core/**"],
            dependencies: [
                .target(name: "CoreState"),
                .target(name: "RemoteProtocol"),
            ]
        ),
        .target(
            name: "ToasttyCLITests",
            destinations: .macOS,
            product: .unitTests,
            bundleId: "com.GiantThings.toastty.cli.tests",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Tests/CLI/**"],
            dependencies: [
                .target(name: "ToasttyCLIKit"),
                .target(name: "RemoteProtocol"),
            ]
        ),
        .target(
            name: "ToasttyAppTests",
            destinations: .macOS,
            product: .unitTests,
            bundleId: "com.GiantThings.toastty.app.tests",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: [
                "Tests/App/**",
                // Tests of shared ConversationUI rules, also compiled into
                // the iOS graph's ToasttyMobileAppTests.
                "Tests/ConversationUI/**",
                // Shared provider fixtures, also compiled into CoreStateTests.
                "Tests/Core/RemoteAccess/CodexRolloutFixtures.swift",
                "Tests/Core/RemoteAccess/ClaudeTranscriptFixtures.swift",
            ],
            dependencies: appTestDependencies,
            settings: appTestTargetSettings
        ),
    ],
    schemes: [
        .scheme(
            name: "ToasttyApp",
            buildAction: .buildAction(
                targets: [
                    .project(path: .relativeToRoot("."), target: "ToasttyApp"),
                    .project(path: .relativeToRoot("."), target: "toastty"),
                    .project(path: .relativeToRoot("."), target: "toastty-agent-shim"),
                ]
            ),
            testAction: .targets(
                [
                    .testableTarget(target: .target("CodexReconciliationTests")),
                    .testableTarget(target: .target("CoreStateTests")),
                    .testableTarget(target: .target("ToasttyCLITests")),
                    .testableTarget(target: .target("ToasttyAppTests")),
                ]
            ),
            runAction: .runAction(
                executable: .project(path: .relativeToRoot("."), target: "ToasttyApp"),
                arguments: .arguments(
                    environmentVariables: [
                        "TOASTTY_DEV_WORKTREE_ROOT": .environmentVariable(value: "$(SRCROOT)", isEnabled: true),
                        "TOASTTY_LOG_LEVEL": .environmentVariable(value: "debug", isEnabled: true),
                        "TOASTTY_DEBUG_LOGIN_SHELL": .environmentVariable(value: debugFishShellPath, isEnabled: false),
                        "TOASTTY_DEBUG_ALLOW_REAL_SHELL_INTEGRATION_INSTALL": .environmentVariable(value: "1", isEnabled: false),
                    ]
                )
            )
        ),
        .scheme(
            name: "ToasttyApp-Release",
            buildAction: .buildAction(
                targets: [
                    .project(path: .relativeToRoot("."), target: "ToasttyApp"),
                    .project(path: .relativeToRoot("."), target: "toastty"),
                    .project(path: .relativeToRoot("."), target: "toastty-agent-shim"),
                ]
            ),
            runAction: .runAction(
                configuration: .release,
                executable: .project(path: .relativeToRoot("."), target: "ToasttyApp"),
                arguments: .arguments(
                    environmentVariables: localReleaseRunEnvironmentVariables
                )
            ),
            archiveAction: .archiveAction(
                configuration: .release
            )
        ),
    ],
)
