import Foundation
import Testing
@testable import ToasttyAppLogic

/// The Linux Scratchpad's page diagnostics, which `panel.scratchpad.state`
/// reports as `recentDiagnostics`: the same kinds and fields as macOS.
@MainActor
@Suite("Linux Scratchpad diagnostics")
struct LinuxScratchpadDiagnosticsTests {
    @Test func recordsEachBridgeDiagnosticKind() {
        var diagnostics = LinuxScratchpadDiagnostics()
        diagnostics.record(bridgeMessage: ["type": "consoleMessage", "level": "warn", "message": "careful", "diagnosticSource": "content"])
        diagnostics.record(bridgeMessage: [
            "type": "javascriptError", "message": "boom", "source": "about:srcdoc", "line": 12, "column": 4.0, "stack": "at f",
        ])
        diagnostics.record(bridgeMessage: ["type": "unhandledRejection", "reason": "nope"])
        diagnostics.record(bridgeMessage: [
            "type": "cspViolation", "violatedDirective": "img-src", "effectiveDirective": "img-src", "blockedURI": "https://x.test/a.png",
        ])

        let recent = diagnostics.recent
        #expect(recent.map(\.kind) == ["console-message", "javascript-error", "unhandled-rejection", "csp-violation"])
        #expect(recent.map(\.sequence) == [1, 2, 3, 4])
        #expect(recent[0].level == "warn" && recent[0].message == "careful" && recent[0].source == "content")
        #expect(recent[1].metadata == ["source": "about:srcdoc", "line": "12", "column": "4", "stack": "at f"])
        #expect(recent[1].source == "panel")
        #expect(recent[2].level == "error" && recent[2].message == "nope")
        #expect(recent[3].level == "warn" && recent[3].message == "Blocked https://x.test/a.png by img-src")
    }

    @Test func ignoresOtherAndMalformedMessages() {
        var diagnostics = LinuxScratchpadDiagnostics()
        diagnostics.record(bridgeMessage: ["type": "bridgeReady"])
        diagnostics.record(bridgeMessage: ["type": "renderReady", "revision": 1])
        diagnostics.record(bridgeMessage: ["type": "consoleMessage", "level": "debug", "message": "x"])
        diagnostics.record(bridgeMessage: ["type": "consoleMessage", "level": "info"])
        diagnostics.record(bridgeMessage: ["type": "javascriptError"])
        #expect(diagnostics.recent.isEmpty)
    }

    @Test func keepsTheLastTwentyAndClampsLongValues() {
        var diagnostics = LinuxScratchpadDiagnostics()
        for index in 1...25 {
            diagnostics.record(bridgeMessage: ["type": "consoleMessage", "level": "info", "message": "m\(index)"])
        }
        #expect(diagnostics.recent.count == LinuxScratchpadDiagnostics.maxRecent)
        #expect(diagnostics.recent.first?.message == "m6")
        #expect(diagnostics.recent.last?.sequence == 25)

        diagnostics.record(bridgeMessage: ["type": "consoleMessage", "level": "info", "message": String(repeating: "a", count: 3_000)])
        let long = diagnostics.recent.last?.message ?? ""
        #expect(long.count == LinuxScratchpadDiagnostics.valueLimit + 2)
        #expect(long.hasSuffix("..."))

        diagnostics.reset()
        #expect(diagnostics.recent.isEmpty)
        diagnostics.record(bridgeMessage: ["type": "consoleMessage", "level": "info", "message": "again"])
        #expect(diagnostics.recent.first?.sequence == 1)
    }
}
