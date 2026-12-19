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
            Button("Start performance trace (30s)") { trace.start(.performance) }
                .accessibilityIdentifier("toastty-mobile-start-performance-trace")
            note("Records frame and CPU timing, scrolling, focus, keyboard and chat activity, and software versions. No text or keystrokes. Nothing is sent. Return here to save to Files.")
            Button("Start keyboard trace (5 min)") { trace.start(.keyboard) }
                .accessibilityIdentifier("toastty-mobile-start-keyboard-trace")
            note("Records focus, keyboard, chat, scrolling and window activity, with the code that ended each focus. No text or keystrokes. Nothing is sent. Take a screenshot to mark a moment.")
        case .recording(let capture):
            let kind = capture.kind.rawValue
            Button("Stop \(kind) trace") { trace.stop() }
                .accessibilityIdentifier("toastty-mobile-stop-\(kind)-trace")
            note("Recording in memory. Stops after \(capture.kind == .keyboard ? "5 minutes" : "30 seconds") or when the app enters the background.")
        case .finished(let snapshot):
            let kind = snapshot.kind.rawValue
            ToasttyTraceSaveButton(
                kind: kind, identifier: "toastty-mobile-save-\(kind)-trace",
                encode: { try JSONEncoder().encode(snapshot) }
            )
            Button("Discard \(kind) trace", role: .destructive) { trace.discard() }
                .accessibilityIdentifier("toastty-mobile-discard-\(kind)-trace")
            if snapshot.kind == .keyboard {
                // Tells the person who recorded whether the trace caught it.
                let closes = snapshot.entries.count { $0.event == .keyboardWillHide }
                note("The keyboard closed \(closes) \(closes == 1 ? "time" : "times") while recording.")
                    .accessibilityIdentifier("toastty-mobile-keyboard-trace-summary")
            }
            if trace.savedFile != nil {
                note("Also kept in Toastty’s own storage until you discard it, so the Mac that installed this build can copy it.")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(ToasttyDesignTokens.mutedText)
            .fixedSize(horizontal: false, vertical: true)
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
