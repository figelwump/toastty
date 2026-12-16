import Foundation
import Testing

/// A relaunch with several workspaces shows the selected one first and makes
/// the hidden ones once the window is on screen. Each must still get its
/// terminal, in the layout it had, without being opened.
///
/// Skip with `TOASTTY_LINUX_SKIP_GUI_TESTS=1`.
@Suite("Restored workspaces", .serialized)
struct RestoredWorkspacesTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TOASTTY_LINUX_SKIP_GUI_TESTS"] != "1"))
    func hiddenWorkspacesGetTheirTerminalsAfterARelaunch() throws {
        guard let harness = try RestartTestHarness(name: "restored-ws", extraEnvironment: ["SHELL": "/bin/bash"]) else { return }
        // Each shell of the second launch leaves a file named after its panel.
        let marks = harness.work.appendingPathComponent("marks")
        try FileManager.default.createDirectory(at: marks, withIntermediateDirectories: true)

        try harness.run("create", """
        terminal-wait-prompt 15000
        action workspace.create
        terminal-wait-prompt 15000
        action layout.split.horizontal
        terminal-wait-prompt 15000
        action workspace.create
        terminal-wait-prompt 15000
        expect terminals=4 panes=1
        quit
        """)
        let rc = "date +%s%N > '\(marks.path)'/\"$TOASTTY_PANEL_ID\"\n"
        try rc.write(to: harness.home.appendingPathComponent(".bashrc"), atomically: true, encoding: .utf8)

        try harness.run("restored", """
        terminal-wait-prompt 15000
        expect terminals=4 panes=1
        wait 1500
        action workspace.select-2
        expect terminals=4 panes=2
        terminal-wait-prompt 15000
        quit
        """)
        let started = try FileManager.default.contentsOfDirectory(atPath: marks.path)
        #expect(started.count == 4, "shells started: \(started)")
    }
}
