import Testing
import Foundation
@testable import DiskFree

struct PreferencesTests {
    @Test func defaults() {
        let p = Preferences()
        #expect(p.lowSpaceWarningThresholdGigs == 100)
        #expect(p.lowSpaceErrorThresholdGigs == 20)
        #expect(p.localPollIntervalSeconds == 4)
        #expect(p.networkPollIntervalSeconds == 30)
        #expect(p.maxDataAgeMinutes == 60)
        #expect(p.localVolumesToShow.isEmpty)
        #expect(p.networkVolumesToShow.isEmpty)
        #expect(p.showFreeSpace)
        #expect(!p.showUsedSpace)
    }

    @Test func jsonRoundTrip() throws {
        var p = Preferences()
        p.localVolumesToShow = ["/Volumes/a", "/"]
        p.networkVolumesToShow = ["/mnt/root"]
        p.localPollIntervalSeconds = 9
        p.lowSpaceWarningThresholdGigs = 250
        p.showUsedSpace = true
        p.maxDataAgeMinutes = 15
        let data = try JSONEncoder().encode(p)
        let q = try JSONDecoder().decode(Preferences.self, from: data)
        #expect(q.localVolumesToShow == p.localVolumesToShow)
        #expect(q.networkVolumesToShow == p.networkVolumesToShow)
        #expect(q.localPollIntervalSeconds == 9)
        #expect(q.networkPollIntervalSeconds == 30)
        #expect(q.lowSpaceWarningThresholdGigs == 250)
        #expect(q.lowSpaceErrorThresholdGigs == 20)
        #expect(q.showUsedSpace)
        #expect(q.maxDataAgeMinutes == 15)
        #expect(q.legendFontSize == 24)
    }

    @Test func defaultVoicesAreTheSystemDefault() {
        let p = Preferences()
        #expect(p.warningVoice == "")
        #expect(p.errorVoice == "")
    }

