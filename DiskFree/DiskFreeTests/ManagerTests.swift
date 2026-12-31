import Testing
import Foundation
@testable import DiskFree

struct ManagerTests {
    func vol(_ name: String, _ path: String) -> LocalVolume {
        LocalVolume(name: name, mountPoint: path, userVisibleMountPoint: path,
                    isInternal: true, isEjectable: false)
    }

    let bad = "/Volumes/does-not-exist-\(UUID().uuidString)"

    @Test func failingVolumeFirstDoesNotAbortPoll() async throws {
        let m = Manager()
        await m.set(volumes: [vol("bad", bad), vol("good", "/")])
        let records = try await m.recordLocalVolumeSizes()
        #expect(records["/"]?.count == 1)
        #expect(records[bad] == nil)
    }

    @Test func failingVolumeLastDoesNotAbortPoll() async throws {
        let m = Manager()
        await m.set(volumes: [vol("good", "/"), vol("bad", bad)])
        let records = try await m.recordLocalVolumeSizes()
        #expect(records["/"]?.count == 1)
    }

    @Test func recoversOnNextPoll() async throws {
        let m = Manager()
        await m.set(volumes: [vol("v", bad)])
        let first = try await m.recordLocalVolumeSizes()
        #expect(first[bad] == nil)
        await m.set(volumes: [vol("v", "/")])
        let second = try await m.recordLocalVolumeSizes()
        #expect(second["/"]?.count == 1)
    }
}

extension LocalProbeSeam {
    static func fake(mountOn: @escaping @Sendable (String) -> String,
                     capacity: @escaping @Sendable (String) -> (important: Int, opportunistic: Int)? = { _ in (900, 950) },
                     uuid: @escaping @Sendable (String) -> String? = { _ in nil },
                     statfs: (@Sendable (String) -> Void)? = nil,
                     free: Int = 800, total: Int = 1000) -> LocalProbeSeam
    {
        LocalProbeSeam(
            statfs: { path, ts in
                statfs?(path)
                return LocalStatfs(mountOn: mountOn(path),
                                   size: SizeInfo(importantCapacity: free, opportunisticCapacity: free,
                                                  totalCapacity: total, timestamp: ts))
            },
            capacity: capacity, uuid: uuid)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    private var live = 0
    private(set) var maxLive = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    func hit() { lock.lock(); n += 1; lock.unlock() }
    func enter() { lock.lock(); live += 1; maxLive = max(maxLive, live); lock.unlock() }
    func leave() { lock.lock(); live -= 1; lock.unlock() }
}

struct LocalProbeTests {
    func vol(_ name: String, _ path: String, uuid: String? = nil) -> LocalVolume {
        LocalVolume(name: name, mountPoint: path, userVisibleMountPoint: path,
                    isInternal: true, isEjectable: true, uuid: uuid)
    }

