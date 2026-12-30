import Foundation
import os


public struct Preferences: Codable, Sendable {
    var localVolumesToShow: Set<String>
    var localPollIntervalSeconds: Int
    var networkVolumesToShow: Set<String>
    /// Volumes the owner hid, keyed by local volume name. Volumes not listed are shown.
    var localVolumesHidden: Set<String>
    /// Network volumes the owner hid, keyed by localMount.
    var networkVolumesHidden: Set<String>
    /// Set only when a stored file has `localVolumesToShow` but no `localVolumesHidden`
    /// (written by an older version). Consumed by the first discovery; never encoded.
    var legacyLocalVolumesToShow: Set<String>?
    var networkPollIntervalSeconds: Int
    var showSettingsView: Bool
    var chartType: ChartType
    var showFreeSpace: Bool
    var showUsedSpace: Bool
    var soundVoiceOnWarnings: Bool
    var soundVoiceOnErrors: Bool
    /// A voice id from `Speaker.installedVoices`, or "" for the system default.
    /// Older files stored a voice name ("Ellen", "Bad"); the name is resolved to the
    /// installed voice it names when the voice is spoken (see `VoiceResolver`).
    var warningVoice: String
    var errorVoice: String
    var legendFontSize: CGFloat
    var lowSpaceWarningThresholdGigs: UInt
    var lowSpaceErrorThresholdGigs: UInt // not used
    /// Written by versions before the tiered history (decision 4528): still
    /// decoded so current preference files load, but ignored — retention is
    /// fixed by the history tiers and the range picker.
    var maxDataAgeMinutes: TimeInterval
    /// the chart's time range, chosen by the range picker (decision 4528)
    var historyRange: HistoryRange

    init() {
        // defaults are set here
        localVolumesToShow = []
        localPollIntervalSeconds = 4
        networkVolumesToShow = []
        localVolumesHidden = []
        networkVolumesHidden = []
        networkPollIntervalSeconds = 30
        showSettingsView = false
        chartType = .combined
        showFreeSpace = true
        showUsedSpace = false
        soundVoiceOnWarnings = true
        soundVoiceOnErrors = true
        warningVoice = "" // the system default voice, which exists on every Mac
        errorVoice = ""
        legendFontSize = 24
        lowSpaceWarningThresholdGigs = 100
        lowSpaceErrorThresholdGigs = 20
        maxDataAgeMinutes = 60 // one hour; ignored since decision 4528
        historyRange = .hour1
    }

    static let localPollIntervalRange = 1...3600
    static let networkPollIntervalRange = 5...3600

    /// A copy with the settings that could spin the poll loops clamped into range.
    func sanitized() -> Preferences {
        var p = self
        p.localPollIntervalSeconds = min(max(p.localPollIntervalSeconds, Self.localPollIntervalRange.lowerBound), Self.localPollIntervalRange.upperBound)
        p.networkPollIntervalSeconds = min(max(p.networkPollIntervalSeconds, Self.networkPollIntervalRange.lowerBound), Self.networkPollIntervalRange.upperBound)
        return p
    }

    private enum CodingKeys: String, CodingKey {
        case localVolumesToShow, localPollIntervalSeconds, networkVolumesToShow,
             localVolumesHidden, networkVolumesHidden,
             networkPollIntervalSeconds, showSettingsView, chartType, showFreeSpace,
             showUsedSpace, soundVoiceOnWarnings, soundVoiceOnErrors, warningVoice,
             errorVoice, legendFontSize, lowSpaceWarningThresholdGigs,
             lowSpaceErrorThresholdGigs, maxDataAgeMinutes, historyRange
    }

    /// Tolerant decoding: any missing key takes its default from init(), and so
    /// does any value that cannot be decoded — written by another version, say:
    /// it is logged and the default takes its place instead of failing the file.
    /// Only a file that is not a JSON object fails the whole decode.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)

