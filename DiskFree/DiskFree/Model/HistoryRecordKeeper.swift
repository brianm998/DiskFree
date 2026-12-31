import Foundation

/*

 Keeps the tiered history of one kind of volume (local or network) on file
 (decision 4528).  One implementation for both kinds; the kind only decides
 the file names.

 The new file (`LocalVolumeHistory.json` / `NetworkVolumeHistory.json`)
 holds a versioned envelope of per-key `VolumeHistory` stores, written
 atomically on the existing save cadence.  When it is missing or cannot be
 decoded, the legacy file the previous version wrote
 (`LocalVolumeRecords.json` / `NetworkVolumeRecords.json`, a dictionary of
 raw samples) is migrated in memory through the same summarising code, at the
 poll interval that kind of volume is polled at, including the keys of
 volumes that are not connected.  The legacy file is never deleted or
 rewritten, so a failed or interrupted migration destroys nothing and the next
 launch migrates again; the migrated stores reach disk with the next regular
 record save.

 A file is never thrown away because one value in it is bad.  Each volume is
 decoded on its own and only a volume that cannot be decoded is skipped, and
 inside a volume only the entry that cannot be decoded.  Before a file that
 could not be read in full — or one a newer version wrote — is replaced, a
 copy of it is kept beside it, so a damaged file can be looked at afterwards.
 A file that exists but cannot be read at all is not written over in that
 run, also not by another keeper object for the same file: the manager's
 keeper loads it and the view model's saves it, and both know the run.

 */

/// The history files that could not be read in this process run: a file that
/// exists but cannot be read (an I/O or permission error) is not written over
/// in that run — and the run outlives any one keeper object, so the manager's
/// keeper (which loads) and the view model's keeper (which saves) agree on
/// it.  A new launch starts clean and reads the file again.
final class UnreadableHistoryFiles: @unchecked Sendable {
    static let shared = UnreadableHistoryFiles()
    private let lock = NSLock()
    private var paths: Set<String> = []

    func mark(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        paths.insert(path)
    }

    func contains(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return paths.contains(path)
    }
}