    @Test func stalledVolumeDelaysNeitherOthersNorNetworkPoll() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let m = Manager()
        await m.setLocalProbe(.fake(mountOn: { $0 }, statfs: { if $0 == "/hung" { release.wait() } }),
                              timeout: 0.5)
        await m.set(volumes: [vol("h", "/hung"), vol("a", "/a"), vol("b", "/b")])
        let net = NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p",
                                localMount: "/Volumes/n", type: "smbfs")
        await m.setOverrides(mountListing: { [net] }, networkSize: { _, ts in
            SizeInfo(importantCapacity: 1, opportunisticCapacity: 1, totalCapacity: 2, timestamp: ts)
        })
        let start = Date()
        async let local = m.recordLocalVolumeSizes()
        async let network = m.recordNetworkVolumeSizes()
        let (records, (_, netRecords)) = try await (local, network)
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(records["/a"]?.count == 1)
        #expect(records["/b"]?.count == 1)
        #expect(records["/hung"] == nil)
        #expect(netRecords["/Volumes/n"]?.count == 1)
    }

    @Test func atMostOneProbePerVolumeInFlight() async throws {
        let release = DispatchSemaphore(value: 0)
        let c = Counter()
        let m = Manager()
        await m.setLocalProbe(.fake(mountOn: { $0 }, statfs: { _ in
            c.enter(); c.hit(); release.wait(); c.leave()
        }), timeout: 0.2)
        await m.set(volumes: [vol("h", "/hung")])
        _ = try await m.recordLocalVolumeSizes()
        _ = try await m.recordLocalVolumeSizes()
        _ = try await m.recordLocalVolumeSizes()
        #expect(c.count == 1)
        #expect(c.maxLive == 1)
        release.signal()
    }

    @Test func importantUsageLookedUpOncePerMinutePerVolume() async throws {
        let c = Counter()
        let now = Locked(Date())
        let m = Manager()
        await m.setClock { now.value }
        await m.setLocalProbe(.fake(mountOn: { $0 }, capacity: { _ in c.hit(); return (900, 950) }))
        await m.set(volumes: [vol("a", "/a")])
        var records = try await m.recordLocalVolumeSizes()
        now.value += 4
        _ = try await m.recordLocalVolumeSizes()
        now.value += 4
        records = try await m.recordLocalVolumeSizes()
        #expect(c.count == 1)
        // purgeable offset (900 - 800) is applied to the statfs value
        #expect(records["/a"]?.last?.importantCapacity == 900)
        #expect(records["/a"]?.last?.opportunisticCapacity == 950)
        now.value += 60
        _ = try await m.recordLocalVolumeSizes()
        #expect(c.count == 2)
    }

    // macOS answers 0 for both important and opportunistic capacity on some
    // healthy volumes (measured on an external APFS drive used as a Time
    // Machine destination); the offset must not then read 0 bytes free.
    @Test func zeroCapacityLookupOnVolumeWithFreeSpaceUsesStatfs() async throws {
        let now = Locked(Date())
        let m = Manager()
        await m.setClock { now.value }
        await m.setLocalProbe(.fake(mountOn: { $0 }, capacity: { _ in (0, 0) }))
        await m.set(volumes: [vol("a", "/a")])
        let records = try await m.recordLocalVolumeSizes()
        #expect(records["/a"]?.last?.importantCapacity == 800)
        #expect(records["/a"]?.last?.opportunisticCapacity == 800)
    }

    @Test func zeroOpportunisticLookupKeepsImportantCapacity() async throws {
        let now = Locked(Date())
        let m = Manager()
        await m.setClock { now.value }
        await m.setLocalProbe(.fake(mountOn: { $0 }, capacity: { _ in (900, 0) }))
        await m.set(volumes: [vol("a", "/a")])
        let records = try await m.recordLocalVolumeSizes()
        #expect(records["/a"]?.last?.importantCapacity == 900)
        #expect(records["/a"]?.last?.opportunisticCapacity == 900)
    }

    @Test func fullVolumeWithZeroCapacityLookupStillReportsZeroFree() async throws {
        let now = Locked(Date())
        let m = Manager()
        await m.setClock { now.value }
        await m.setLocalProbe(.fake(mountOn: { $0 }, capacity: { _ in (0, 0) }, free: 0))
        await m.set(volumes: [vol("a", "/a")])
        let records = try await m.recordLocalVolumeSizes()
        #expect(records["/a"]?.last?.importantCapacity == 0)
        #expect(records["/a"]?.last?.opportunisticCapacity == 0)
    }

    @Test func zeroCapacityLookupIsStoredAndRunsOncePerInterval() async throws {
        let c = Counter()
        let now = Locked(Date())
        let m = Manager()
        await m.setClock { now.value }
        await m.setLocalProbe(.fake(mountOn: { $0 }, capacity: { _ in c.hit(); return (0, 0) }))
        await m.set(volumes: [vol("a", "/a")])
        _ = try await m.recordLocalVolumeSizes()
        now.value += 4
        let records = try await m.recordLocalVolumeSizes()
        #expect(c.count == 1)
        #expect(records["/a"]?.last?.importantCapacity == 800)
    }

    @Test func wrongMountPointRecordsNothingAndRequestsRelist() async throws {
        let m = Manager()
        await m.setLocalProbe(.fake(mountOn: { _ in "/" }))
        await m.set(volumes: [vol("x", "/Volumes/x")])
        let records = try await m.recordLocalVolumeSizes()
        #expect(records["/Volumes/x"] == nil)
        #expect(await m.takeRelistRequest())
        #expect(await m.takeRelistRequest() == false)
    }

    @Test func wrongUUIDRecordsNothing() async throws {
        let m = Manager()
        let good = UUID().uuidString
        await m.setLocalProbe(.fake(mountOn: { $0 }, uuid: { _ in UUID().uuidString }))
        await m.set(volumes: [vol("x", "/Volumes/x", uuid: good)])
        let records = try await m.recordLocalVolumeSizes()
        #expect(records[good] == nil)
        #expect(await m.takeRelistRequest())
    }
}

final class Locked<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

struct VolumeKeyTests {
    func vol(_ name: String, _ path: String, uuid: String? = nil) -> LocalVolume {
        LocalVolume(name: name, mountPoint: path, userVisibleMountPoint: path,
                    isInternal: true, isEjectable: false, uuid: uuid)
    }
    let u1 = UUID().uuidString, u2 = UUID().uuidString

    func tempDir() throws -> String {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.path
    }

    @Test func keyIsUUIDOrMountPoint() {
        #expect(vol("a", "/Volumes/a", uuid: u1).key == u1)
        #expect(vol("a", "/Volumes/a").key == "/Volumes/a")
        #expect(vol("a", "/Volumes/a", uuid: u1) != vol("a", "/Volumes/a 1", uuid: u2))
        #expect(vol("a", "/Volumes/a", uuid: u1) == vol("b", "/Volumes/b", uuid: u1))
    }

    @Test func sameNamedVolumesKeepSeparateRecordsWithoutDuplicateTimestamps() async throws {
        let m = Manager()
        // temp dirs are not mount points, so stand in for statfs
        await m.setLocalProbe(.fake(mountOn: { $0 }))
        await m.set(volumes: [vol("Untitled", try tempDir(), uuid: u1),
                              vol("Untitled", try tempDir(), uuid: u2)])
        _ = try await m.recordLocalVolumeSizes()
        let records = try await m.recordLocalVolumeSizes()
        #expect(records.count == 2)
        #expect(records[u1]?.count == 2)
        #expect(records[u2]?.count == 2)
        for list in records.values {
            #expect(Set(list.map(\.timestamp)).count == list.count)
        }
    }

    @Test func nameKeysMigrateWhenUnique() {
        let s = SizeInfo(importantCapacity: 1, opportunisticCapacity: 1, totalCapacity: 2, timestamp: 1)
        let vols = [vol("A", "/Volumes/A", uuid: u1), vol("Dup", "/Volumes/D1", uuid: u2),
                    vol("Dup", "/Volumes/D2", uuid: UUID().uuidString)]
        let stored: LocalVolumeRecords = ["A": [s], "Dup": [s], "Gone": [s], u2: [s]]
        let out = Manager.migrateNameKeys(stored, volumes: vols) { a, b in a + b }
        #expect(Set(out.keys) == [u1, u2])
    }
}

