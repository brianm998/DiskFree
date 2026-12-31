import Testing
import Foundation
@testable import DiskFree

/// Persistence and migration of the tiered history (decision 4528).  Every
/// test uses its own temporary directory; the real Documents folder is never
/// read or written.
struct HistoryRecordKeeperTests {
    func sample(_ t: TimeInterval, free: Int = 500) -> SizeInfo {
        let g = SizeInfo.oneGiga
        return SizeInfo(importantCapacity: free * g, opportunisticCapacity: free * g,
                        totalCapacity: 1000 * g, timestamp: t)
    }

    func tempDir(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url)
    }

    /// The current files (`LocalVolumeRecords.json` /
    /// `NetworkVolumeRecords.json`, a dictionary of raw samples) are migrated,
    /// including the keys of volumes that are not connected, and the legacy
    /// file is left untouched.
    @Test func migratesCurrentFilesIncludingDisconnectedVolumes() async throws {
        for kind in [HistoryRecordKeeper.Kind.local, .network] {
            let dir = try tempDir()
            let legacyURL = dir.appendingPathComponent(kind.legacyFilename)
            let legacy: [String: [SizeInfo]] = [
                "UUID-AAAA": [sample(10), sample(14)],          // connected, by key
                "/Volumes/Gone": [sample(100), sample(104)],    // unplugged for a week
                "": [],                                          // a key without samples
            ]
            try writeJSON(legacy, to: legacyURL)
            let before = try Data(contentsOf: legacyURL)

            let keeper = try #require(kind == .local
                ? HistoryRecordKeeper.local(directory: dir)
                : HistoryRecordKeeper.network(directory: dir))
            let records = try await keeper.loadRecords()

            #expect(records.keys.sorted() == ["", "/Volumes/Gone", "UUID-AAAA"])
            #expect(records["UUID-AAAA"]?.storedCount == 2)
            #expect(records["UUID-AAAA"]?.newest == 14)
            #expect(records["/Volumes/Gone"]?.newest == 104)
            #expect(records[""]?.storedCount == 0)
            // the legacy file is never deleted or rewritten
            #expect(try Data(contentsOf: legacyURL) == before)
            // nothing was written yet: the migrated stores reach disk with the
            // next regular save
            #expect(!FileManager.default.fileExists(atPath: keeper.recordsFilename))
        }
    }

    @Test func savedRecordsLoadBack() async throws {
        let dir = try tempDir()
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        let history = VolumeHistory.seeded(with: [sample(10), sample(14), sample(18)], pollInterval: 4)
        try await keeper.save(records: ["/mnt/x": history])
        #expect(await keeper.saveCount == 1)
        let records = try await keeper.loadRecords()
        #expect(records["/mnt/x"]?.storedCount == history.storedCount)
        #expect(records["/mnt/x"]?.newest == history.newest)
        #expect(records["/mnt/x"]?.raw == history.raw)
    }

    /// A corrupt new file falls back to the legacy file when one is present
    /// (tolerant decoding, decision 4522); the legacy file is left alone.
    @Test func corruptNewFileFallsBackToLegacy() async throws {
        let dir = try tempDir()
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        try Data("not json".utf8).write(to: URL(fileURLWithPath: keeper.recordsFilename))
        let legacyURL = URL(fileURLWithPath: keeper.legacyFilename)
        try writeJSON(["/mnt/x": [sample(10), sample(14)]], to: legacyURL)

        let records = try await keeper.loadRecords()
        #expect(records["/mnt/x"]?.storedCount == 2)
    }

    /// A file written by a newer version takes the legacy file instead of
    /// failing the load.
    @Test func unknownVersionFallsBackToLegacy() async throws {
        let dir = try tempDir()
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        struct Future: Encodable { var version = 99; var records: [String: Int] = [:] }
        try writeJSON(Future(), to: URL(fileURLWithPath: keeper.recordsFilename))
        try writeJSON(["/mnt/x": [sample(10)]], to: URL(fileURLWithPath: keeper.legacyFilename))
        let records = try await keeper.loadRecords()
        #expect(records["/mnt/x"]?.storedCount == 1)
    }

    /// A corrupt legacy file (with no new file) throws, and leaves the file
    /// untouched so the next launch can try again.
    @Test func corruptLegacyFileThrowsAndLeavesItAlone() async throws {
        let dir = try tempDir()
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        let legacyURL = URL(fileURLWithPath: keeper.legacyFilename)
        try Data("{corrupt".utf8).write(to: legacyURL)
        let before = try Data(contentsOf: legacyURL)
        await #expect(throws: (any Error).self) {
            _ = try await keeper.loadRecords()
        }
        #expect(try Data(contentsOf: legacyURL) == before)
    }

    /// A failed save (an unwritable directory) destroys nothing: the legacy
    /// file is intact, no new file exists, and the next launch migrates again.
    @Test func failedSaveLeavesLegacyIntact() async throws {
        let dir = try tempDir()
        let ro = dir.appendingPathComponent("ro")
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
        let keeper = try #require(HistoryRecordKeeper.local(directory: ro))
        try writeJSON(["/mnt/x": [sample(10), sample(14)]],
                      to: URL(fileURLWithPath: keeper.legacyFilename))
        // the directory becomes unwritable: the save that would persist the
        // migration fails, and nothing is destroyed
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: ro.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ro.path) }

        // the load migrates in memory; the save that would persist it fails
        let migrated = try await keeper.loadRecords()
        #expect(migrated["/mnt/x"]?.storedCount == 2)
        await #expect(throws: (any Error).self) {
            try await keeper.save(records: migrated)
        }
        #expect(!FileManager.default.fileExists(atPath: keeper.recordsFilename))
        #expect(FileManager.default.fileExists(atPath: keeper.legacyFilename))
    }

    /// A version 1 file measured every bucket's spacing against a four-second
    /// poll interval whatever the volume was polled at, so a share polled
    /// every 30 seconds had every bucket marked.  Version 2 loads it with the
    /// marks cleared and everything else kept.
    @Test func versionOneFileLoadsMarksClearedAndValuesKept() async throws {
        let dir = try tempDir()
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        var history = VolumeHistory()
        var t: TimeInterval = 0
        while t < 3 * 3600 {
            history.appending(sample(t), pollInterval: 30)
            t += 30
        }
        // a version 1 file, with a gap mark that version 1 would have made
        var bucket = try #require(history.bucketsMinute.first)
        bucket.hasGap = true
        history.bucketsMinute[0] = bucket
        let version1: [String: Any] = [
            "version": 1,
            "records": ["UUID-AAAA": try jsonValue(history)],
        ]
        let url = URL(fileURLWithPath: keeper.recordsFilename)
        try JSONSerialization.data(withJSONObject: version1, options: [.prettyPrinted]).write(to: url)

        let records = try await keeper.loadRecords()
        let loaded = try #require(records["UUID-AAAA"])
        #expect(loaded.bucketsMinute.count == history.bucketsMinute.count)
        #expect(loaded.bucketsMinute.allSatisfy { !$0.hasGap })
        #expect(loaded.gapCount == 0)
        // the values are kept
        #expect(loaded.raw == history.raw)
        #expect(loaded.newest == history.newest)
        #expect(loaded.bucketsMinute.map(\.minFree) == history.bucketsMinute.map(\.minFree))
        // and what is saved is version 2
        try await keeper.save(records: records)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect((saved?["version"] as? Int) == 2)
    }

    /// One bad value loses nothing: the other volumes are complete, the damaged
    /// one keeps its good entries, and a copy of the file is kept before this
    /// run replaces it.
    @Test func oneDamagedValueKeepsTheRestOfTheFile() async throws {
        let dir = try tempDir()
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        let url = URL(fileURLWithPath: keeper.recordsFilename)
        let good = VolumeHistory.seeded(with: [sample(10), sample(14), sample(18)], pollInterval: 4)
        let file: [String: Any] = [
            "version": 2,
            "records": [
                "UUID-AAAA": try jsonValue(good),
                // one entry of the raw tier cannot be decoded
                "UUID-BBBB": [
                    "raw": [try jsonValue(sample(20, free: 300)), "not a sample",
                            try jsonValue(sample(24, free: 300))],
                    "bucketsMinute": [], "bucketsTenMinute": [], "bucketsHour": [],
                    "newest": 24.0,
                ] as [String: Any],
                "UUID-CCCC": try jsonValue(good),
            ],
        ]
        let original = try JSONSerialization.data(withJSONObject: file, options: [.prettyPrinted])
        try original.write(to: url)

        let records = try await keeper.loadRecords()
        // the volumes that could be read are complete
        #expect(records["UUID-AAAA"]?.storedCount == good.storedCount)
        #expect(records["UUID-CCCC"]?.storedCount == good.storedCount)
        // the damaged one keeps the entries around the bad one
        let mixed = try #require(records["UUID-BBBB"])
        #expect(mixed.raw.map(\.timestamp) == [20, 24])

        // and the file is kept before this run replaces it
        let copy = URL(fileURLWithPath: keeper.damagedFilename)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        try await keeper.save(records: records)
        #expect(FileManager.default.fileExists(atPath: copy.path))
        #expect(try Data(contentsOf: copy) == original)
        // the copy that is there is not replaced by a worse one
        try await keeper.save(records: [:])
        #expect(try Data(contentsOf: copy) == original)
    }

    /// A file a newer version wrote is never overwritten without a copy, under
    /// a name that says so.
    @Test func newerVersionFileIsKeptAsideBeforeItIsReplaced() async throws {
        let dir = try tempDir()
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        let url = URL(fileURLWithPath: keeper.recordsFilename)
        let file: [String: Any] = ["version": 99, "records": ["UUID-AAAA": [String: Any]()]]
        let original = try JSONSerialization.data(withJSONObject: file)
        try original.write(to: url)
        try writeJSON(["/mnt/x": [sample(10), sample(14)]],
                      to: URL(fileURLWithPath: keeper.legacyFilename))

        // the load falls back to the legacy file (decision 4522)
        let records = try await keeper.loadRecords()
        #expect(records["/mnt/x"]?.storedCount == 2)

        try await keeper.save(records: records)
        let copy = URL(fileURLWithPath: keeper.newerVersionFilename)
        #expect(FileManager.default.fileExists(atPath: copy.path))
        #expect(try Data(contentsOf: copy) == original)
        // the file itself is now this version's
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect((saved?["version"] as? Int) == HistoryRecordKeeper.formatVersion)
    }

    /// A file that exists but cannot be read at all is not written over in
    /// that run.
    @Test func unreadableFileIsNotReplaced() async throws {
        let dir = try tempDir()
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        let url = URL(fileURLWithPath: keeper.recordsFilename)
        let first = ["UUID-AAAA": VolumeHistory.seeded(with: [sample(10)], pollInterval: 4)]
        try await keeper.save(records: first)
        let original = try Data(contentsOf: url)
        let saves = await keeper.saveCount

        // the file cannot be read: permission denied
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }

        let records = try await keeper.loadRecords()
        #expect(records.isEmpty)                       // nothing could be read
        try await keeper.save(records: ["UUID-BBBB": VolumeHistory()])
        #expect(await keeper.saveCount == saves)       // nothing was written
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(try Data(contentsOf: url) == original) // the file is untouched
    }

    /// A file that could not be read at load is not written over in that run,
    /// also when the save is made by a different keeper object for the same
    /// file — the manager's keeper loads it and the view model's saves it —
    /// and the file reads fine again by the time of the save.
    @Test func unreadableFileIsNotReplacedEvenByAnotherKeeper() async throws {
        let dir = try tempDir()
        let loader = try #require(HistoryRecordKeeper.local(directory: dir))
        let saver = try #require(HistoryRecordKeeper.local(directory: dir))
        let url = URL(fileURLWithPath: loader.recordsFilename)
        // a file with some content in it
        var samples: [SizeInfo] = []
        for k in 0..<900 { samples.append(sample(Double(k) * 4)) }
        try await loader.save(records: ["UUID-AAAA":
            VolumeHistory.seeded(with: samples, pollInterval: 4)])
        let original = try Data(contentsOf: url)
        #expect(original.count > 10_000)

        // the file cannot be read at load: permission denied
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        let loaded = try await loader.loadRecords()
        #expect(loaded.isEmpty)

        // the file reads fine again at the first save — but the run does not
        // write over it, also through the saver's different keeper object
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try await saver.save(records: ["UUID-BBBB": VolumeHistory()])
        #expect(await saver.saveCount == 0)
        #expect(try Data(contentsOf: url) == original)
    }

    /// The JSON value of an encodable history, as it is stored in the file.
    func jsonValue<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    @Test func emptyDirectoryLoadsEmpty() async throws {
        let dir = try tempDir()
        let keeper = try #require(HistoryRecordKeeper.network(directory: dir))
        #expect(try await keeper.loadRecords().isEmpty)
    }
}