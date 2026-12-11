import Foundation

/// Keeps WebKit on its GPU (DMA-BUF) renderer on NVIDIA. Ubuntu's WebKitGTK
/// carries Debian's `disable-nvidia-dmabuf.patch`, which turns that renderer
/// off when the NVIDIA driver is loaded; GTK 4 WebKit has no other
/// accelerated path, so pages fall back to hardware acceleration "never" and
/// GTK repaints every web-view frame through Cairo on Toastty's main thread.
/// At 4K that took ~80 ms a frame, so typing in a local document or scrolling
/// a page lagged; with the renderer forced back on, frames stay at 16 ms.
///
/// WebKit reads `WEBKIT_FORCE_DMABUF_RENDERER` (the patch's opt-out) once,
/// when the web context is created, so the variable is set only around that
/// call and then restored: shells and agents inherit the user's environment
/// unchanged. An explicit `WEBKIT_FORCE_DMABUF_RENDERER` or
/// `WEBKIT_DISABLE_DMABUF_RENDERER` (e.g. to work around a driver bug) is
/// respected.
///
/// Video: on NVIDIA, that renderer draws video that WebKit's GStreamer GL
/// sink uploads as a flat green box (H.264 and AV1; VP9 happens to draw);
/// `WEBKIT_GST_DISABLE_GL_SINK=1` keeps video on WebKit's plain sink, which
/// draws correctly at the same frame time. The web processes read it, and
/// WebKit launches them whenever it needs one (also for a cross-site
/// navigation), so this variable stays set for the app's life. Children
/// inherit it harmlessly: on NVIDIA, another WebKit app runs Ubuntu's
/// unaccelerated renderer, which never uses the GL sink.
enum WebKitRendererSelection {
    static let forceVariable = "WEBKIT_FORCE_DMABUF_RENDERER"
    static let disableVariable = "WEBKIT_DISABLE_DMABUF_RENDERER"
    static let disableGLVideoSinkVariable = "WEBKIT_GST_DISABLE_GL_SINK"
    /// Present while the NVIDIA kernel driver is loaded.
    static let nvidiaModulePath = "/sys/module/nvidia"

    /// Whether video must stay off the GStreamer GL sink: the NVIDIA driver
    /// is loaded, the DMA-BUF renderer is not turned off, and the user did
    /// not choose a sink.
    static func shouldDisableGLVideoSink(environment: [String: String], nvidiaDriverLoaded: Bool) -> Bool {
        nvidiaDriverLoaded && environment[disableVariable] == nil && environment[disableGLVideoSinkVariable] == nil
    }

    /// Sets `WEBKIT_GST_DISABLE_GL_SINK=1` for the web processes WebKit
    /// launches from now on, when `shouldDisableGLVideoSink` holds. Call it
    /// before the first web view loads.
    @discardableResult
    static func disableGLVideoSinkIfNeeded(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        nvidiaDriverLoaded: Bool = FileManager.default.fileExists(atPath: nvidiaModulePath)
    ) -> Bool {
        guard shouldDisableGLVideoSink(environment: environment, nvidiaDriverLoaded: nvidiaDriverLoaded) else { return false }
        setenv(disableGLVideoSinkVariable, "1", 1)
        return true
    }

    static func shouldForceDMABufRenderer(environment: [String: String]) -> Bool {
        environment[forceVariable] == nil && environment[disableVariable] == nil
    }

    /// Runs `createContext` with the DMA-BUF renderer forced on.
    static func withDMABufRenderer<T>(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        _ createContext: () -> T
    ) -> T {
        guard shouldForceDMABufRenderer(environment: environment) else { return createContext() }
        setenv(forceVariable, "1", 1)
        defer { unsetenv(forceVariable) }
        return createContext()
    }
}
