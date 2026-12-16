import CGtk
import Foundation
import Testing

@Suite("Scratchpad zoom on Broadway", .serialized)
struct ScratchpadZoomBroadwayTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TOASTTY_LINUX_SKIP_GUI_TESTS"] != "1"),
          arguments: ["", "--split"])
    func magnifiesGeneratedTextWithoutReflowOrTerminalChanges(_ placement: String) throws {
        // Exercise the window's actual font setting without starting a shell.
        guard let harness = try RestartTestHarness(
            name: "zoom", extraEnvironment: ["TOASTTY_LINUX_TERMINAL": "placeholder"]
        ) else { return }
        let html = harness.work.appendingPathComponent("sample.html")
        try """
        <style>body { margin:0; height:100vh; display:grid; place-items:center;
                       background:white; color:red; font:bold 24px sans-serif }</style>
        Trail notes
        """.write(to: html, atomically: true, encoding: .utf8)
        try harness.run("zoom", """
        perform text-size.increase
        expect terminalFontPoints=13.0
        scratchpad-open \(placement) \(html.path) Notes
        web-wait ready
        web-eval window.frameBeforeZoom = document.querySelector("iframe"); true
        web-snapshot start.png
        perform text-size.increase
        perform text-size.increase
        perform text-size.increase
        expect webZoom=1.50 terminalFontPoints=13.0
        web-expect frameBeforeZoom === document.querySelector("iframe") && frameBeforeZoom.clientWidth === innerWidth => true
        web-expect Math.abs(scrollX - innerWidth / 4) < 3 && Math.abs(scrollY - innerHeight / 4) < 3 => true
        web-snapshot large.png
        perform text-size.decrease
        expect webZoom=1.25 terminalFontPoints=13.0
        web-snapshot smaller.png
        web-eval window.scrollTo(0,0)
        web-expect scrollX === 0 && scrollY === 0 => true
        perform text-size.reset
        perform text-size.decrease
        expect webZoom=1.00 terminalFontPoints=13.0
        web-snapshot reset.png
        quit
        """)

        // Measure the painted glyphs inside the sandboxed frame, which the
        // outer page cannot inspect. Allow for antialiasing and rounding.
        let start = try textWidth(harness.work.appendingPathComponent("start.png"))
        let large = try textWidth(harness.work.appendingPathComponent("large.png"))
        let smaller = try textWidth(harness.work.appendingPathComponent("smaller.png"))
        let reset = try textWidth(harness.work.appendingPathComponent("reset.png"))
        #expect(abs(large / start - 1.5) < 0.05)
        #expect(abs(smaller / start - 1.25) < 0.05)
        #expect(reset == start)
    }

    private func textWidth(_ file: URL) throws -> Double {
        let image = try #require(gdk_pixbuf_new_from_file(file.path, nil))
        defer { g_object_unref(UnsafeMutableRawPointer(image)) }
        let pixels = try #require(gdk_pixbuf_get_pixels(image))
        let stride = Int(gdk_pixbuf_get_rowstride(image))
        let channels = Int(gdk_pixbuf_get_n_channels(image))
        let width = Int(gdk_pixbuf_get_width(image))
        var left = width, right = -1
        for y in 0..<Int(gdk_pixbuf_get_height(image)) {
            let row = pixels.advanced(by: y * stride)
            for x in 0..<width where row[x * channels] > 200 && row[x * channels + 1] < 100 {
                left = min(left, x)
                right = max(right, x)
            }
        }
        try #require(right > left)
        return Double(right - left + 1)
    }
}
