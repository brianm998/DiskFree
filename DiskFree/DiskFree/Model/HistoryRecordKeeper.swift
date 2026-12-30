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
 raw samples) is migrated in memory through the same summarising code,
 including the keys of volumes that are not connected.  The legacy file is
 never deleted or rewritten, so a failed or interrupted migration destroys
 nothing and the next launch migrates again; the migrated stores reach disk
 with the next regular record save.

 */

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
    }

    /// the file format version this keeper writes
    static let formatVersion = 1

    nonisolated let recordsFilename: String
    nonisolated let legacyFilename: String

    /// number of completed writes (for tests)
    private(set) var saveCount = 0

    /// `directory` defaults to the user's Documents folder.
    init?(directory: URL?, newFilename: String, legacyFilename: String) {
        guard let dir = directory ?? FileManager.default.urls(for: .documentDirectory,
                                                              in: .userDomainMask).last
        else { return nil }
        self.recordsFilename = dir.appendingPathComponent(newFilename).path
        self.legacyFilename = dir.appendingPathComponent(legacyFilename).path
    }

    public static func local(directory: URL? = nil) -> HistoryRecordKeeper? {
        HistoryRecordKeeper(directory: directory,
                            newFilename: Kind.local.newFilename,
                            legacyFilename: Kind.local.legacyFilename)
    }

    public static func network(directory: URL? = nil) -> HistoryRecordKeeper? {
        HistoryRecordKeeper(directory: directory,
                            newFilename: Kind.network.newFilename,
                            legacyFilename: Kind.network.legacyFilename)
    }

    /// The stores: the new file when it parses, otherwise the legacy records
    /// file summarised in memory, otherwise empty.  A corrupt new file falls
    /// back to the legacy file when one is present (tolerant decoding,
    /// decision 4522); a corrupt legacy file throws, leaving it untouched.
    func loadRecords() async throws -> [String: VolumeHistory] {
        let fm = FileManager.default
        if fm.fileExists(atPath: recordsFilename) {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: recordsFilename))
                let envelope = try JSONDecoder().decode(Envelope.self, from: data)
                guard envelope.version == Self.formatVersion else {
                    throw HistoryRecordError.unsupportedVersion(envelope.version)
                }
                return envelope.records
            } catch {
                Log.persistence.error("cannot load \(self.recordsFilename, privacy: .public), falling back to the legacy file: \(error, privacy: .public)")
            }
        }
        // no new file (or it could not be decoded): migrate the legacy records
        guard fm.fileExists(atPath: legacyFilename) else { return [:] }
        let data = try Data(contentsOf: URL(fileURLWithPath: legacyFilename))
        let legacy = try JSONDecoder().decode([String: [SizeInfo]].self, from: data)
        return Self.migrate(legacy)
    }

    func save(records: [String: VolumeHistory]) async throws {
        let envelope = Envelope(version: Self.formatVersion, records: records)
        let jsonData = try JSONEncoder().encode(envelope)
        try jsonData.write(to: URL(fileURLWithPath: recordsFilename), options: [.atomic])
        saveCount += 1
    }

    /// Summarises legacy raw-sample records into stores.  Never touches the
    /// legacy file, so a failed migration destroys nothing.
    static func migrate(_ legacy: [String: [SizeInfo]]) -> [String: VolumeHistory] {
        legacy.mapValues { VolumeHistory.seeded(with: $0) }
    }

    enum HistoryRecordError: Error {
        case unsupportedVersion(Int)
    }

    private struct Envelope: Codable {
        var version: Int
        var records: [String: VolumeHistory]
    }
}