import RemoteProtocol
import SwiftUI

struct ToasttySettingsView: View {
    let presentation: ToasttySettingsPresentation
    @Binding var diagnostics: ToasttyDiagnosticsState
    let onUnpair: @MainActor () async -> Void
    var coordinatorPreview: CoordinatorPreviewCache?
    @State private var isChangingPreview = false
    @State private var previewSettingFailed = false
    var pushController: ToasttyPushController? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var confirmsUnpair = false
    @State private var isUnpairing = false

    var body: some View {
        NavigationStack {
            List {
                connectionSection
                if let pushController, pushController.configuration != nil {
                    ToasttyNotificationSettingsSection(controller: pushController)
                }
                if let coordinatorPreview {
                    Section {
                        Toggle("Save Coordinator history on this iPhone", isOn: Binding(
                            get: { coordinatorPreview.enabled },
                            set: { enabled in
                                isChangingPreview = true
                                Task {
                                    previewSettingFailed = !(await coordinatorPreview.setEnabled(enabled))
                                    isChangingPreview = false
                                }
                            }
                        ))
                        .disabled(isChangingPreview)
                        .accessibilityIdentifier("toastty-mobile-coordinator-preview-opt-in")
                        if previewSettingFailed {
                            Text("Couldn’t update saved history. Unlock this iPhone and try again.")
                        }
                    } footer: {
                        Text("This iPhone may keep readable message text for up to 24 hours after your Mac last confirms the chat. While disconnected, it cannot tell if your Mac has revoked access.")
                    }
                }
                deviceSection
                diagnosticsSection
                aboutSection
            }
            .scrollContentBackground(.hidden)
            .background(ToasttyDesignTokens.background)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("toastty-mobile-settings-done")
                }
            }
        }
        .tint(ToasttyDesignTokens.amber)
        .presentationBackground(ToasttyDesignTokens.background)
        .alert("Unpair this iPhone?", isPresented: $confirmsUnpair) {
            Button("Cancel", role: .cancel) {}
            Button("Unpair", role: .destructive) {
                Task { @MainActor in
                    isUnpairing = true
                    await onUnpair()
                    isUnpairing = false
                }
            }
            .accessibilityIdentifier("toastty-mobile-confirm-unpair")
        } message: {
            Text("Toastty will try to revoke this device on your Mac, then remove its local credential. Pair again to reconnect.")
        }
        .accessibilityIdentifier("toastty-mobile-settings")
    }

    private var connectionSection: some View {
        Section("Connection") {
            settingsRow("Host", value: presentation.host, identifier: "host")
            settingsRow(
                "Tailnet reachability",
                value: presentation.reachability.accessibilityLabel,
                identifier: "reachability"
            )
            settingsRow("Protocol", value: presentation.protocolVersion, identifier: "protocol")
        }
    }

    private var deviceSection: some View {
        Section("This device") {
            settingsRow(
                "Name",
                value: presentation.device?.name ?? "Unavailable",
                identifier: "device-name"
            )
            settingsRow(
                "Scopes",
                value: scopeSummary,
                identifier: "device-scopes"
            )
            settingsRow(
                "Credential created",
                value: credentialCreatedSummary,
                identifier: "credential-created"
            )

            Text("Access is granted by the paired Mac. Reply availability is determined automatically for each active session.")
                .font(.footnote)
                .foregroundStyle(ToasttyDesignTokens.mutedText)
                .fixedSize(horizontal: false, vertical: true)

            Button(role: .destructive) {
                confirmsUnpair = true
            } label: {
                HStack {
                    if isUnpairing { ProgressView() }
                    Text(isUnpairing ? "Unpairing…" : "Unpair this iPhone")
                    Spacer(minLength: 0)
                }
            }
            .disabled(isUnpairing)
            .accessibilityIdentifier("toastty-mobile-unpair")
        }
    }

    private var diagnosticsSection: some View {
        Section("Diagnostics") {
            #if DEBUG
            if let trace = ToasttyComposerTrace.shared {
                ToasttyComposerTraceExport(trace: trace)
            } else {
                ToasttyPerformanceTraceControls()
            }
            #endif
            settingsRow(
                "Projection run",
                value: presentation.projectionRunID ?? "Waiting for snapshot",
                identifier: "projection-run"
            )
            settingsRow(
                "Latest projection generation",
                value: presentation.projectionGeneration.map(String.init) ?? "—",
                identifier: "projection-generation"
            )
            settingsRow(
                "Active cursor",
                value: presentation.activeConversationCursor.map(String.init) ?? "No conversation open",
                identifier: "active-cursor"
            )

            Label("Categorical connection diagnostics", systemImage: "hand.raised")
                .font(.subheadline)

            Text("This app run records fixed event names, times, and bounded push setup details. Registration numbers apply only to this run. Addresses, credentials, paths, titles, and transcript content are never included.")
                .font(.footnote)
                .foregroundStyle(ToasttyDesignTokens.mutedText)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(ToasttyDiagnosticCategory.allCases) { category in
                Toggle(
                    category.displayName,
                    isOn: systemLoggingBinding(for: category)
                )
                .accessibilityIdentifier(
                    "toastty-mobile-diagnostic-logging-\(category.rawValue)"
                )
            }

            Text("System logging is off by default. Enabled categories may appear in device diagnostic reports. Transcript logging is never available.")
                .font(.footnote)
                .foregroundStyle(ToasttyDesignTokens.mutedText)
                .fixedSize(horizontal: false, vertical: true)

            if diagnostics.connectionLog.isEmpty {
                Text("No connection events recorded this run.")
                    .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    .accessibilityIdentifier("toastty-mobile-diagnostics-empty")
            } else {
                ForEach(diagnostics.connectionLog.entries.reversed()) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.event.displayName)
                        if let details = entry.pushDetails, !details.displayText.isEmpty {
                            Text(details.displayText)
                                .font(.caption)
                                .foregroundStyle(ToasttyDesignTokens.secondaryText)
                        }
                        Text("\(entry.event.category.displayName) · \(entry.recordedAt.formatted(date: .omitted, time: .standard))")
                            .font(.caption)
                            .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("toastty-mobile-diagnostic-\(entry.event.rawValue)")
                }
            }
        }
    }

    private func systemLoggingBinding(
        for category: ToasttyDiagnosticCategory
    ) -> Binding<Bool> {
        Binding(
            get: { diagnostics.isSystemLoggingEnabled(category) },
            set: { diagnostics.setSystemLoggingEnabled($0, for: category) }
        )
    }

    private var aboutSection: some View {
        Section("About") {
            settingsRow("Client", value: "Toastty for iPhone", identifier: "client")
            settingsRow("Version", value: presentation.appVersion, identifier: "app-version")
            settingsRow("Build", value: presentation.appBuild, identifier: "app-build")
            Text("Native remote access over your Tailscale tailnet.")
                .font(.footnote)
                .foregroundStyle(ToasttyDesignTokens.mutedText)
        }
    }

    private var scopeSummary: String {
        guard let scopes = presentation.device?.scopes, !scopes.isEmpty else { return "None" }
        return scopes.map(\.rawValue).sorted().joined(separator: ", ")
    }

    private var credentialCreatedSummary: String {
        guard let date = presentation.credentialCreatedAt else { return "Unavailable" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func settingsRow(_ title: String, value: String, identifier: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title)
                Spacer(minLength: 12)
                Text(value)
                    .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    .multilineTextAlignment(.trailing)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(value)
                    .font(.subheadline)
                    .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(value)")
        .accessibilityIdentifier("toastty-mobile-settings-\(identifier)")
    }
}
