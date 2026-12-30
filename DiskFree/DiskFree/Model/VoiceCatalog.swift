import Foundation

/// One voice installed on this Mac: the identifier `NSSpeechSynthesizer` speaks with,
/// and the display name macOS lists it under (often with a locale suffix, e.g.
/// "Eddy (English (US))").
struct InstalledVoice: Hashable, Sendable {
    let id: String
    let name: String
}

/// Naming helpers shared by the resolver and the picker. Pure string work: no
/// dependency on the voices of the machine that runs it.
enum VoiceCatalog {

    /// The picker's first entry: the system default voice, honestly labelled. Its id
    /// is "" — what a stored voice of "" resolves to.
    static let systemDefaultName = "System Default"

    /// The entries a voice picker offers: the labelled system default first, then the
    /// installed voices sorted by name (then id, so the order is deterministic),
    /// deduplicated by id.
    static func pickerEntries(installed: [InstalledVoice]) -> [(name: String, id: String)] {
        var seen = Set<String>()
        let voices = installed.filter { seen.insert($0.id).inserted }
        return [(systemDefaultName, "")] +
            voices.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
                .map { ($0.name, $0.id) }
    }

    /// "Eddy (English (US))" -> "Eddy". A name without a locale suffix is its own base.
    static func baseName(of name: String) -> String {
        guard let open = name.firstIndex(of: "(") else {
            return name.trimmingCharacters(in: .whitespaces)
        }
        return String(name[..<open]).trimmingCharacters(in: .whitespaces)
    }

    /// "Eddy (English (US))" -> "English (US)". nil when the name carries no locale.
    static func localeSuffix(of name: String) -> String? {
        guard let open = name.firstIndex(of: "("), name.hasSuffix(")") else { return nil }
        let close = name.index(before: name.endIndex)
        guard open < close else { return nil }
        let inner = name[name.index(after: open)..<close]
            .trimmingCharacters(in: .whitespaces)
        return inner.isEmpty ? nil : inner
    }

    /// Language code (as it appears before the "-" of a `Locale.preferredLanguages`
    /// tag) -> the English word macOS puts in the voice's locale suffix, so a
    /// preferred language can be matched against a voice name without any Foundation
    /// lookup. Small on purpose: only the languages macOS installs voice packs for.
    static let languageNames: [String: String] = [
        "ar": "Arabic", "ca": "Catalan", "cs": "Czech", "da": "Danish", "de": "German",
        "el": "Greek", "en": "English", "es": "Spanish", "fi": "Finnish", "fr": "French",
        "he": "Hebrew", "hi": "Hindi", "hu": "Hungarian", "id": "Indonesian",
        "it": "Italian", "ja": "Japanese", "ko": "Korean", "ms": "Malay",
        "nb": "Norwegian", "nl": "Dutch", "pl": "Polish", "pt": "Portuguese",
        "ro": "Romanian", "ru": "Russian", "sv": "Swedish", "th": "Thai",
        "tr": "Turkish", "uk": "Ukrainian", "vi": "Vietnamese", "zh": "Chinese",
    ]
}

/// Maps a voice name stored in preferences to a voice installed on this Mac.
/// Pure over an injected list, so tests never depend on the machine's voices.
enum VoiceResolver {

    /// Resolves `stored` — a name from an older preferences file ("Bad", "Eddy"), or
    /// an installed voice id — to the id of an installed voice. nil means the system
    /// default voice: the stored name is empty or matches nothing installed.
    ///
    /// Match tiers, the first tier with any candidate wins:
    /// 0. the stored name is exactly a voice id
    /// 1. the stored name is exactly a voice's display name
    /// 2. the stored name is the base name, the display name without its trailing
    ///    locale suffix ("Eddy" matches "Eddy (English (US))")
    /// 3. word-prefix alias: the stored name starts the base name at a word
    ///    boundary ("Bad" matches "Bad News")
    ///
    /// All comparisons are case-insensitive. Among several candidates the one whose
    /// locale suffix matches a preferred language wins (the earlier preferred language
    /// wins), then English, then the first in list order — so the result is
    /// deterministic for any injected list.
    static func resolve(stored: String,
                        installed: [InstalledVoice],
                        preferredLanguages: [String]) -> String? {
        let want = stored.trimmingCharacters(in: .whitespaces).lowercased()
        guard !want.isEmpty else { return nil }
        for tier in 0...3 {
            let candidates = installed.enumerated().filter { _, voice in
                matches(tier, want: want, voice: voice)
            }
            if !candidates.isEmpty {
                // the tier matched, so there is at least one candidate to choose from
                return best(candidates, preferredLanguages: preferredLanguages)?.element.id
            }
        }
        return nil
    }

    private static func matches(_ tier: Int, want: String, voice: InstalledVoice) -> Bool {
        switch tier {
        case 0:
            return voice.id.lowercased() == want
        case 1:
            return voice.name.lowercased() == want
        case 2:
            return VoiceCatalog.baseName(of: voice.name).lowercased() == want
        default:
            let base = VoiceCatalog.baseName(of: voice.name).lowercased()
            return base.hasPrefix(want) && base.dropFirst(want.count).hasPrefix(" ")
        }
    }

    private static func best(_ candidates: [(offset: Int, element: InstalledVoice)],
                             preferredLanguages: [String])
        -> (offset: Int, element: InstalledVoice)?
    {
        candidates.min { a, b in
            let rankA = languageRank(of: a.element, preferredLanguages: preferredLanguages)
            let rankB = languageRank(of: b.element, preferredLanguages: preferredLanguages)
            if rankA != rankB { return rankA < rankB }
            return a.offset < b.offset
        }
    }

    /// Lower sorts first. (0, i): the suffix matches the i-th preferred language.
    /// (1, 0): no preferred language matches but the suffix is English. (2, 0): the
    /// name carries no usable locale.
    private static func languageRank(of voice: InstalledVoice, preferredLanguages: [String])
        -> (Int, Int)
    {
        guard let suffix = VoiceCatalog.localeSuffix(of: voice.name)?.lowercased() else {
            return (2, 0)
        }
        for (i, tag) in preferredLanguages.enumerated() {
            let code = tag.lowercased()
            let language = code.contains("-") ? String(code.prefix(upTo: code.firstIndex(of: "-")!)) : code
            if let english = VoiceCatalog.languageNames[language],
               suffix.hasPrefix(english.lowercased()) {
                return (0, i)
            }
        }
        if suffix.hasPrefix("english") { return (1, 0) }
        return (2, 0)
    }
}