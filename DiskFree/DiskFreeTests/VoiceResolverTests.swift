import Testing
import Foundation
@testable import DiskFree

/// The resolver and the picker entries are pure over an injected voice list: none of
/// these tests depends on the voices installed on the machine, and nothing speaks.
struct VoiceResolverTests {
    private func installed(_ pairs: [(String, String)]) -> [InstalledVoice] {
        pairs.map { InstalledVoice(id: $0.0, name: $0.1) }
    }

    private let enUS = ["en-US", "en"]

    @Test func exactNameAndExactIdResolve() {
        let voices = installed([("com.apple.say.AliceVoice", "Alice")])
        #expect(VoiceResolver.resolve(stored: "Alice", installed: voices, preferredLanguages: enUS)
                == "com.apple.say.AliceVoice")
        #expect(VoiceResolver.resolve(stored: "com.apple.say.AliceVoice", installed: voices, preferredLanguages: enUS)
                == "com.apple.say.AliceVoice")
        // case-insensitive
        #expect(VoiceResolver.resolve(stored: "alice", installed: voices, preferredLanguages: enUS)
                == "com.apple.say.AliceVoice")
    }

    @Test func badNewsResolvesToBadNews() {
        // macOS names these voices "Bad News" and "Good News"; the old list said
        // "Bad" and "Good"
        let voices = installed([("bad", "Bad News"), ("good", "Good News"), ("agnes", "Agnes")])
        #expect(VoiceResolver.resolve(stored: "Bad", installed: voices, preferredLanguages: enUS) == "bad")
        #expect(VoiceResolver.resolve(stored: "Good", installed: voices, preferredLanguages: enUS) == "good")
    }

    @Test func eddyPicksThePreferredLanguage() {
        let voices = installed([
            ("eddy-us", "Eddy (English (US))"),
            ("eddy-nl", "Eddy (Dutch (Belgium))"),
        ])
        #expect(VoiceResolver.resolve(stored: "Eddy", installed: voices,
                                      preferredLanguages: ["nl-BE", "en-US"]) == "eddy-nl")
        #expect(VoiceResolver.resolve(stored: "Eddy", installed: voices, preferredLanguages: enUS) == "eddy-us")
        // no preferred language matches: English still wins over the other language
        #expect(VoiceResolver.resolve(stored: "Eddy", installed: voices, preferredLanguages: ["de-DE"]) == "eddy-us")
    }

    @Test func ellanInDutchPicksTheDutchVoice() {
        let voices = installed([
            ("ellen-us", "Ellen (English (US))"),
            ("ellen-nl", "Ellen (Dutch (Belgium))"),
        ])
        #expect(VoiceResolver.resolve(stored: "Ellen", installed: voices, preferredLanguages: ["nl"]) == "ellen-nl")
        // the earlier preferred language wins between two that both match
        #expect(VoiceResolver.resolve(stored: "Ellen", installed: voices,
                                      preferredLanguages: ["de", "nl"]) == "ellen-nl")
    }

    @Test func nameThatIsNotInstalledResolvesToNil() {
        let voices = installed([("agnes", "Agnes")])
        #expect(VoiceResolver.resolve(stored: "No Such Voice", installed: voices, preferredLanguages: enUS) == nil)
        // a word-prefix alias must still start at a word boundary: "Age" is not "Agnes"
        #expect(VoiceResolver.resolve(stored: "Age", installed: voices, preferredLanguages: enUS) == nil)
    }

    @Test func duplicateNamesResolveDeterministically() {
        // an installed list can contain the same name twice; the first in list order
        // wins when no language preference separates them
        let voices = installed([("first", "Agnes"), ("second", "Agnes")])
        #expect(VoiceResolver.resolve(stored: "Agnes", installed: voices, preferredLanguages: enUS) == "first")
        #expect(VoiceResolver.resolve(stored: "Agnes", installed: voices, preferredLanguages: enUS) == "first")
    }

    @Test func emptyStoredNameIsTheSystemDefault() {
        #expect(VoiceResolver.resolve(stored: "",
                                      installed: installed([("agnes", "Agnes")]),
                                      preferredLanguages: enUS) == nil)
        // a name of only whitespace counts as empty too
        #expect(VoiceResolver.resolve(stored: "  ",
                                      installed: installed([("agnes", "Agnes")]),
                                      preferredLanguages: enUS) == nil)
    }

    @Test func everyPickerEntryResolvesToAnInstalledVoiceOrTheDefault() {
        let voices = installed([
            ("zuzana", "Zuzana"),
            ("agnes-1", "Agnes"),
            ("agnes-2", "Agnes"), // the same name twice, different ids
            ("eddy-za", "Eddy (English (South African))"),
            ("novoice", "Novelty"),
        ])
        let entries = VoiceCatalog.pickerEntries(installed: voices)
        // the system default is offered, labelled, and is the only default entry
        #expect(entries.first?.name == VoiceCatalog.systemDefaultName)
        #expect(entries.first?.id == "")
        #expect(entries.filter { $0.name == VoiceCatalog.systemDefaultName }.count == 1)
        // every offered entry is an installed voice, or "" for the default
        for entry in entries {
            let resolved = VoiceResolver.resolve(stored: entry.id, installed: voices, preferredLanguages: enUS)
            #expect(entry.id.isEmpty ? resolved == nil : resolved == entry.id,
                    "picker entry \(entry.name)")
        }
        // sorted by name, deduplicated by id
        #expect(entries.dropFirst().map(\.name)
                == ["Agnes", "Agnes", "Eddy (English (South African))", "Novelty", "Zuzana"])
        // a voice installed under one id only is offered once
        #expect(VoiceCatalog.pickerEntries(installed: installed([("a", "Agnes"), ("a", "Agnes")])).count == 2)
    }
}