struct NetworkPollTests {
    func nv(_ mount: String) -> NetworkVolume {
        NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p", localMount: mount, type: "smbfs")
    }

    @Test func previouslySeenVolumeStillPolledWhenMissingFromMount() async throws {
        let a = nv("/Volumes/a"), b = nv("/Volumes/b")
        let listings = Listings([[a, b], [a]])
        let m = Manager()
        await m.setOverrides(
            mountListing: { await listings.next() },
            networkSize: { _, ts in
                SizeInfo(importantCapacity: 1, opportunisticCapacity: 1, totalCapacity: 2, timestamp: ts)
            })
        _ = try await m.recordNetworkVolumeSizes()
        let (vols, records) = try await m.recordNetworkVolumeSizes()
        #expect(vols.map(\.localMount) == ["/Volumes/a", "/Volumes/b"])
        #expect(records["/Volumes/b"]?.count == 2)
        #expect(records["/Volumes/a"]?.count == 2)
    }
}

struct NetworkProbeTests {
    @Test func hungProbeTimesOutAndOthersStillReport() async throws {
        let hung = NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p",
                                 localMount: "/Volumes/hung", type: "smbfs")
        let ok = NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p",
                               localMount: "/Volumes/ok", type: "smbfs")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let m = Manager()
        await m.setProbeOverride({ path, ts in
            if path == "/Volumes/hung" { release.wait() }
            return SizeInfo(importantCapacity: 1, opportunisticCapacity: 1, totalCapacity: 2, timestamp: ts)
        }, timeout: 0.5)
        await m.setOverrides(mountListing: { [hung, ok] }, networkSize: nil)
        let start = Date()
        let (_, records) = try await m.recordNetworkVolumeSizes()
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(records["/Volumes/ok"]?.count == 1)
        #expect(records["/Volumes/hung"] == nil)
    }
}

struct RootSymlinkTests {
    @Test func mapsRealPathToUserPath() {
        let m = Manager.rootSymlinkMap(from: [
            ("home", "/System/Volumes/Data/home"),
            ("op", "Volumes/op"),
            ("etc", "private/etc"),
        ])
        #expect(m["/System/Volumes/Data/home"] == "/home")
        #expect(m["/Volumes/op"] == "/op")
        #expect(m["/private/etc"] == "/etc")
    }
}

actor Listings {
    var items: [[NetworkVolume]]
    init(_ items: [[NetworkVolume]]) { self.items = items }
    func next() -> [NetworkVolume] { items.isEmpty ? [] : items.removeFirst() }
}

@MainActor
struct ReconcileTests {
    func vol(_ name: String, _ path: String, uuid: String? = nil) -> LocalVolume {
        LocalVolume(name: name, mountPoint: path, userVisibleMountPoint: path,
                    isInternal: true, isEjectable: false, uuid: uuid)
    }

    @Test func changedMountPointKeepsViewModel() {
        let vm = ViewModel()
        vm.preferences.localVolumesHidden = ["/Volumes/B"]
        let uuid = UUID().uuidString
        vm.reconcileLocalVolumes(with: [vol("A", "/Volumes/A", uuid: uuid)])
        let original = vm.localVolumes[0]
        original.isSelected = false
        let id = original.id
        vm.reconcileLocalVolumes(with: [vol("A", "/Volumes/A 1", uuid: uuid)])
        #expect(vm.localVolumes.count == 1)
        #expect(vm.localVolumes[0] === original)
        #expect(vm.localVolumes[0].id == id)
        #expect(vm.localVolumes[0].isSelected == false)
        if case .local(let v) = vm.localVolumes[0].volume {
            #expect(v.mountPoint == "/Volumes/A 1")
        } else { Issue.record("not local") }
    }

    @Test func sameNamedVolumesStaySeparate() {
        let vm = ViewModel()
        let u1 = UUID().uuidString, u2 = UUID().uuidString
        vm.reconcileLocalVolumes(with: [vol("X", "/Volumes/X", uuid: u1), vol("X", "/Volumes/X 1", uuid: u2)])
        #expect(vm.localVolumes.count == 2)
    }

    @Test func renameKeepsViewModel() {
        let vm = ViewModel()
        let u = UUID().uuidString
        vm.reconcileLocalVolumes(with: [vol("Old", "/Volumes/Old", uuid: u)])
        let original = vm.localVolumes[0]
        original.isSelected = false
        original.sizes = [SizeInfo(importantCapacity: 1, opportunisticCapacity: 1, totalCapacity: 2, timestamp: 1)]
        vm.reconcileLocalVolumes(with: [vol("New", "/Volumes/New", uuid: u)])
        #expect(vm.localVolumes.count == 1)
        #expect(vm.localVolumes[0] === original)
        #expect(original.isSelected == false)
        #expect(original.sizes.count == 1)
        #expect(original.volume.name == "New")
    }

    @Test func hiddenNamesMigrateToKeys() {
        let vm = ViewModel()
        let u = UUID().uuidString
        vm.persistsToDisk = false
        vm.preferences.localVolumesHidden = ["B", "Gone"]
        vm.migrateHiddenNames(discovered: [vol("A", "/Volumes/A"), vol("B", "/Volumes/B", uuid: u)])
        #expect(vm.preferences.localVolumesHidden == [u])
    }

