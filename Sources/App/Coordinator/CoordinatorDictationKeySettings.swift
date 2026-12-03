import SwiftUI

struct CoordinatorDictationKeySettings: View {
    let dictation: CoordinatorDictation
    let close: () -> Void
    @State private var key = ""
    @State private var hasSavedKey = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("OpenAI Dictation")
                .font(.headline)
            Text("When recording ends, Toastty sends the clip to OpenAI. The transcript goes into your draft for you to edit and send.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField(hasSavedKey ? "Replace saved API key" : "OpenAI API key", text: $key)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("coordinator.chat.dictation.key")
            Link("Create an API key", destination: URL(string: "https://platform.openai.com/api-keys")!)
            Text("The key is saved in the Mac Keychain. OpenAI API credits or billing apply.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error {
                Text(error).foregroundStyle(.red)
            }
            HStack {
                if hasSavedKey {
                    Button("Remove Key", role: .destructive) {
                        perform { try dictation.removeKey() }
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                Button("Save Key") {
                    perform { try dictation.saveKey(key) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(OpenAIDictationClient.cleanedKey(key) == nil)
            }
        }
        .padding(16)
        .frame(width: 300)
        .onAppear {
            do {
                hasSavedKey = try dictation.hasSavedKey()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func perform(_ change: () throws -> Void) {
        do {
            try change()
            key = ""
            close()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
