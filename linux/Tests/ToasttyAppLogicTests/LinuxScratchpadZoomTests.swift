import Foundation
import Testing
@testable import ToasttyAppLogic

@MainActor
struct LinuxScratchpadZoomTests {
    private final class Host: LinuxScratchpadPanelHost {
        var magnification = 1.0
        func focus() -> Bool { true }
        func reloadDocument() {}
    }

    @Test func stepsAreBoundedAndBelongToTheLiveView() {
        let registry = WebPanelRuntimeRegistry()
        let id = UUID()
        let runtime = registry.scratchpadRuntime(for: id)
        let host = Host()
        let other = Host()
        registry.scratchpadRuntime(for: UUID()).attach(host: other)
        runtime.attach(host: host)
        runtime.receiveBridgeMessage(["type": "consoleMessage", "level": "warn", "message": "test warning"])

        let steps = [1.0, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]
        for step in steps.dropFirst() {
            #expect(registry.adjustScratchpadMagnification(panelID: id, adjustment: .increase))
            let state = runtime.automationState()
            #expect(state.magnification == step)
            #expect(state.recentDiagnostics.map(\.message) == ["test warning"])
        }
        #expect(!registry.adjustScratchpadMagnification(panelID: id, adjustment: .increase))
        #expect(host.magnification == 3)
        #expect(other.magnification == 1)
        for step in steps.dropLast().reversed() {
            #expect(runtime.adjustMagnification(.decrease) == step)
        }
        #expect(runtime.adjustMagnification(.decrease) == nil)
        #expect(runtime.adjustMagnification(.reset) == nil)
        #expect(runtime.adjustMagnification(.increase) == 1.1)
        #expect(runtime.adjustMagnification(.reset) == 1)

        #expect(runtime.adjustMagnification(.increase) == 1.1)
        runtime.detachHost()
        #expect(runtime.adjustMagnification(.increase) == nil)
        let replacement = Host()
        runtime.attach(host: replacement)
        #expect(runtime.automationState().magnification == 1)
    }
}
