import os
import SwiftUI


/*


 a swift view that picks one of the voices installed on this Mac, with a text box
 (with sample text) for testing what each one sounds like.

 The stored value is a voice id, or "" for the system default. A value from an older
 preferences file (a voice name such as "Ellen") is shown as — and spoken as — the
 installed voice it resolves to; one that resolves to nothing shows as the default.

 */

struct VoiceChooserView: View {
    @Binding var voice: String
    @State var testMessage: String = ""
    let labelText: String

    init(labelText: String, voice: Binding<String>) {
        self._voice = voice
        self.labelText = labelText
    }

    /// The installed voices. `ViewModel.init` warms this cache off the main thread
    /// at launch; reading the static here must never enumerate on the main thread.
    private var installed: [InstalledVoice] { Speaker.installedVoices }

    /// The picker shows the stored voice as the voice actually heard: the entry the
    /// stored value resolves to, or "System Default" when it resolves to nothing.
    private var selection: Binding<String> {
        Binding(
            get: { Speaker.resolvedIdentifier(for: voice) ?? "" },
            set: { voice = $0 }
        )
    }

    var body: some View {
        VStack {
            Picker(labelText, selection: selection) {
                ForEach(VoiceCatalog.pickerEntries(installed: installed), id: \.id) { entry in
                    Text(entry.name)
                }
            }
              .onChange(of: voice) { _, _ in
                  self.say()
              }
            HStack {
                Button(action: {
                    if testMessage == "" {
                        testMessage = "Do you like this voice?"
                    }
                    self.say()
                }) {
                    Text("Test")
                }
                TextField("Type Here", text: $testMessage)
                  .onSubmit {
                      self.say()
                  }
            }
        }
    }

    func say() {
        Task {
            do {
                try await voiceActor.say(testMessage, as: voice)
            } catch {
                Log.speech.error("can't say \(testMessage, privacy: .public) as \(voice, privacy: .public): \(error, privacy: .public)")
            }
        }
    }
}