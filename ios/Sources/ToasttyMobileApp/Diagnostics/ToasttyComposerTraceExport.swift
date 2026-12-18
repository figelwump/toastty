#if DEBUG
import SwiftUI
import UniformTypeIdentifiers

struct ToasttyComposerTraceExport: View {
    let trace: ToasttyComposerTrace
    var body: some View {
        ToasttyTraceSaveButton(
            kind: "typing", identifier: "toastty-mobile-save-typing-trace",
            encode: { try trace.snapshot().encoded() }
        )

        Text("Start a fresh app run and use filler text for this test. Take a screenshot when the underline appears, then save the trace. The trace contains typing times, text lengths, selection ranges, layout measurements, and app and iOS versions. Review the screenshot before sharing it.")
            .font(.footnote)
            .foregroundStyle(ToasttyDesignTokens.mutedText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct ToasttyPerformanceTraceControls: View {
    @ObservedObject private var trace = ToasttyPerformanceTrace.shared

    var body: some View {
        switch trace.state {
        case .idle:
            Button("Start performance trace (30s)") { trace.start() }
                .accessibilityIdentifier("toastty-mobile-start-performance-trace")
            Text("Records frame and CPU timing, scrolling, focus, keyboard and chat activity, and software versions. No text or keystrokes. Nothing is sent. Return here to save to Files.")
                .font(.footnote)
                .foregroundStyle(ToasttyDesignTokens.mutedText)
                .fixedSize(horizontal: false, vertical: true)
        case .recording:
            Button("Stop performance trace") { trace.stop() }
                .accessibilityIdentifier("toastty-mobile-stop-performance-trace")
            Text("Recording in memory. Stops after 30 seconds or when the app enters the background.")
                .font(.footnote)
        case .finished(let snapshot):
            ToasttyTraceSaveButton(
                kind: "performance", identifier: "toastty-mobile-save-performance-trace",
                encode: { try JSONEncoder().encode(snapshot) }
            )
            Button("Discard performance trace", role: .destructive) { trace.discard() }
                .accessibilityIdentifier("toastty-mobile-discard-performance-trace")
        }
    }
}

private struct ToasttyTraceSaveButton: View {
    let kind: String
    let identifier: String
    let encode: () throws -> Data
    @State private var document: ToasttyComposerTraceDocument?
    @State private var filename = ""
    @State private var showsError = false

    var body: some View {
        Button("Save \(kind) trace") {
            do {
                document = try ToasttyComposerTraceDocument(data: encode())
                filename = "Toastty-\(kind)-trace-\(Int(Date().timeIntervalSince1970))"
            } catch {
                showsError = true
            }
        }
        .accessibilityIdentifier(identifier)
        .fileExporter(
            isPresented: Binding(
                get: { document != nil },
                set: { if !$0 { document = nil } }
            ), document: document, contentTypes: [.json], defaultFilename: filename,
            onCompletion: { result in
                document = nil
                if case .failure = result { showsError = true }
            },
            onCancellation: { document = nil }
        )
        .alert("Could not save \(kind) trace", isPresented: $showsError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try saving the trace again.")
        }
    }
}

struct ToasttyComposerTraceDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
#endif