    @Test func newVolumeAppendedAndMissingKept() {
        let vm = ViewModel()
        vm.preferences.localVolumesHidden = ["/Volumes/B"]
        vm.reconcileLocalVolumes(with: [vol("A", "/Volumes/A")])
        vm.reconcileLocalVolumes(with: [vol("B", "/Volumes/B")])
        #expect(vm.localVolumes.map { $0.volume.name } == ["A", "B"])
        #expect(vm.localVolumes[0].isSelected == true)
        #expect(vm.localVolumes[1].isSelected == false)
    }

    @Test func rediscoveryInterval() {
        #expect(ViewModel.rediscoveryPollCount(pollIntervalSeconds: 10) == 6)
        #expect(ViewModel.rediscoveryPollCount(pollIntervalSeconds: 120) == 1)
        #expect(ViewModel.rediscoveryPollCount(pollIntervalSeconds: 0) == 1)
    }
}

struct KnownShareTests {
    static func vol(_ m: String) -> NetworkVolume {
        NetworkVolume(username: "", remoteHost: "h", remotePath: "/p", localMount: m, type: "nfs")
    }
    static func ok(_ path: String, _ ts: TimeInterval) -> SizeInfo? {
        SizeInfo(importantCapacity: 1, opportunisticCapacity: 1, totalCapacity: 2, timestamp: ts)
    }

    @Test func mountPointMismatchYieldsNoSample() {
        #expect(Manager.mountMatches(mountOn: "/System/Volumes/Data/mnt/a", expectedMount: "/mnt/a"))
        #expect(!Manager.mountMatches(mountOn: "/System/Volumes/Data", expectedMount: "/mnt/a"))
        var fs = statfs()
        withUnsafeMutableBytes(of: &fs.f_mntonname) { buf in
            for (i, b) in "/System/Volumes/Data".utf8.enumerated() { buf[i] = b }
        }
        fs.f_bsize = 4096; fs.f_blocks = 100; fs.f_bavail = 50; fs.f_bfree = 50
        #expect(Manager.sample(from: fs, expectedMount: "/mnt/a", timestamp: 1) == nil)
    }

    @Test func savedKnownSharesAreProbedAfterReload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = Manager()
        await a.setRecordDirectory(dir)
        await a.setProbeOverride(Self.ok)
        await a.setOverrides(mountListing: { [Self.vol("/mnt/a")] }, networkSize: nil)
        _ = try await a.recordNetworkVolumeSizes()

        let b = Manager()
        await b.setRecordDirectory(dir)
        await b.setProbeOverride(Self.ok)
        await b.setOverrides(mountListing: { [] }, networkSize: nil)
        _ = await b.loadStoredNetworkVolumeRecords()
        let (vols, records) = try await b.recordNetworkVolumeSizes()
        #expect(vols.map(\.localMount) == ["/mnt/a"])
        #expect(records["/mnt/a"]?.isEmpty == false)
    }

    @Test func knownSharesExpireAfter24h() async throws {
        let m = Manager()
        let t0 = Date()
        await m.setClock { t0 }
        await m.setProbeOverride({ _, _ in nil })
        await m.setOverrides(mountListing: { [Self.vol("/mnt/a")] }, networkSize: nil)
        _ = try await m.recordNetworkVolumeSizes()
        #expect(await m.knownShareMounts == ["/mnt/a"])
        await m.setOverrides(mountListing: { [] }, networkSize: nil)
        await m.setClock { t0.addingTimeInterval(23 * 3600) }
        _ = try await m.recordNetworkVolumeSizes()
        #expect(await m.knownShareMounts == ["/mnt/a"])
        await m.setClock { t0.addingTimeInterval(25 * 3600) }
        let (vols, _) = try await m.recordNetworkVolumeSizes()
        #expect(vols.isEmpty)
        #expect(await m.knownShareMounts.isEmpty)
    }
}