public actor HistoryRecordKeeper {

    public enum Kind: String, Sendable, CaseIterable {
        case local
        case network

        var newFilename: String {
            switch self {
            case .local: "LocalVolumeHistory.json"
            case .network: "NetworkVolumeHistory.json"
            }
        }

        var legacyFilename: String {
            switch self {
            case .local: "LocalVolumeRecords.json"
            case .network: "NetworkVolumeRecords.json"
            }
        }

        /// The poll interval this kind's loop really runs at unless the
        /// preference says otherwise: the migration summarises the legacy
        /// samples with it, so a migrated bucket's gap rule is the one the
        /// live store uses (decision 4512).
        var defaultPollInterval: TimeInterval {
            switch self {
            case .local: TimeInterval(Preferences().localPollIntervalSeconds)
            case .network: TimeInterval(Preferences().networkPollIntervalSeconds)
            }
        }
    }

    /// the file format version this keeper writes.  Version 2 dropped the gap
    /// marks version 1 made against a four-second poll interval whatever the
    /// volume was polled at: they are cleared on reading, the values stay.
    static let formatVersion = 2

    nonisolated let recordsFilename: String
    nonisolated let legacyFilename: String

    /// the poll interval the records are taken at: the migration summarises
    /// the legacy samples with it
    private var pollInterval: TimeInterval

    /// number of completed writes (for tests)
    private(set) var saveCount = 0

    /// The poll interval this kind of volume is polled at: the migration
    /// summarises the legacy samples with it.  `directory` defaults to the
    /// user's Documents folder.
    init?(directory: URL?, newFilename: String, legacyFilename: String,
          pollInterval: TimeInterval) {
        guard let dir = directory ?? FileManager.default.urls(for: .documentDirectory,
                                                              in: .userDomainMask).last
        else { return nil }
        self.recordsFilename = dir.appendingPathComponent(newFilename).path
        self.legacyFilename = dir.appendingPathComponent(legacyFilename).path
        self.pollInterval = pollInterval
    }

    /// The interval the records are taken at, once the preference is known
    /// (the migration of the legacy file uses it).
    func setPollInterval(_ interval: TimeInterval) {
        pollInterval = interval
    }

    public static func local(directory: URL? = nil) -> HistoryRecordKeeper? {
        HistoryRecordKeeper(directory: directory,
                            newFilename: Kind.local.newFilename,
                            legacyFilename: Kind.local.legacyFilename,
                            pollInterval: Kind.local.defaultPollInterval)
    }

    public static func network(directory: URL? = nil) -> HistoryRecordKeeper? {
        HistoryRecordKeeper(directory: directory,
                            newFilename: Kind.network.newFilename,
                            legacyFilename: Kind.network.legacyFilename,
                            pollInterval: Kind.network.defaultPollInterval)
    }

    /// The stores: the new file when it can be read, otherwise the legacy
    /// records file summarised in memory, otherwise empty.
    ///
    /// Only a volume that cannot be decoded is skipped, and only the entry
    /// that cannot be decoded is skipped inside one (a damaged value must not
    /// take the whole history with it).  A file this version cannot read at
    /// all — a newer version wrote it, say — falls back to the legacy file
    /// when one is present (tolerant decoding, decision 4522), and the file
    /// is kept aside before this run replaces it.  A corrupt legacy file
    /// throws, leaving it untouched.
    func loadRecords() async throws -> [String: VolumeHistory] {
        let fm = FileManager.default
        if fm.fileExists(atPath: recordsFilename) {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: recordsFilename))
                let envelope = try Self.decodeEnvelope(data)
                if envelope.version > Self.formatVersion {
                    // a newer version wrote this file: it is not this version's
                    // to read, and not this version's to overwrite without a
                    // copy (save keeps one aside)
                    Log.persistence.error("\(self.recordsFilename, privacy: .public) was written by version \(envelope.version, privacy: .public), falling back to the legacy file")
                } else if envelope.version < Self.formatVersion {
                    var records = envelope.records
                    if envelope.version < 2 {
                        // version 1 marked a gap against a four-second poll
                        // interval whatever the volume was polled at, so every
                        // bucket of a share polled every 30 seconds was marked
                        // and its line fell apart into points.  The marks are
                        // wrong and are cleared; the values stay, and a real
                        // gap still shows because the chart sees the missing
                        // bucket.
                        for key in records.keys { records[key]?.clearGapMarks() }
                    }
                    return records
                } else {
                    return envelope.records
                }
            } catch let error as HistoryRecordError {
                // the file reads but is not a file of this shape: it is kept
                // aside before this run replaces it (see save)
                Log.persistence.error("cannot read \(self.recordsFilename, privacy: .public), falling back to the legacy file: \(error, privacy: .public)")
            } catch {
                // the file is there but cannot be read at all: an I/O or
                // permission error.  Nothing is written over it in this run —
                // and the run outlives this keeper object: the view model
                // saves through a keeper of its own, so the file is recorded
                // as unreadable for the whole run.
                Log.persistence.error("cannot read \(self.recordsFilename, privacy: .public): \(error, privacy: .public)")
                UnreadableHistoryFiles.shared.mark(recordsFilename)
            }
        }
        // no new file (or it could not be read): migrate the legacy records
        guard fm.fileExists(atPath: legacyFilename) else { return [:] }
        let data = try Data(contentsOf: URL(fileURLWithPath: legacyFilename))
        let legacy = try JSONDecoder().decode([String: [SizeInfo]].self, from: data)
        return Self.migrate(legacy, pollInterval: pollInterval)
    }

    func save(records: [String: VolumeHistory]) async throws {
        guard !UnreadableHistoryFiles.shared.contains(recordsFilename) else {
            // the file could not be read at load: this run does not write over
            // it, also when another keeper object (the view model's) makes the
            // save and the file reads fine again by now
            Log.persistence.error("not writing \(self.recordsFilename, privacy: .public): the file there could not be read this run")
            return
        }
        guard keepExistingFileAside() else {
            // the file exists but cannot be read: this run does not write over it
            Log.persistence.error("not writing \(self.recordsFilename, privacy: .public): the file there cannot be read")
            return
        }
        let envelope = Envelope(version: Self.formatVersion, records: records)
        let jsonData = try JSONEncoder().encode(envelope)
        try jsonData.write(to: URL(fileURLWithPath: recordsFilename), options: [.atomic])
        saveCount += 1
    }

    /// Summarises legacy raw-sample records into stores, at the poll interval
    /// that kind of volume is polled at.  Never touches the legacy file, so a
    /// failed migration destroys nothing.
    static func migrate(_ legacy: [String: [SizeInfo]], pollInterval: TimeInterval) -> [String: VolumeHistory] {
        legacy.mapValues { VolumeHistory.seeded(with: $0, pollInterval: pollInterval) }
    }

    enum HistoryRecordError: Error {
        case unreadable
    }

    private struct Envelope: Codable {
        var version: Int
        var records: [String: VolumeHistory]
    }

    /// What the file on disk holds: its version and its stores.
    private struct Decoded {
        var version: Int
        var records: [String: VolumeHistory]
    }

    /// Decodes the file, one volume at a time: a volume that cannot be decoded
    /// is logged and skipped, the ones around it are kept.
    private static func decodeEnvelope(_ data: Data) throws -> Decoded {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = (object["version"] as? NSNumber)?.intValue,
              let raw = object["records"] as? [String: Any]
        else {
            throw HistoryRecordError.unreadable
        }
        var records: [String: VolumeHistory] = [:]
        for (key, value) in raw {
            guard let history = try? VolumeHistory.decodeSkippingDamagedEntries(from: value)
            else {
                Log.persistence.error("cannot read the stored history of \(key, privacy: .public), skipping it")
                continue
            }
            records[key] = history
        }
        return Decoded(version: version, records: records)
    }

    // MARK: keeping a file that must not be lost

    /// Looks at the file that is already there and keeps a copy of it beside
    /// the new one before this run replaces it: a file that could not be read
    /// in full, or one a newer version wrote.  Returns false when the file
    /// must not be written over at all, because it exists but cannot be read.
    /// An existing copy is never replaced: the first one is kept.
    private func keepExistingFileAside() -> Bool {
        guard FileManager.default.fileExists(atPath: recordsFilename) else { return true }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: recordsFilename))
        } catch {
            // the file is there but cannot be read at all: this run leaves it
            // be, and every other keeper of the file in this run too
            UnreadableHistoryFiles.shared.mark(recordsFilename)
            return false
        }
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data) {
            if envelope.version > Self.formatVersion {
                copyAside(data, to: newerVersionFilename, why: "written by a newer version")
            }
            // a file that decodes whole is not damaged: nothing to keep
            return true
        }
        copyAside(data, to: damagedFilename, why: "damaged")
        return true
    }

    /// Keeps `data` at `path` beside the history file, unless a copy is
    /// already there: the first copy is the one kept.
    private func copyAside(_ data: Data, to path: String, why: String) {
        let target = URL(fileURLWithPath: path)
        guard !FileManager.default.fileExists(atPath: target.path) else { return }
        do {
            try data.write(to: target)
            Log.persistence.error("kept a copy of \(self.recordsFilename, privacy: .public) (\(why, privacy: .public)) at \(target.path, privacy: .public)")
        } catch {
            Log.persistence.error("cannot keep a copy of \(self.recordsFilename, privacy: .public): \(error, privacy: .public)")
        }
    }

    /// the name a file that could not be read in full is kept under, one copy
    /// per kind
    nonisolated var damagedFilename: String {
        Self.damagedName(for: recordsFilename)
    }

    /// the name a file a newer version wrote is kept under
    nonisolated var newerVersionFilename: String {
        Self.newerVersionName(for: recordsFilename)
    }

    /// the name a copy is kept under, beside the file it is a copy of
    private static func copyName(for path: String, suffix: String) -> String {
        let url = URL(fileURLWithPath: path)
        let base = url.deletingPathExtension().lastPathComponent + suffix + ".json"
        return url.deletingLastPathComponent().appendingPathComponent(base).path
    }

    private static func damagedName(for path: String) -> String {
        copyName(for: path, suffix: ".damaged")
    }

    private static func newerVersionName(for path: String) -> String {
        copyName(for: path, suffix: ".from-newer-version")
    }
}