    /// A file written by the version that offered the fixed list of voice names stored
    /// "Ellen" and "Bad" as plain JSON strings. It must decode with every other
    /// setting intact, and saving it again must be stable.
    @Test func oldVoiceNameFileDecodesIntactAndResavesStably() throws {
        var p = Preferences()
        p.warningVoice = "Ellen"
        p.errorVoice = "Bad"
        p.localPollIntervalSeconds = 11
        p.networkPollIntervalSeconds = 22
        p.showUsedSpace = true
        p.soundVoiceOnErrors = false
        p.legendFontSize = 13
        p.lowSpaceWarningThresholdGigs = 7
        p.lowSpaceErrorThresholdGigs = 3
        p.maxDataAgeMinutes = 99
        let data = try JSONEncoder().encode(p)
        let stored = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        #expect(stored["warningVoice"] as? String == "Ellen")
        #expect(stored["errorVoice"] as? String == "Bad")

        let q = try JSONDecoder().decode(Preferences.self, from: data)
        #expect(q.warningVoice == "Ellen")
        #expect(q.errorVoice == "Bad")
        #expect(q.localPollIntervalSeconds == 11)
        #expect(q.networkPollIntervalSeconds == 22)
        #expect(q.showUsedSpace)
        #expect(!q.soundVoiceOnErrors)
        #expect(q.legendFontSize == 13)
        #expect(q.lowSpaceWarningThresholdGigs == 7)
        #expect(q.lowSpaceErrorThresholdGigs == 3)
        #expect(q.maxDataAgeMinutes == 99)

        // saving then loading again is stable: the same values, nothing lost
        let resaved = try JSONEncoder().encode(q)
        let r = try JSONDecoder().decode(Preferences.self, from: resaved)
        let objQ = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let objR = try JSONSerialization.jsonObject(with: resaved) as! [String: Any]
        #expect(objQ.keys.sorted() == objR.keys.sorted())
        for key in objQ.keys {
            #expect(NSDictionary(dictionary: [key: objQ[key]!]).isEqual(to: [key: objR[key]!]),
                    "resaved \(key)")
        }
        #expect(r.warningVoice == "Ellen")
        #expect(r.errorVoice == "Bad")
    }

    @Test func notJSONFailsToDecode() {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Preferences.self, from: Data("not json".utf8))
        }
    }

    @Test func missingKeyGetsDefault() throws {
        var full = Preferences()
        full.localVolumesToShow = ["/a"]
        full.networkVolumesToShow = ["/n"]
        full.localPollIntervalSeconds = 11
        full.networkPollIntervalSeconds = 22
        full.showSettingsView = true
        full.chartType = .combined
        full.showFreeSpace = false
        full.showUsedSpace = true
        full.soundVoiceOnWarnings = false
        full.soundVoiceOnErrors = false
        full.legendFontSize = 13
        full.lowSpaceWarningThresholdGigs = 7
        full.lowSpaceErrorThresholdGigs = 3
        full.maxDataAgeMinutes = 99
        let data = try JSONEncoder().encode(full)
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Preferences())) as! [String: Any]
        #expect(obj.count >= 16)
        for key in obj.keys {
            var partial = obj
            partial.removeValue(forKey: key)
            let d = try JSONSerialization.data(withJSONObject: partial)
            let q = try JSONDecoder().decode(Preferences.self, from: d)
            let qo = try JSONSerialization.jsonObject(with: JSONEncoder().encode(q)) as! [String: Any]
            for other in obj.keys {
                let expected = other == key ? defaults[other]! : obj[other]!
                #expect(NSDictionary(dictionary: [other: qo[other]!]).isEqual(to: [other: expected]),
                        "removing \(key): \(other)")
            }
        }
    }

    /// A voice written by another version — any value that is not a JSON string,
    /// a name the resolver will not recognise later — takes the default voice
    /// instead of failing the whole file; the other stored settings survive.
    @Test func unknownVoiceTakesDefaultAndKeepsOtherSettings() throws {
        let json = Data("{\"warningVoice\": {\"id\": \"com.apple.speech.synthesis.voice.Nope\"}, \"legendFontSize\": 40}".utf8)
        let p = try JSONDecoder().decode(Preferences.self, from: json)
        #expect(p.warningVoice == "")
        #expect(p.legendFontSize == 40)
    }

    /// A chart type written by a newer version ("radial") takes `.combined`
    /// instead of failing the whole file; the other stored settings survive.
    @Test func unknownChartTypeTakesDefaultAndKeepsOtherSettings() throws {
        let json = Data("{\"localPollIntervalSeconds\": 9, \"chartType\": \"radial\"}".utf8)
        let p = try JSONDecoder().decode(Preferences.self, from: json)
        #expect(p.chartType == .combined)
        #expect(p.localPollIntervalSeconds == 9)
    }

    /// Every encoded key, one at a time, holding a value of the wrong JSON type:
    /// that key takes its default and every other key keeps its stored value.
    @Test func wrongTypeForAnyKeyTakesDefaultAndKeepsTheOthers() throws {
        var full = Preferences()
        full.localVolumesToShow = ["/a"]
        full.networkVolumesToShow = ["/n"]
        full.localPollIntervalSeconds = 11
        full.networkPollIntervalSeconds = 22
        full.showSettingsView = true
        full.chartType = .separate
        full.showFreeSpace = false
        full.showUsedSpace = true
        full.soundVoiceOnWarnings = false
        full.soundVoiceOnErrors = false
        full.warningVoice = "Ellen"
        full.errorVoice = "Bad"
        full.legendFontSize = 13
        full.lowSpaceWarningThresholdGigs = 7
        full.lowSpaceErrorThresholdGigs = 3
        full.maxDataAgeMinutes = 99
        let data = try JSONEncoder().encode(full)
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Preferences())) as! [String: Any]
        #expect(obj.count >= 16)
        for key in obj.keys {
            var broken = obj
            // a JSON object is the wrong type for every value this file stores
            broken[key] = ["notAValue": 0]
            let d = try JSONSerialization.data(withJSONObject: broken)
            let q = try JSONDecoder().decode(Preferences.self, from: d)
            let qo = try JSONSerialization.jsonObject(with: JSONEncoder().encode(q)) as! [String: Any]
            for other in obj.keys {
                let expected = other == key ? defaults[other]! : obj[other]!
                #expect(NSDictionary(dictionary: [other: qo[other]!]).isEqual(to: [other: expected]),
                        "replacing \(key) with a wrong type: \(other)")
            }
        }
    }

    /// A stored `localVolumesToShow` that cannot be decoded must not stand in for
    /// an empty list: without `localVolumesHidden` the migration flag stays nil,
    /// so the first discovery does not hide every volume.
    @Test func malformedLegacyShowListLeavesMigrationNil() throws {
        let json = Data("{\"localVolumesToShow\": \"not-a-list\", \"localPollIntervalSeconds\": 9}".utf8)
        let p = try JSONDecoder().decode(Preferences.self, from: json)
        #expect(p.legacyLocalVolumesToShow == nil)
        #expect(p.localVolumesToShow.isEmpty)
        #expect(p.localPollIntervalSeconds == 9)
    }

    @Test func outOfRangeValuesAreClamped() throws {
        for (raw, local, net) in [(0, 1, 5), (-5, 1, 5), (100000, 3600, 3600)] {
            let json = "{\"localPollIntervalSeconds\": \(raw), \"networkPollIntervalSeconds\": \(raw)}"
            let p = try JSONDecoder().decode(Preferences.self, from: Data(json.utf8))
            #expect(p.localPollIntervalSeconds == local)
            #expect(p.networkPollIntervalSeconds == net)
        }
        var q = Preferences()
        q.localPollIntervalSeconds = 0
        #expect(q.sanitized().localPollIntervalSeconds == 1)
    }

    /// The range choice round-trips through preferences, and a range written
    /// by another version takes the default instead of failing the file.
    @Test func historyRangeRoundTripsAndTakesDefaultWhenUnknown() throws {
        let p = Preferences()
        #expect(p.historyRange == .hour1)
        var q = p
        q.historyRange = .days30
        let round = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(q))
        #expect(round.historyRange == .days30)
        let unknown = Data("{\"historyRange\": \"radial\", \"localPollIntervalSeconds\": 9}".utf8)
        let r = try JSONDecoder().decode(Preferences.self, from: unknown)
        #expect(r.historyRange == .hour1)
        #expect(r.localPollIntervalSeconds == 9)
    }

    @Test func atomicWriteOverwritesAndThrowsOnBadDirectory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        try await keeper.save(records: [:])
        let sample = SizeInfo(importantCapacity: 1, opportunisticCapacity: 1,
                              totalCapacity: 2, timestamp: 1)
        let rec: [String: VolumeHistory] = ["x": VolumeHistory.seeded(with: [sample], pollInterval: 4)]
        try await keeper.save(records: rec)
        #expect(try await keeper.loadRecords().keys.sorted() == ["x"])

        let missing = dir.appendingPathComponent("nope")
        let bad = try #require(HistoryRecordKeeper.local(directory: missing))
        await #expect(throws: (any Error).self) { try await bad.save(records: [:]) }

        let ro = dir.appendingPathComponent("ro")
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: ro.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ro.path) }
        let roMgr = try #require(PreferenceManager(directory: ro))
        await roMgr.set(preferences: Preferences())
        await #expect(throws: (any Error).self) { try await roMgr.writePreferences() }
    }

    @MainActor @Test func saveRecordsAtMostEveryFiveMinutes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vm = ViewModel()
        vm.persistsToDisk = true
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        vm.localVolumeRecordKeeper = keeper
        vm.networkVolumeRecordKeeper = HistoryRecordKeeper.network(directory: dir)
        var t = Date()
        vm.now = { t }
        let sample = SizeInfo(importantCapacity: 1, opportunisticCapacity: 1,
                              totalCapacity: 2, timestamp: 1)
        let rec: [String: VolumeHistory] = ["x": VolumeHistory.seeded(with: [sample], pollInterval: 4)]
        for _ in 0..<100 {
            await vm.localRecordViewUpdate(records: [:], histories: rec)
            t += 2
            await vm.flushSaves()
        }
        #expect(await keeper.saveCount == 1)
        vm.stopPolling()
        await vm.flushSaves()
        #expect(await keeper.saveCount == 2)
    }

    /// A `ViewModel` whose preferences live in `directory`.  The default loader
    /// captures the manager built over the real Documents folder, so the test
    /// passes one of its own.  `loadDelayNanoseconds` slows the load down so a
    /// test can act before the stored preferences have arrived.
    @MainActor
    private func viewModelOver(directory: URL,
                               loadDelayNanoseconds: UInt64 = 0) throws -> (ViewModel, PreferenceManager)
    {
        let manager = try #require(PreferenceManager(directory: directory))
        let vm = ViewModel(preferenceLoader: {
            if loadDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: loadDelayNanoseconds)
            }
            try? await manager.loadPreferences()
            return await manager.getPreferences()
        })
        vm.preferenceManager = manager
        vm.persistsToDisk = true
        return (vm, manager)
    }

    /// A fresh temporary directory for one preferences file, with its `Preferences.json`.
    private func preferencesDirectory() throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("Preferences.json"))
    }

    private func readStored(_ file: URL) throws -> Preferences {
        try JSONDecoder().decode(Preferences.self, from: Data(contentsOf: file))
    }

    @MainActor @Test func rapidChangesLeaveTheLastOneOnDisk() async throws {
        let (dir, file) = try preferencesDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, manager) = try viewModelOver(directory: dir)
        var initial = Preferences()
        initial.localPollIntervalSeconds = 11
        try await manager.set(preferences: initial)
        try await manager.writePreferences()
        await vm.preferencesLoaded?.value

        // a burst with the writer never running between the changes: they coalesce
        for i in 1...50 {
            vm.preferences.lowSpaceWarningThresholdGigs = UInt(i)
            vm.preferences.lowSpaceErrorThresholdGigs = UInt(i)
            vm.savePreferences()
        }
        await vm.flushPreferenceSaves()
        #expect(try readStored(file).lowSpaceWarningThresholdGigs == 50)
        #expect(try readStored(file).lowSpaceErrorThresholdGigs == 50)

        // a burst with the writer running between the changes: the newest still wins
        for i in 51...100 {
            vm.preferences.lowSpaceWarningThresholdGigs = UInt(i)
            vm.savePreferences()
            await Task.yield()
        }
        await vm.flushPreferenceSaves()
        let written = try readStored(file)
        #expect(written.lowSpaceWarningThresholdGigs == 100)
        #expect(written.lowSpaceErrorThresholdGigs == 50)
        #expect(written.localPollIntervalSeconds == 11)

        // the writer takes the preferences as they are when it runs, not the
        // snapshot the change was queued with, so no older value can land last
        vm.preferences.lowSpaceWarningThresholdGigs = 200
        vm.savePreferences()
        vm.preferences.lowSpaceWarningThresholdGigs = 201
        await vm.flushPreferenceSaves()
        #expect(try readStored(file).lowSpaceWarningThresholdGigs == 201)
    }

    @MainActor @Test func eachSettingChangeSaves() async throws {
        let (dir, file) = try preferencesDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, _) = try viewModelOver(directory: dir)
        await vm.preferencesLoaded?.value

        // "Check Every": the field clamps, then saves
        vm.preferences.localPollIntervalSeconds = 17
        vm.sanitizePreferences()
        vm.update()
        await vm.flushPreferenceSaves()
        #expect(try readStored(file).localPollIntervalSeconds == 17)

        // the range picker: saved in preferences (decision 4528)
        vm.preferences.historyRange = .days7
        vm.update()
        await vm.flushPreferenceSaves()
        #expect(try readStored(file).historyRange == .days7)

        // "Say Warnings" and "Say Errors"
        vm.preferences.soundVoiceOnWarnings = false
        vm.update()
        await vm.flushPreferenceSaves()
        #expect(try readStored(file).soundVoiceOnWarnings == false)
        vm.preferences.soundVoiceOnErrors = false
        vm.update()
        await vm.flushPreferenceSaves()
        #expect(try readStored(file).soundVoiceOnErrors == false)
        // the earlier values are still there
        #expect(try readStored(file).localPollIntervalSeconds == 17)
    }

    @MainActor @Test func terminationWritesLatestPreferences() async throws {
        let (dir, file) = try preferencesDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, manager) = try viewModelOver(directory: dir)
        var loaded = Preferences()
        loaded.localPollIntervalSeconds = 11
        try await manager.set(preferences: loaded)
        try await manager.writePreferences()
        await vm.preferencesLoaded?.value
        #expect(vm.preferences.localPollIntervalSeconds == 11)

        // an edit that was never saved, then quit
        vm.preferences.localPollIntervalSeconds = 23
        vm.saveOnTermination()
        #expect(try readStored(file).localPollIntervalSeconds == 23)
        // the wait at termination stays bounded
        #expect(ViewModel.terminationSaveTimeout == 5)
    }

    @MainActor @Test func terminationBeforeLoadKeepsExistingFile() async throws {
        let (dir, file) = try preferencesDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, manager) = try viewModelOver(directory: dir, loadDelayNanoseconds: 1_000_000_000)
        var loaded = Preferences()
        loaded.localPollIntervalSeconds = 11
        loaded.legendFontSize = 13
        loaded.maxDataAgeMinutes = 7
        try await manager.set(preferences: loaded)
        try await manager.writePreferences()
        let before = try Data(contentsOf: file)

        // quitting before the load has finished leaves the file alone
        vm.saveOnTermination()
        #expect(try Data(contentsOf: file) == before)

        // an early save writes nothing until the load is done ...
        vm.preferences.localPollIntervalSeconds = 23
        vm.savePreferences()
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(try Data(contentsOf: file) == before)
        // ... and then writes the stored preferences, not the defaults
        await vm.preferencesLoaded?.value
        await vm.flushPreferenceSaves()
        let written = try readStored(file)
        #expect(written.localPollIntervalSeconds == 11)
        #expect(written.legendFontSize == 13)
        #expect(written.maxDataAgeMinutes == 7)
    }

    @MainActor @Test func demoWritesNothing() async throws {
        let (dir, file) = try preferencesDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = try #require(PreferenceManager(directory: dir))
        let vm = ViewModel(demo: true)
        vm.preferenceManager = manager
        vm.persistsToDisk = true
        vm.savePreferences()
        await vm.flushPreferenceSaves()
        vm.saveOnTermination()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor @Test func localLoopNeverWaitsLessThanOneSecond() {
        let vm = ViewModel()
        vm.preferences.localPollIntervalSeconds = 0
        #expect(vm.preferences.localPollIntervalSeconds == 1)
        #expect(vm.currentLocalPollInterval >= 1)
        #expect(ViewModel.effectiveLocalInterval(0) == 1)
        #expect(ViewModel.effectiveLocalInterval(-5) == 1)
        #expect(ViewModel.effectiveNetworkInterval(0) == 5)
    }
}