struct VolumeFilterTests {
    func keep(ro: Bool, root: Bool = false, image: Bool = false, local: Bool = true, browsable: Bool = true) -> Bool {
        LocalVolume.shouldList(isLocal: local, isBrowsable: browsable, isReadOnly: ro,
                               isRoot: root, isDiskImage: image)
    }
    @Test func readOnlyPhysicalKept() { #expect(keep(ro: true)) }
    @Test func readOnlyDiskImageSkipped() { #expect(!keep(ro: true, image: true)) }
    @Test func writableKept() { #expect(keep(ro: false)) }
    @Test func nonBrowsableSkipped() { #expect(!keep(ro: false, browsable: false)) }
    @Test func nonBrowsableReadOnlySkipped() { #expect(!keep(ro: true, browsable: false)) }
    @Test func rootKept() { #expect(keep(ro: true, root: true)) }
    @Test func nonLocalSkipped() { #expect(!keep(ro: false, local: false)) }
}

/// The tiered histories as the real `Manager` keeps them: the poll interval
/// each loop runs at, the clock, and the volumes that stop answering.
struct TieredHistoryManagerTests {
    static let g = SizeInfo.oneGiga

    static func share(_ path: String) -> NetworkVolume {
        NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p", localMount: path, type: "smbfs")
    }

    static func size(_ ts: TimeInterval) -> SizeInfo {
        SizeInfo(importantCapacity: 500 * Self.g, opportunisticCapacity: 500 * Self.g,
                 totalCapacity: 1000 * Self.g, timestamp: ts)
    }

    static func vol(_ name: String, _ path: String) -> LocalVolume {
        LocalVolume(name: name, mountPoint: path, userVisibleMountPoint: path,
                    isInternal: true, isEjectable: false)
    }

    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A Manager with a clock seam, a network share and a local volume.
    func manager(clock: Locked<Date>, dir: URL, free: Locked<Int>? = nil) async -> Manager {
        let m = Manager()
        await m.setRecordDirectory(dir)
        await m.setClock { clock.value }
        let size = free
        await m.setOverrides(mountListing: { [Self.share("/mnt/share")] },
                             networkSize: { _, ts in
            SizeInfo(importantCapacity: size?.value ?? 500 * Self.g,
                     opportunisticCapacity: size?.value ?? 500 * Self.g,
                     totalCapacity: 1000 * Self.g, timestamp: ts)
        })
        await m.setLocalProbe(.fake(mountOn: { $0 },
                                    capacity: { _ in (size?.value ?? 500 * Self.g, size?.value ?? 500 * Self.g) },
                                    free: size?.value ?? 500 * Self.g,
                                    total: 1000 * Self.g))
        await m.set(volumes: [Self.vol("disk", "/disk")])
        return m
    }

    /// A network share polled every 30 s and a local volume polled every 60 s,
    /// for a simulated day without interruption: no bucket is marked as gapped,
    /// and the 24-hour, 7-day and 30-day charts are one line.  Before the poll
    /// interval was passed to the store, every 1-minute bucket of the share was
    /// marked and its line fell apart into points.
    @Test func aDayOfPollingMarksNoBucketAndDrawsOneLine() async throws {
        let dir = try tempDir()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Locked(t0)
        let m = await manager(clock: clock, dir: dir)
        await m.setPollIntervals(local: 60, network: 30)

        var now = t0
        for i in 0..<2_880 {                     // a day at 30 s
            now = now.addingTimeInterval(30)
            clock.value = now
            _ = try await m.recordNetworkVolumeSizes()
            if i % 2 == 1 { _ = try await m.recordLocalVolumeSizes() }   // every 60 s
        }

        let share = try #require(await m.networkVolumeHistories()["/mnt/share"])
        #expect(share.bucketsMinute.allSatisfy { !$0.hasGap })
        #expect(share.bucketsTenMinute.allSatisfy { !$0.hasGap })
        #expect(share.gapCount == 0)
        #expect(share.bucketsMinute.count > 20)          // the day is really stored
        for range in [TimeInterval(86_400), 604_800, 2_592_000] {
            let entries = share.chartEntries(range: range, now: share.newest!, pollInterval: 30)
            let points = VolumeViewModel.chartPoints(entries, range: range, pollInterval: 30,
                                                     cap: VolumeViewModel.chartPointCap)
            #expect(Set(points.map(\.segment)) == [0], "range \(range)")
            #expect(points.count > 1, "range \(range)")
        }

        let disk = try #require(await m.localVolumeHistories()["/disk"])
        #expect(disk.bucketsMinute.allSatisfy { !$0.hasGap })
        #expect(disk.gapCount == 0)
        for range in [TimeInterval(86_400), 604_800, 2_592_000] {
            let entries = disk.chartEntries(range: range, now: disk.newest!, pollInterval: 60)
            let points = VolumeViewModel.chartPoints(entries, range: range, pollInterval: 60,
                                                     cap: VolumeViewModel.chartPointCap)
            #expect(Set(points.map(\.segment)) == [0], "local range \(range)")
        }
    }

    /// A real interruption still breaks the line: the share stops answering for
    /// half an hour and comes back.
    @Test func aRealInterruptionStillBreaksTheLine() async throws {
        let dir = try tempDir()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Locked(t0)
        let m = await manager(clock: clock, dir: dir)
        await m.setPollIntervals(local: 60, network: 30)

        var now = t0
        for _ in 0..<240 {                        // two hours at 30 s
            now = now.addingTimeInterval(30)
            clock.value = now
            _ = try await m.recordNetworkVolumeSizes()
        }
        // the share does not answer for half an hour
        now = now.addingTimeInterval(30 * 60)
        clock.value = now
        _ = try await m.recordNetworkVolumeSizes()
        for _ in 0..<10 {
            now = now.addingTimeInterval(30)
            clock.value = now
            _ = try await m.recordNetworkVolumeSizes()
        }
        let share = try #require(await m.networkVolumeHistories()["/mnt/share"])
        let entries = share.chartEntries(range: 86_400, now: share.newest!, pollInterval: 30)
        let points = VolumeViewModel.chartPoints(entries, range: 86_400, pollInterval: 30,
                                                 cap: VolumeViewModel.chartPointCap)
        #expect(Set(points.map(\.segment)).count >= 2)
    }

    /// The interval the loop runs at, changed while the app runs: the samples
    /// the old, longer spacing still describes are not marked as a gap.
    @Test func shorteningTheIntervalMarksNothing() async throws {
        let dir = try tempDir()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Locked(t0)
        let m = await manager(clock: clock, dir: dir)
        await m.setPollIntervals(local: 60, network: 30)

        var now = t0
        for _ in 0..<120 {                        // two hours at 30 s
            now = now.addingTimeInterval(30)
            clock.value = now
            _ = try await m.recordNetworkVolumeSizes()
        }
        // the preference changes to 5 s while the app runs
        await m.setPollIntervals(local: 60, network: 5)
        for _ in 0..<120 {
            now = now.addingTimeInterval(5)
            clock.value = now
            _ = try await m.recordNetworkVolumeSizes()
        }
        let share = try #require(await m.networkVolumeHistories()["/mnt/share"])
        #expect(share.gapCount == 0)
        #expect(share.bucketsMinute.allSatisfy { !$0.hasGap })
    }

    /// A drive that is never reconnected is aged like any other: one not seen
    /// for 31 days is gone, one not seen for 5 days keeps its last 30 days.
    @Test func aDriveNotSeenFor31DaysIsForgotten() async throws {
        func run(days: TimeInterval) async throws -> Int {
            let dir = try tempDir()
            let t0 = Date(timeIntervalSince1970: 1_700_000_000)
            let clock = Locked(t0)
            let m = await manager(clock: clock, dir: dir)
            await m.setPollIntervals(local: 60, network: 30)
            var now = t0
            for _ in 0..<60 {                     // an hour of samples at 60 s
                now = now.addingTimeInterval(60)
                clock.value = now
                _ = try await m.recordLocalVolumeSizes()
            }
            #expect(await m.localVolumeHistories().count == 1)
            // the drive is unplugged: no sample at all, and the poll loop
            // still runs, hourly
            await m.set(volumes: [])
            while now < t0.addingTimeInterval(days) {
                now = now.addingTimeInterval(Manager.agingInterval)
                clock.value = min(now, t0.addingTimeInterval(days))
                _ = try await m.recordLocalVolumeSizes()
            }
            return await m.localVolumeHistories().count
        }
        #expect(try await run(days: 31 * 86_400) == 0)
        #expect(try await run(days: 5 * 86_400) == 1)
    }

    /// One wrong clock reading does not empty the histories of every drive.
    @Test func oneWrongClockReadingEmptiesNothing() async throws {
        let dir = try tempDir()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Locked(t0)
        let m = await manager(clock: clock, dir: dir)
        await m.setPollIntervals(local: 60, network: 30)
        var now = t0
        for _ in 0..<120 {
            now = now.addingTimeInterval(60)
            clock.value = now
            _ = try await m.recordLocalVolumeSizes()
        }
        let before = try #require(await m.localVolumeHistories()["/disk"]).storedCount
        // a reading ten years in the future: one wrong time empties nothing
        clock.value = t0.addingTimeInterval(10 * 365 * 86_400)
        _ = try await m.recordLocalVolumeSizes()
        #expect(try #require(await m.localVolumeHistories()["/disk"]).storedCount >= before)
        // and the clock is right again: still nothing lost
        clock.value = t0.addingTimeInterval(7260)
        _ = try await m.recordLocalVolumeSizes()
        #expect(try #require(await m.localVolumeHistories()["/disk"]).storedCount >= before)
    }

    /// A clock that jumped ahead still shows the reading taken last, and the
    /// low-space warning is raised for it.
    @Test @MainActor func aClockJumpStillShowsTheNextReadingAndWarns() async throws {
        let vm = ViewModel()
        vm.persistsToDisk = false
        vm.preferences.soundVoiceOnWarnings = true
        vm.preferences.soundVoiceOnErrors = false
        vm.preferences.lowSpaceWarningThresholdGigs = 200
        let said = Locked<[String]>([])
        vm.speak = { message, _ in said.value.append(message) }
        let volume = Self.vol("disk", "/disk")
        vm.localVolumes = [VolumeViewModel(volume: volume, color: .blue, preferences: vm.preferences)]

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Locked(t0)
        let free = Locked(500 * Self.g)
        let m = vm.manager
        await m.setClock { clock.value }
        await m.setRecordDirectory(try tempDir())
        await m.setLocalProbe(.fake(mountOn: { $0 },
                                    capacity: { _ in (free.value, free.value) },
                                    free: free.value, total: 1000 * Self.g))
        await m.set(volumes: [volume])
        await m.setPollIntervals(local: 60, network: 30)

        func poll() async {
            let records = try? await m.recordLocalVolumeSizes()
            let histories = await m.localVolumeHistories()
            await vm.localRecordViewUpdate(records: records ?? [:], histories: histories)
        }

        clock.value = t0
        free.value = 500 * Self.g
        await poll()
        #expect(said.value.isEmpty)

        // the clock jumps ten years ahead: the reading is still taken
        clock.value = t0.addingTimeInterval(10 * 365 * 86_400)
        await poll()

        // the clock is right again and the volume is nearly full
        clock.value = t0.addingTimeInterval(60)
        free.value = 100 * Self.g
        await poll()

        #expect(vm.localVolumes.first?.lastSize?.importantCapacity == 100 * Self.g)
        #expect(said.value.contains { $0.contains("Low Disk Space Warning") })
    }

    /// A clock that is wrong for seventy-five readings and then right again:
    /// the shown value is right at the first correct reading, and at least
    /// 99 % of the readings of the two days after the fault are in the stored
    /// counts.  Polls arrive some milliseconds late and the simulated times
    /// carry fractions, as real polls do (decision 4539).
    @Test func aWrongClockForSeventyFiveReadingsKeepsTwoDaysAfterIt() async throws {
        let dir = try tempDir()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Locked(t0)
        let m = await manager(clock: clock, dir: dir)
        await m.setPollIntervals(local: 30, network: 30)

        var real = t0
        // two days of normal polling at 30 s
        for _ in 0..<5_760 {
            real = real.addingTimeInterval(30.003)
            clock.value = real
            _ = try await m.recordLocalVolumeSizes()
        }
        // the clock jumps ten years ahead for seventy-five readings
        var wrong = real.addingTimeInterval(10 * 365 * 86_400)
        for _ in 0..<75 {
            clock.value = wrong
            _ = try await m.recordLocalVolumeSizes()
            real = real.addingTimeInterval(30.003)
            wrong = wrong.addingTimeInterval(30.003)
        }
        // the clock is right again: two days of normal polling follow
        for _ in 0..<5_760 {
            real = real.addingTimeInterval(30.003)
            clock.value = real
            _ = try await m.recordLocalVolumeSizes()
        }

        let disk = try #require(await m.localVolumeHistories()["/disk"])
        // the last correct reading is the shown value
        #expect(disk.raw.last?.timestamp == real.timeIntervalSince1970)
        let represented = disk.raw.count
            + disk.bucketsMinute.reduce(0) { $0 + $1.count }
            + disk.bucketsTenMinute.reduce(0) { $0 + $1.count }
            + disk.bucketsHour.reduce(0) { $0 + $1.count }
        let readings = 5_760 * 2   // the two days before the fault and the two after
        #expect(represented >= Int(0.99 * Double(readings)))
        // nothing is stored past the present
        #expect(disk.raw.allSatisfy { $0.timestamp <= (disk.newest ?? 0) })
        #expect(disk.bucketsMinute.allSatisfy { $0.start < (disk.newest ?? 0) })
    }

    /// A first run: an hour of samples at 60 s, saved to `dir`, and how many
    /// entries the store held.
    func firstRunSaved(to dir: URL, clock: Locked<Date>) async throws -> Int {
        let m = Manager()
        await m.setRecordDirectory(dir)
        await m.setClock { clock.value }
        await m.setLocalProbe(.fake(mountOn: { $0 },
                                    capacity: { _ in (500 * Self.g, 500 * Self.g) },
                                    free: 500 * Self.g, total: 1000 * Self.g))
        await m.set(volumes: [Self.vol("disk", "/disk")])
        await m.setPollIntervals(local: 60, network: 30)
        var now = clock.value
        for _ in 0..<60 {
            now = now.addingTimeInterval(60)
            clock.value = now
            _ = try await m.recordLocalVolumeSizes()
        }
        let histories = await m.localVolumeHistories()
        let keeper = try #require(HistoryRecordKeeper.local(directory: dir))
        try await keeper.save(records: histories)
        return try #require(histories["/disk"]).storedCount
    }

    /// Short sessions eight hours apart, through the real Manager (decision
    /// 4539, round 3 G): the guarded present takes the last reading of the
    /// session that just ended when the next one starts later than the claim
    /// it left held, and every reading is counted in the store.
    @Test func shortSessionsEightHoursApartKeepEveryReading() async throws {
        let dir = try tempDir()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Locked(t0)
        let m = await manager(clock: clock, dir: dir)
        await m.setPollIntervals(local: 60, network: 30)
        var now = t0
        let readings = 6 * 30
        for _ in 0..<6 {
            for _ in 0..<30 {                      // a thirty-minute session
                now = now.addingTimeInterval(60)
                clock.value = now
                _ = try await m.recordLocalVolumeSizes()
            }
            now = now.addingTimeInterval(8 * 3600)  // away for eight hours
            clock.value = now
            _ = try await m.recordLocalVolumeSizes()
        }
        let disk = try #require(await m.localVolumeHistories()["/disk"])
        let represented = disk.raw.count
            + disk.bucketsMinute.reduce(0) { $0 + $1.count }
            + disk.bucketsTenMinute.reduce(0) { $0 + $1.count }
            + disk.bucketsHour.reduce(0) { $0 + $1.count }
        #expect(represented >= readings)
    }

    /// A clock that is wrong when the app starts (decision 4539, round 3 I):
    /// the guarded present starts at the highest `newest` of the stored
    /// histories, so the first poll of the run is judged like any other and
    /// does not age every stored history at a wrong time.  Before, three
    /// polls with a clock ten years ahead emptied the file.
    @Test func aWrongClockAtLaunchKeepsTheStoredHistory() async throws {
        for jump in [TimeInterval(10 * 365 * 86_400), TimeInterval(-10 * 365 * 86_400)] {
            let dir = try tempDir()
            let t0 = Date(timeIntervalSince1970: 1_700_000_000)
            let clock = Locked(t0)
            let before = try await firstRunSaved(to: dir, clock: clock)
            // the second run launches with the clock wrong
            clock.value = t0.addingTimeInterval(3600 + jump)
            let m = await manager(clock: clock, dir: dir)
            await m.loadStoredLocalVolumeRecords()
            for _ in 0..<3 {
                clock.value = clock.value.addingTimeInterval(60)
                _ = try await m.recordLocalVolumeSizes()
            }
            let after = try #require(await m.localVolumeHistories()["/disk"])
            #expect(after.storedCount >= before, "jump \(jump)")
            #expect(before > 0, "jump \(jump)")
        }
    }

    /// Launched two hours after the last save, some right polls, then a clock
    /// that is wrong for a moment (decision 4539): the right polls stand as a
    /// claim ahead of the stored present, and the wrong time must not be taken
    /// for the last reading of that claim.  Before, one reading ten years
    /// ahead became the present and the stored history was gone.
    @Test func aWrongClockSoonAfterLaunchKeepsTheStoredHistory() async throws {
        for (good, wrong) in [(0, 1), (10, 1), (10, 3), (50, 1)] {
            let dir = try tempDir()
            let t0 = Date(timeIntervalSince1970: 1_700_000_000)
            let clock = Locked(t0)
            let before = try await firstRunSaved(to: dir, clock: clock)
            var now = t0.addingTimeInterval(3600 + 7200)
            clock.value = now
            let m = await manager(clock: clock, dir: dir)
            await m.setPollIntervals(local: 60, network: 30)
            // a drive in the file that is not connected: only the ageing,
            // which runs on the guarded present, can take its history
            await m.set(volumes: [])
            await m.loadStoredLocalVolumeRecords()
            for _ in 0..<good {
                now = now.addingTimeInterval(60)
                clock.value = now
                _ = try await m.recordLocalVolumeSizes()
            }
            for i in 0..<wrong {
                clock.value = now.addingTimeInterval(10 * 365 * 86_400 + Double(i) * 60)
                _ = try await m.recordLocalVolumeSizes()
            }
            for _ in 0..<130 {              // right again, past the hour
                now = now.addingTimeInterval(60)
                clock.value = now
                _ = try await m.recordLocalVolumeSizes()
            }
            let kept = await m.localVolumeHistories()["/disk"]?.representedReadings ?? 0
            #expect(before > 0)
            #expect(kept == before, "\(good) right polls, then \(wrong) wrong")
        }
    }

    /// A clock one and a half to three hours ahead for longer than the hour
    /// that confirms it, then right again (decision 4539): the first right
    /// reading is the value shown, for a local volume and for a share.
    /// Before, a live reading one to four hours behind the present went into a
    /// bucket and the free space stood still until the time had caught up.
    @Test func aClockSetBackSomeHoursShowsTheNextReading() async throws {
        let jumps: [TimeInterval] = [5400, 7200, 3 * 3600, 5 * 3600]
        for ahead in jumps {
            let clock = Locked(Date(timeIntervalSince1970: 1_700_000_000))
            let free = Locked(500 * Self.g)
            let m = await manager(clock: clock, dir: try tempDir(), free: free)
            await m.setPollIntervals(local: 60, network: 60)
            var now = clock.value
            func poll(_ offset: TimeInterval) async throws {
                now = now.addingTimeInterval(60)
                clock.value = now.addingTimeInterval(offset)
                _ = try await m.recordLocalVolumeSizes()
                _ = try await m.recordNetworkVolumeSizes()
            }
            for _ in 0..<120 { try await poll(0) }
            for _ in 0..<90 { try await poll(ahead) }
            free.value = 100 * Self.g
            for i in 0..<240 {
                try await poll(0)
                let local = try #require(await m.localVolumeHistories()["/disk"])
                let share = try #require(await m.networkVolumeHistories()["/mnt/share"])
                guard local.raw.last?.importantCapacity == 100 * Self.g,
                      share.raw.last?.importantCapacity == 100 * Self.g else {
                    Issue.record("\(ahead) s ahead: poll \(i) shows an old value")
                    break
                }
            }
        }
    }

    /// Launched five days after the last save with a right clock (decision
    /// 4539, round 3 I): nothing ages until readings agree at the new time for
    /// an hour, and then the history ages.
    @Test func launchedFiveDaysAfterTheLastSaveAgesTheHistoryAfterAnHour() async throws {
        let dir = try tempDir()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Locked(t0)
        _ = try await firstRunSaved(to: dir, clock: clock)
        let launch = t0.addingTimeInterval(3600 + 5 * 86_400)
        clock.value = launch
        let m = await manager(clock: clock, dir: dir)
        await m.loadStoredLocalVolumeRecords()
        // three polls: the old readings are still there, nothing has aged
        for _ in 0..<3 {
            clock.value = clock.value.addingTimeInterval(60)
            _ = try await m.recordLocalVolumeSizes()
        }
        let early = try #require(await m.localVolumeHistories()["/disk"])
        #expect(early.raw.contains { $0.timestamp < t0.timeIntervalSince1970 + 3600 })
        // an hour of polls: the history ages
        while clock.value.timeIntervalSince1970 < launch.timeIntervalSince1970 + 4_000 {
            clock.value = clock.value.addingTimeInterval(60)
            _ = try await m.recordLocalVolumeSizes()
        }
        let aged = try #require(await m.localVolumeHistories()["/disk"])
        #expect(!aged.raw.contains { $0.timestamp < t0.timeIntervalSince1970 + 3600 })
        #expect(aged.storedCount > 0)
    }

    /// A drive that is never reconnected is aged like any other even when the
    /// clock drifts: polls arrive some milliseconds late, so the ageing gaps
    /// are never exactly the hour, and the present for ageing must not depend
    /// on that boundary.  One not seen for 31 days is gone, one not seen for
    /// 5 days keeps its last 30 days.
    @Test func aDriftingClockStillForgetsADriveNotSeenForThirtyOneDays() async throws {
        func run(days: TimeInterval) async throws -> Int {
            let dir = try tempDir()
            let t0 = Date(timeIntervalSince1970: 1_700_000_000)
            let clock = Locked(t0)
            let m = await manager(clock: clock, dir: dir)
            await m.setPollIntervals(local: 60, network: 30)
            var now = t0
            for _ in 0..<60 {                     // an hour of samples at 60 s
                now = now.addingTimeInterval(60.003)
                clock.value = now
                _ = try await m.recordLocalVolumeSizes()
            }
            #expect(await m.localVolumeHistories().count == 1)
            // the drive is unplugged: no sample at all, and the poll loop
            // still runs, its polls arriving a few milliseconds late
            await m.set(volumes: [])
            let end = t0.addingTimeInterval(days)
            while now < end {
                now = now.addingTimeInterval(60.003)
                clock.value = now
                _ = try await m.recordLocalVolumeSizes()
            }
            return await m.localVolumeHistories().count
        }
        #expect(try await run(days: 32 * 86_400) == 0)
        #expect(try await run(days: 5 * 86_400) == 1)
    }
}

private extension VolumeHistory {
    /// how many readings the stored entries stand for, summarised or not
    var representedReadings: Int {
        raw.count + (bucketsMinute + bucketsTenMinute + bucketsHour).reduce(0) { $0 + $1.count }
    }
}
