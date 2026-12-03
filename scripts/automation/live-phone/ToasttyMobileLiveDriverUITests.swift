import XCTest

/// The iPhone side of a live check: scripts/automation/live_phone.py copies
/// this file into the iOS UI tests of a disposable worktree. The app is
/// paired with a disposable Mac, and the check drives it: each command is a
/// file `<number>.request` in the commands folder, and its answer is
/// `<number>.answer`. A simulator's process reads and writes the host's
/// files.
///
/// Nothing here asserts: a failed assertion makes xcodebuild collect
/// simulator diagnostics for ten minutes. The check judges the answers.
final class ToasttyMobileLiveDriverUITests: XCTestCase {
    @MainActor
    func testFollowTheCheck() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let credential = environment["TOASTTY_MOBILE_PROBE_CREDENTIAL"],
              let folder = environment["TOASTTY_MOBILE_PROBE_COMMANDS"] else {
            throw XCTSkip("Runs only for a live check, which gives it a credential and a commands folder.")
        }
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_PROBE_CREDENTIAL"] = credential
        app.launch()
        let commands = URL(fileURLWithPath: folder, isDirectory: true)
        // The check stops first: this only ends a run that lost its check.
        let deadline = Date().addingTimeInterval(3 * 3600)
        var number = 1
        while Date() < deadline {
            let request = commands.appendingPathComponent("\(number).request")
            guard let data = try? Data(contentsOf: request),
                  let command = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = command["name"] as? String else {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                continue
            }
            let answer = run(name, command, app)
            let encoded = try JSONSerialization.data(withJSONObject: answer)
            try encoded.write(to: commands.appendingPathComponent("\(number).answer"), options: .atomic)
            number += 1
            if name == "quit" { return }
        }
    }

    @MainActor
    private func run(_ name: String, _ command: [String: Any], _ app: XCUIApplication) -> [String: Any] {
        func number(_ key: String) -> Double { (command[key] as? NSNumber)?.doubleValue ?? 0 }
        func point(_ x: String, _ y: String) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: number(x), dy: number(y)))
        }
        switch name {
        case "tree":
            do {
                var elements: [[String: Any]] = []
                collect(try app.snapshot(), depth: 0, into: &elements)
                return ["elements": elements]
            } catch {
                return ["error": "\(error)"]
            }
        case "tap":
            point("x", "y").tap()
        case "drag":
            point("x", "y").press(
                forDuration: 0.05, thenDragTo: point("toX", "toY"), withVelocity: .default, thenHoldForDuration: 0.15
            )
        case "type":
            app.typeText(command["text"] as? String ?? "")
        case "shot":
            guard let path = command["path"] as? String else { return ["error": "no path"] }
            do {
                try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: path))
            } catch {
                return ["error": "\(error)"]
            }
        case "tab":
            let tab = app.tabBars.buttons[command["title"] as? String ?? ""]
            guard tab.waitForExistence(timeout: number("timeout")) else { return ["error": "no such tab"] }
            tab.tap()
        case "home":
            XCUIDevice.shared.press(.home)
        case "activate":
            app.activate()
        case "relaunch":
            app.terminate()
            app.launch()
        case "quit":
            break
        default:
            return ["error": "unknown command \(name)"]
        }
        return ["done": true]
    }

    /// Every element with an identifier, a label or a value, in tree order.
    /// An element's `depth` tells the check which elements are inside it.
    private func collect(_ snapshot: any XCUIElementSnapshot, depth: Int, into elements: inout [[String: Any]]) {
        let value = snapshot.value as? String ?? ""
        if snapshot.identifier.isEmpty == false || snapshot.label.isEmpty == false || value.isEmpty == false {
            let frame = snapshot.frame
            elements.append([
                "id": snapshot.identifier, "label": snapshot.label, "value": value, "depth": depth,
                "type": snapshot.elementType.rawValue, "enabled": snapshot.isEnabled, "selected": snapshot.isSelected,
                "frame": [frame.minX, frame.minY, frame.width, frame.height].map { $0.isFinite ? Double($0) : 0 },
            ])
        }
        for child in snapshot.children {
            collect(child, depth: depth + 1, into: &elements)
        }
    }
}
