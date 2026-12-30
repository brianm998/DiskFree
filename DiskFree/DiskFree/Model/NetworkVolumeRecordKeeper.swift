import Foundation

/*

 Keeps the known network shares on file.  Volume records live in
 `HistoryRecordKeeper` (decision 4528); this keeper only stores the shares
 remembered across runs, so idle automounted ones are probed (and remounted)
 after a relaunch.

 */

public actor NetworkVolumeRecordKeeper {

    /// number of completed writes (for tests)
    private(set) var saveCount = 0

    let knownFilename: String

    /// `directory` defaults to the user's Documents folder.
    init?(directory: URL? = nil) {
        guard let dir = directory ?? FileManager.default.urls(for: .documentDirectory,
                                                              in: .userDomainMask).last
        else { return nil }
        self.knownFilename = dir.appendingPathComponent("NetworkVolumesKnown.json").path
    }

    func loadKnown() async throws -> [KnownNetworkVolume] {
        guard FileManager.default.fileExists(atPath: knownFilename) else { return [] }
        let data = try Data(contentsOf: URL(fileURLWithPath: knownFilename))
        return try JSONDecoder().decode([KnownNetworkVolume].self, from: data)
    }

    func save(known: [KnownNetworkVolume]) async throws {
        let data = try JSONEncoder().encode(known)
        try data.write(to: URL(fileURLWithPath: knownFilename), options: [.atomic])
        saveCount += 1
    }
}

/// A share remembered across runs, with when it last produced a sample
struct KnownNetworkVolume: Codable, Sendable, Equatable {
    var volume: NetworkVolume
    var lastSample: TimeInterval
}