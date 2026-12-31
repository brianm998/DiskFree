import Foundation
import os
import AppKit

// talk to this global actor directly if you want to know when the speaking ends
public let voiceActor = VoiceActor()

// use this method to speak and not wait for it to finish.
// `voice` is an installed voice id (from Speaker.installedVoices) or "" for the
// system default voice; a name that matches nothing installed speaks the default too.
public func say(_ message: String, as voice: String = "") {
    Task {
        do {
            try await voiceActor.say(message, as: voice)
        } catch {
            Log.speech.error("unable to say: \(message, privacy: .public): \(error, privacy: .public)")
        }
    }
}

// NSSpeechSynthesizer is used rather than AVSpeechSynthesizer because most macOS
// voices (Albert, Bells, Trinoids, Zarvox...) are novelty voices that
// AVSpeechSynthesizer does not expose (see docs/decisions/0139-native-apis.md).
@MainActor
final class Speaker: NSObject, NSSpeechSynthesizerDelegate {
    static let shared = Speaker()

    private var continuation: CheckedContinuation<Void, Never>?

    /// One synthesizer per effective voice id ("" = default voice), created lazily
    /// and reused. Keyed by the *resolved* id, so a stored voice that is later
    /// uninstalled falls back to the default synthesizer on the next speak.
    private var synthesizers: [String: NSSpeechSynthesizer] = [:]

    /// The voices installed on this Mac, deduplicated by id. Built once per process
    /// (lazy statics are thread-safe), outside the main actor. Call
    /// `warmVoiceCache()` at launch; the settings picker reads this list and never
    /// enumerates the voices itself.
    nonisolated static let installedVoices: [InstalledVoice] = {
        enumerationCount += 1
        var seen = Set<String>()
        var voices: [InstalledVoice] = []
        for voice in NSSpeechSynthesizer.availableVoices {
            let id = voice.rawValue
            guard seen.insert(id).inserted else { continue }
            let attrs = NSSpeechSynthesizer.attributes(forVoice: voice)
            voices.append(InstalledVoice(id: id, name: (attrs[.name] as? String) ?? id))
        }
        return voices
    }()

    /// Test seam: how many times the voices were enumerated (written only inside
    /// the once-only initializer above).
    nonisolated(unsafe) static var enumerationCount = 0

    nonisolated static func warmVoiceCache() {
        Task.detached(priority: .utility) { _ = installedVoices }
    }

    /// The installed voice a stored name refers to, or nil for the system default.
    /// Resolved on every call rather than cached with the stored value, so a voice
    /// uninstalled after it was saved falls back without any setting changing.
    nonisolated static func resolvedIdentifier(for stored: String) -> String? {
        VoiceResolver.resolve(stored: stored,
                              installed: installedVoices,
                              preferredLanguages: Locale.preferredLanguages)
    }

    nonisolated static func voiceIdentifier(named name: String) -> NSSpeechSynthesizer.VoiceName? {
        resolvedIdentifier(for: name).map { NSSpeechSynthesizer.VoiceName(rawValue: $0) }
    }

    private func synthesizer(for storedVoice: String) -> NSSpeechSynthesizer {
        let id = Self.resolvedIdentifier(for: storedVoice) ?? ""
        if let s = synthesizers[id] { return s }
        let s: NSSpeechSynthesizer
        if id.isEmpty {
            s = NSSpeechSynthesizer()
        } else {
            // an id that stopped resolving to a usable voice shares the default one
            s = NSSpeechSynthesizer(voice: NSSpeechSynthesizer.VoiceName(rawValue: id)) ?? NSSpeechSynthesizer()
        }
        s.delegate = self
        synthesizers[id] = s
        return s
    }

    /// Test seam: how many messages were left unspoken because this process hosts tests.
    private(set) var silencedCount = 0

    func speak(_ message: String, voiceName: String) async {
        // The tests' made-up volumes run out of space all the time: never say that aloud.
        if TestHost.isActive {
            silencedCount += 1
            return
        }
        let synth = synthesizer(for: voiceName)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            self.continuation = c
            if !synth.startSpeaking(message) {
                self.continuation = nil
                c.resume()
            }
        }
    }

    nonisolated func speechSynthesizer(_ sender: NSSpeechSynthesizer,
                                       didFinishSpeaking finishedSpeaking: Bool)
    {
        Task { @MainActor in
            let c = self.continuation
            self.continuation = nil
            c?.resume()
        }
    }
}

public actor VoiceActor {

    private var isTalkingNow = false

    private var messageQueue: [(String, String)] = []

    func say(_ message: String, as voice: String = "") async throws {
        self.messageQueue.append((message, voice))

        if self.isTalkingNow { return }

        self.isTalkingNow = true

        while self.messageQueue.count > 0 {
            let (nextMessage, nextVoice) = self.messageQueue[0]
            self.messageQueue.removeFirst(1)

            await Speaker.shared.speak(nextMessage, voiceName: nextVoice)
        }

        self.isTalkingNow = false
    }
}