        /// Decodes one key, falling back to `fallback` when the key is missing,
        /// null or holds a value that cannot be decoded. An invalid value is
        /// logged through `Log.persistence.error`; the decode never throws for one.
        func tolerant<T: Decodable>(_ type: T.Type, _ key: CodingKeys, _ fallback: T) -> T {
            do {
                return try c.decodeIfPresent(type, forKey: key) ?? fallback
            } catch {
                Log.persistence.error("Preferences.json: \(key.stringValue, privacy: .public) has an invalid value, taking the default: \(error, privacy: .public)")
                return fallback
            }
        }

        // decoded as an optional so the migration check below can tell a stored
        // list from a missing, null or invalid one: a malformed list must not
        // stand in for an empty one and hide every volume
        let storedLocalVolumesToShow = tolerant(Set<String>?.self, .localVolumesToShow, nil)
        localVolumesToShow = storedLocalVolumesToShow ?? localVolumesToShow
        if !c.contains(.localVolumesHidden), let storedLocalVolumesToShow {
            legacyLocalVolumesToShow = storedLocalVolumesToShow
        }
        localVolumesHidden = tolerant(Set<String>.self, .localVolumesHidden, localVolumesHidden)
        networkVolumesHidden = tolerant(Set<String>.self, .networkVolumesHidden, networkVolumesHidden)
        localPollIntervalSeconds = tolerant(Int.self, .localPollIntervalSeconds, localPollIntervalSeconds)
        networkVolumesToShow = tolerant(Set<String>.self, .networkVolumesToShow, networkVolumesToShow)
        networkPollIntervalSeconds = tolerant(Int.self, .networkPollIntervalSeconds, networkPollIntervalSeconds)
        showSettingsView = tolerant(Bool.self, .showSettingsView, showSettingsView)
        chartType = tolerant(ChartType.self, .chartType, chartType)
        showFreeSpace = tolerant(Bool.self, .showFreeSpace, showFreeSpace)
        showUsedSpace = tolerant(Bool.self, .showUsedSpace, showUsedSpace)
        soundVoiceOnWarnings = tolerant(Bool.self, .soundVoiceOnWarnings, soundVoiceOnWarnings)
        soundVoiceOnErrors = tolerant(Bool.self, .soundVoiceOnErrors, soundVoiceOnErrors)
        // older files stored a voice name here as a plain JSON string; it decodes
        // as-is and resolves to the installed voice when spoken
        warningVoice = tolerant(String.self, .warningVoice, warningVoice)
        errorVoice = tolerant(String.self, .errorVoice, errorVoice)
        legendFontSize = tolerant(CGFloat.self, .legendFontSize, legendFontSize)
        lowSpaceWarningThresholdGigs = tolerant(UInt.self, .lowSpaceWarningThresholdGigs, lowSpaceWarningThresholdGigs)
        lowSpaceErrorThresholdGigs = tolerant(UInt.self, .lowSpaceErrorThresholdGigs, lowSpaceErrorThresholdGigs)
        maxDataAgeMinutes = tolerant(TimeInterval.self, .maxDataAgeMinutes, maxDataAgeMinutes)
        // a range written by another version takes the default, like chartType
        historyRange = tolerant(HistoryRange.self, .historyRange, historyRange)
        self = sanitized()
    }
}

public actor PreferenceManager {

    private var preferences: Preferences?

    let preferencesFilename: String

    /// `directory` defaults to the user's Documents folder.
    init?(directory: URL? = nil) {
        guard let dir = directory ?? FileManager.default.urls(for: .documentDirectory,
                                                              in: .userDomainMask).last
        else { return nil }
        self.preferencesFilename = dir.appendingPathComponent("Preferences.json").path
    }

    func set(preferences: Preferences) {
        self.preferences = preferences.sanitized()
    }

    func getPreferences() -> Preferences? { preferences }

    func loadPreferences() async throws {
        if FileManager.default.fileExists(atPath: preferencesFilename) {
            let data = try Data(contentsOf: URL(fileURLWithPath: preferencesFilename))
            do {
                self.preferences = try JSONDecoder().decode(Preferences.self, from: data)
            } catch {
                Log.persistence.error("cannot load preferences: \(error, privacy: .public)")
            }
        }
    }

    func writePreferences() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        let jsonData = try encoder.encode(self.preferences)
        try jsonData.write(to: URL(fileURLWithPath: preferencesFilename), options: [.atomic])
    }
}
