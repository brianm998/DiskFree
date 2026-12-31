import Foundation
import DiskArbitration
import os

/*

 todo:

 - allow removing items from chart?
 - add loading animation at start
 - missing visual error messages to user
 - show on chart where low space threshold is
   - allow changing it by dragging it
 - create app icon

 - look into this:
   diskutil info -plist /
 - and also this:
 https://developer.apple.com/documentation/foundation/urlresourcekey/checking_volume_storage_capacity

 - allow toggle between showing important and Opportunistic Usage
 - find how to identify backup volumes



 - plan for NAS

   run `mount` to see what is there

//floof@mammoth/mammoth on /System/Volumes/Data/mammoth (smbfs, nodev, nosuid, automounted, noowners, nobrowse, mounted by brian)
//admin@goliath.local/branch on /System/Volumes/Data/mnt/branch (afpfs, nodev, nosuid, automounted, nobrowse, mounted by brian)
//admin@goliath.local/trunk on /System/Volumes/Data/mnt/trunk (afpfs, nodev, nosuid, automounted, nobrowse, mounted by brian)
//admin@colossus.local/tree on /System/Volumes/Data/mnt/tree (afpfs, nodev, nosuid, automounted, nobrowse, mounted by brian)
//admin@beast.local/root on /System/Volumes/Data/mnt/root (afpfs, nodev, nosuid, automounted, nobrowse, mounted by brian)

   any no longer active volumes will no longer show up on this list

   have a different schedule for checking remote volumes
   write out a different json file as well

   each time, run `mount` to see what's there
    - add any new network volumes
    - make inactive any that are no longer there
    - query any that are present with the df logic we used to use for local drives
 */

public actor Manager: Sendable {

    private var volumes: [LocalVolume] = []

    private let inFlightProbes = InFlightProbes() // network mounts with a statfs outstanding
    
    // tiered, bounded histories (decision 4528): local keyed by volume.key,
    // network by volume.localMount; one VolumeHistory implementation for both
    private var localHistories: [String: VolumeHistory] = [:]
    private var networkHistories: [String: VolumeHistory] = [:]

    // every network volume seen this run, keyed by localMount. Automounted
    // shares vanish from `mount` when idle but still work (and remount on access)
    // (persisted, and forgotten after `knownShareExpiry` without a sample)
    private var knownNetworkVolumes: [String: KnownNetworkVolume] = [:]

    // per mount, consecutive polls that produced no sample (statfs answered
    // nothing, the mount did not match, the probe timed out, or a probe for
    // the mount is still in flight).  Not persisted: a relaunch starts at
    // zero, so a share never looks disconnected just because the app started.
    // Dropped when the share is forgotten at `knownShareExpiry`.
    private var networkMisses: [String: Int] = [:]

    static let knownShareExpiry: TimeInterval = 24 * 3600

    /// The poll interval each kind's loop really runs at.  A bucket's gap rule
    /// is measured against it (decision 4512), so a share polled every 30
    /// seconds is not marked as gapped by a store that assumes 4 seconds; the
    /// view model sets it whenever the preference changes.
    private var localPollInterval: TimeInterval = TimeInterval(Preferences().localPollIntervalSeconds)
    private var networkPollInterval: TimeInterval = TimeInterval(Preferences().networkPollIntervalSeconds)

    func setPollIntervals(local: TimeInterval, network: TimeInterval) {
        localPollInterval = local
        networkPollInterval = network
    }

    /// How often the histories of volumes that gave no sample are aged
    /// against the present time (an hour is enough: the tiers move on the
    /// scale of hours and days, and the file is written every five minutes).
    static let agingInterval: TimeInterval = 3_600

    /// when the histories were last aged; nil ages them on the next poll
    private var lastAging: TimeInterval?

    /// The present for the whole app, guarded the way a sample's is (decision
    /// 4539): every poll updates it, one wrong poll time neither moves it nor
    /// ages anything until readings agree at the new time for an hour, and a
    /// wrong time that passes is undone.  The ageing runs against it,
    /// connected or not, so it does not depend on the boundary of one poll's
    /// step nor on how far each history's own last sample is behind.
    private var guardedPresent: TimeInterval?
    /// a poll time far ahead of or behind the guarded present, held until
    /// readings agree at it for an hour
    private var presentClaim: TimeInterval?
    /// the last poll time that agreed with the claim: the present the app
    /// takes when time turns out to have gone forward twice (decision 4539)
    private var claimLastReading: TimeInterval?

    /// Moves the app's guarded present with a poll's timestamp, with the same
    /// rules a store's own clock step runs (decision 4539).
    ///
    /// A claim ahead of the present is removed only when the clock goes
    /// **back**.  A poll later than the end of the claimed hour is time going
    /// forward twice — the Mac was away and came back at a later time — and
    /// there the claim was real: the last reading taken at the claimed time is
    /// the present, and the new reading is judged against it like any other.
    private func updateGuardedPresent(_ t: TimeInterval) {
        let interval = max(localPollInterval, networkPollInterval)
        let forward = VolumeHistory.forwardStep(pollInterval: interval)
        let backward = VolumeHistory.backwardStep(pollInterval: interval)
        let tolerance = VolumeHistory.claimTolerance(pollInterval: interval)
        if let claim = presentClaim {
            if t >= claim - tolerance,
               t <= VolumeHistory.confirmUpperBound(claim: claim, pollInterval: interval) {
                // only a reading that agrees with the claim is one taken at
                // the claimed time: one far past it may be a wrong clock, and
                // must not become the present the claim leaves behind
                claimLastReading = max(claimLastReading ?? t, t)
                if t >= claim + VolumeHistory.confirmWindow {
                    // confirmed: readings agreed at the new time for an hour
                    presentClaim = nil
                    claimLastReading = nil
                    guardedPresent = t
                }
                return
            }
            if t < claim - tolerance || claim < (guardedPresent ?? claim) {
                // the clock went back, or a claim behind the present as
                // before: the present stays where it was
                presentClaim = nil
                claimLastReading = nil
            } else {
                // time went forward twice: the claim was real, and the last
                // reading taken at the claimed time is the present
                let adopted = max(claimLastReading ?? claim, claim)
                presentClaim = nil
                claimLastReading = nil
                guardedPresent = max(guardedPresent ?? adopted, adopted)
            }
        }
        guard let present = guardedPresent else {
            guardedPresent = t
            return
        }
        if t > present + forward || t < present - backward {
            presentClaim = t
            claimLastReading = t
            return
        }
        guardedPresent = max(present, t)
    }

    /// The guarded present starts at the highest `newest` of the stored
    /// histories, local and network alike (decision 4539): a clock that is
    /// wrong when the app starts is then judged like any other poll, and the
    /// first poll of a run does not age every stored history at a wrong time.
    /// Only with no stored history does the first poll set it.
    private func seedGuardedPresentFromStoredHistories() {
        let stored = [localHistories.values.compactMap(\.newest).max(),
                      networkHistories.values.compactMap(\.newest).max()]
            .compactMap { $0 }
            .max()
        guard let stored else { return }
        guardedPresent = max(guardedPresent ?? stored, stored)
        presentClaim = nil
        claimLastReading = nil
    }

    // test seams: the clock, and where network records are kept
    var clock: @Sendable () -> Date = { Date() }
    var recordDirectory: URL?

    func setClock(_ clock: @escaping @Sendable () -> Date) { self.clock = clock }
    func setRecordDirectory(_ url: URL?) { recordDirectory = url }

    var knownShareMounts: [String] { knownNetworkVolumes.keys.sorted() }

    /// Per mount, the consecutive polls since its last sample (see
    /// `networkMisses`).  The view model reads this after each poll to decide
    /// when a share stops answering and should be shown as not connected.
    func networkShareMisses() -> [String: Int] { networkMisses }

    var dfTimeoutSeconds: TimeInterval = 10
    var localTimeoutSeconds: TimeInterval = 5

    private let localInFlight = InFlightProbes() // local volumes with a probe outstanding
    private let capacityCache = CapacityCache()
    private var relistRequested = false
    // test seam: replaces the system calls of a local probe (run on a background thread)
    var localProbe = LocalProbeSeam.live

    func setLocalProbe(_ probe: LocalProbeSeam, timeout: TimeInterval? = nil) {
        localProbe = probe
        if let timeout { localTimeoutSeconds = timeout }
    }

    // test seam: replaces the output of `mount`
    // test seam: replaces the listing of local volumes
    var localListingOverride: (@Sendable () async throws -> [LocalVolume])?
    func setLocalListingOverride(_ l: (@Sendable () async throws -> [LocalVolume])?) { localListingOverride = l }
    var mountListingOverride: (@Sendable () async throws -> [NetworkVolume])?
    // test seam: replaces the statfs probe of a network mount (runs on a background thread)
    var networkProbeOverride: (@Sendable (String, TimeInterval) -> SizeInfo?)?
    // test seam: replaces the size lookup of a network volume
    var networkSizeOverride: (@Sendable (NetworkVolume, TimeInterval) async throws -> SizeInfo?)?

    func setProbeOverride(_ probe: (@Sendable (String, TimeInterval) -> SizeInfo?)?, timeout: TimeInterval? = nil) {
        networkProbeOverride = probe
        if let timeout { dfTimeoutSeconds = timeout }
    }

    func setOverrides(mountListing: (@Sendable () async throws -> [NetworkVolume])?,
                      networkSize: (@Sendable (NetworkVolume, TimeInterval) async throws -> SizeInfo?)?)
    {
        mountListingOverride = mountListing
        networkSizeOverride = networkSize
    }

    /// Records stored under a volume name move to the key of the one mounted
    /// volume with that name; names that match none or several are dropped.
    /// Entries that already look like keys (UUID or path) are kept, so an
    /// unplugged drive keeps its history.
    static func migrateNameKeys<T>(_ stored: [String: T],
                                   volumes: [LocalVolume],
                                   merge: (T, T) -> T) -> [String: T]
    {
        let keys = Set(volumes.map(\.key))
        var out: [String: T] = [:]
        func add(_ key: String, _ value: T) {
            if let old = out[key] { out[key] = merge(old, value) } else { out[key] = value }
        }
        for (key, value) in stored {
            if keys.contains(key) || LocalVolume.looksLikeKey(key) {
                add(key, value)
            } else {
                let matches = volumes.filter { $0.name == key }
                if matches.count == 1 { add(matches[0].key, value) }
            }
        }
        return out
    }

    public func loadStoredLocalVolumeRecords() async {
        await loadStoredLocalVolumeRecords(volumes: volumes)
    }

    func loadStoredLocalVolumeRecords(volumes: [LocalVolume]) async {
        do {
            if let recordKeeper = HistoryRecordKeeper.local(directory: recordDirectory) {
                // the migration summarises the legacy samples at the interval
                // local volumes are really polled at
                await recordKeeper.setPollInterval(localPollInterval)
                let stored = try await recordKeeper.loadRecords()
                // and the stores that were loaded age against the present time
                // at the next poll, like every other history
                lastAging = nil
                let initial = Self.migrateNameKeys(stored, volumes: volumes) { a, b in
                    VolumeHistory.merged(a, b)
                }

                localHistories = initial
                seedGuardedPresentFromStoredHistories()
                Log.persistence.info("loaded stored records \(initial.count, privacy: .public)")
            }
        } catch {
            Log.persistence.error("error loading stored records: \(error, privacy: .public)")
        }
    }

    public func loadStoredNetworkVolumeRecords() async -> NetworkVolumeRecords? {
        do {
            if let knownKeeper = NetworkVolumeRecordKeeper(directory: recordDirectory) {
                // seed known shares so idle automounted ones are probed (and remounted)
                do {
                    for k in try await knownKeeper.loadKnown() {
                        knownNetworkVolumes[k.volume.localMount] = k
                    }
                } catch {
                    Log.persistence.error("error loading known network volumes: \(error, privacy: .public)")
                }
            }
            if let recordKeeper = HistoryRecordKeeper.network(directory: recordDirectory) {
                await recordKeeper.setPollInterval(networkPollInterval)
                let stored = try await recordKeeper.loadRecords()
                lastAging = nil

                networkHistories = stored
                seedGuardedPresentFromStoredHistories()
                Log.persistence.info("loaded stored records \(stored.count, privacy: .public)")

                return networkHistories.mapValues { $0.raw }
            }
        } catch {
            Log.persistence.error("error loading stored records: \(error, privacy: .public)")
        }
        return nil
    }

    /// The per-key tiered histories, appended to on every poll.
    func localVolumeHistories() -> [String: VolumeHistory] { localHistories }
    func networkVolumeHistories() -> [String: VolumeHistory] { networkHistories }

    /// Ages every stored history against `now`, connected or not, and drops a
    /// volume whose history aged out to nothing.  Only `appending` ages the
    /// store it appends to, so a drive that is never reconnected would keep
    /// everything it ever stored; this runs on the slow schedule and at load,
    /// and an unplugged drive keeps its last 30 days.
    ///
    /// `now` is the app's guarded present (decision 4539): it is confirmed by
    /// every poll, so one wrong poll time does not empty the histories of
    /// every drive, and the ageing does not depend on the boundary of one
    /// poll's step.
    func ageHistories(now: TimeInterval) {
        for key in Array(localHistories.keys) {
            guard var history = localHistories[key] else { continue }
            history.aging(againstGuardedPresent: now)
            if history.storedCount == 0 { localHistories[key] = nil } else { localHistories[key] = history }
        }
        for key in Array(networkHistories.keys) {
            guard var history = networkHistories[key] else { continue }
            history.aging(againstGuardedPresent: now)
            if history.storedCount == 0 { networkHistories[key] = nil } else { networkHistories[key] = history }
        }
    }

    /// Updates the app's guarded present with this poll's timestamp, and ages
    /// the histories when the slow schedule says so.  A clock that went
    /// backwards does not run it again until the time passes the last one.
    private func ageHistoriesIfDue(now: TimeInterval) {
        updateGuardedPresent(now)
        // the schedule runs on the guarded present, so a wrong clock ahead
        // neither parks the schedule in the future nor ages anything, and while
        // a claim is held nothing is aged at all: the present of the store it
        // would age them against is not known yet (decision 4539)
        guard presentClaim == nil, let present = guardedPresent else { return }
        if let last = lastAging, present - last < Self.agingInterval { return }
        lastAging = present
        ageHistories(now: present)
    }

    // keep track of volume sizes

    func set(volumes: [LocalVolume]) {
        self.volumes = volumes
    }

    func readNetworkVolumes() async throws -> [NetworkVolume] {
        // statfs gives f_mntfromname like //floof@mammoth/mammoth, f_mntonname
        // like /System/Volumes/Data/mammoth and f_fstypename like smbfs / afpfs
        NetworkVolume.mounted()
    }

    // maps the real path of a root symlink to its user visible path, e.g.
    // /Volumes/op -> /op. `links` is (name in /, symlink destination)
    static func rootSymlinkMap(from links: [(name: String, destination: String)]) -> [String: String] {
        var ret: [String: String] = [:]
        for (name, destination) in links {
            var rootPath = name
            var realPath = destination
            if !realPath.starts(with: "/") { realPath = "/\(realPath)" }
            if !rootPath.starts(with: "/") { rootPath = "/\(rootPath)" }
            ret[realPath] = rootPath
        }
        return ret
    }

    func readRootSymlinks() async throws -> [String: String] { // /Volumes/op -> /op
        // /etc/synthetic.conf is not readable, but the links in / are
        let fm = FileManager.default
        var links: [(name: String, destination: String)] = []
        for name in try fm.contentsOfDirectory(atPath: "/") {
            if let destination = try? fm.destinationOfSymbolicLink(atPath: "/" + name) {
                links.append((name, destination))
            }
        }
        return Self.rootSymlinkMap(from: links)
    }

    /// True when DiskArbitration says the volume is a mounted disk image.
    /// DADiskCreateFromVolumePath only reads the mount table, so it needs no
    /// entitlement in the app sandbox.  If it can't answer, the volume is
    /// treated as a physical drive (shown rather than hidden).
    static func isDiskImage(url: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let desc = DADiskCopyDescription(disk) as? [String: Any]
        else { return false }
        let model = (desc[kDADiskDescriptionDeviceModelKey as String] as? String)?
            .trimmingCharacters(in: .whitespaces)
        let proto = desc[kDADiskDescriptionDeviceProtocolKey as String] as? String
        return model == "Disk Image" || proto == "Virtual Interface"
    }

    func listLocalVolumes() async throws -> [LocalVolume] {
        if let localListingOverride {
            let ret = try await localListingOverride()
            self.volumes = ret
            return ret
        }

        let rootSymlinks = try await readRootSymlinks()

        let keys: [URLResourceKey] = [
            .volumeNameKey,             // displayed and spoken
            .volumeUUIDStringKey,       // keys the persisted records
            .volumeIsLocalKey,
            .volumeIsRootFileSystemKey, // identifies which volume is '/'
            .volumeIsInternalKey,
            .volumeIsEjectableKey,
            .volumeIsBrowsableKey,      // used to filter out volumes user shouldn't see
            .volumeIsReadOnlyKey,
        ]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: []) ?? []

        var ret: [LocalVolume] = []

        for url in urls {
            do {
                let values = try url.resourceValues(forKeys: Set(keys))
                guard let isRoot = values.volumeIsRootFileSystem,
                      let volumeName = values.volumeName
                else { continue }
                let isReadOnly = values.volumeIsReadOnly == true
                // only read-only volumes need the (costlier) disk image check
                let isDiskImage = isReadOnly && !isRoot && Self.isDiskImage(url: url)
                guard LocalVolume.shouldList(isLocal: values.volumeIsLocal == true,
                                             isBrowsable: values.volumeIsBrowsable == true,
                                             isReadOnly: isReadOnly,
                                             isRoot: isRoot,
                                             isDiskImage: isDiskImage)
                else { continue }

                let mountPoint = url.path
                // the user visible mount point is still a valid path,
                // but may be a symlink or such, so we can't query at that
                // path for volume size, have to use the real mountPoint for that
                var userVisibleMountPoint = mountPoint
                if isRoot {
                    userVisibleMountPoint = "/"
                } else if let rootSymlink = rootSymlinks[mountPoint] {
                    userVisibleMountPoint = rootSymlink
                }
                ret.append(LocalVolume(name: volumeName,
                                       mountPoint: mountPoint,
                                       userVisibleMountPoint: userVisibleMountPoint,
                                       isInternal: values.volumeIsInternal ?? false,
                                       isEjectable: values.volumeIsEjectable ?? false,
                                       uuid: values.volumeUUIDString,
                                       isReadOnly: isReadOnly))
            } catch {
                Log.volumes.error("error: \(error, privacy: .public)")
            }
        }
        self.volumes = ret
        return ret
    }

    func recordNetworkVolumeSizes() async throws -> ([NetworkVolume], NetworkVolumeRecords) {

        // list mounts available now
        let mounted: [NetworkVolume]
        if let mountListingOverride {
            mounted = try await mountListingOverride()
        } else {
            mounted = try await readNetworkVolumes()
        }
        let nowDate = clock()
        // forget shares that have not produced a sample for a day
        knownNetworkVolumes = knownNetworkVolumes.filter {
            nowDate.timeIntervalSince1970 - $0.value.lastSample <= Self.knownShareExpiry
        }
        // a forgotten share takes its miss count with it
        let remembered = Set(knownNetworkVolumes.keys)
        networkMisses = networkMisses.filter { remembered.contains($0.key) }
        for v in mounted {
            let last = knownNetworkVolumes[v.localMount]?.lastSample ?? nowDate.timeIntervalSince1970
            knownNetworkVolumes[v.localMount] = KnownNetworkVolume(volume: v, lastSample: last)
        }
        let networkVolumes = knownNetworkVolumes.values.map(\.volume).sorted()
        let timestamp = nowDate.timeIntervalSince1970
        // the histories of the shares that gave no sample age too
        ageHistoriesIfDue(now: timestamp)

        // one probe per mount: a hung mount keeps its thread blocked in the
        // kernel (sizeOf refuses a second probe while one is outstanding),
        // and that refusal arrives here as another poll without a sample
        let results: [(NetworkVolume, SizeInfo?)] = await withTaskGroup(of: (NetworkVolume, SizeInfo?).self) { group in
            for volume in networkVolumes {
                group.addTask {
                    do {
                        return (volume, try await self.sizeOf(volume: volume, at: timestamp))
                    } catch {
                        Log.network.error("error querying \(volume.localMount, privacy: .public): \(error, privacy: .public)")
                        return (volume, nil)
                    }
                }
            }
            var out: [(NetworkVolume, SizeInfo?)] = []
            for await r in group { out.append(r) }
            return out
        }

        for (volume, size) in results {
            if let size {
                knownNetworkVolumes[volume.localMount]?.lastSample = timestamp
                networkMisses[volume.localMount] = nil
                Log.network.debug("got size \(String(describing: size), privacy: .public) for \(volume.localMount, privacy: .public)")
                var history = networkHistories[volume.localMount] ?? VolumeHistory()
                history.appending(size, pollInterval: networkPollInterval)
                networkHistories[volume.localMount] = history
            } else {
                // no sample this poll: count it, so the share can be shown as
                // not connected after several in a row
                networkMisses[volume.localMount, default: 0] += 1
            }
        }

        if let keeper = NetworkVolumeRecordKeeper(directory: recordDirectory) {
            do { try await keeper.save(known: Array(knownNetworkVolumes.values)) }
            catch { Log.persistence.error("error saving known network volumes: \(error, privacy: .public)") }
        }

        // the stores are bounded (decision 4528); the view models get the
        // recent full-resolution tail, the chart reads the tiers
        return (networkVolumes, networkHistories.mapValues { $0.raw })
    }
    
    func recordLocalVolumeSizes() async throws -> LocalVolumeRecords {
        // use the same timestamp for all of them,
        // instead of having them be very slightly different
        let now = clock()
        let timestamp = now.timeIntervalSince1970
        // the histories of the volumes that gave no sample age too
        ageHistoriesIfDue(now: timestamp)

        // all volumes are probed in parallel, off this actor; a stalled one
        // times out and simply gets no sample this poll
        let results: [(LocalVolume, SizeInfo?)] = await withTaskGroup(of: (LocalVolume, SizeInfo?).self) { group in
            for volume in volumes {
                group.addTask {
                    do {
                        return (volume, try await self.sizeOf(volume: volume, at: timestamp))
                    } catch {
                        Log.volumes.error("error querying size of \(volume.name, privacy: .public) at \(volume.mountPoint, privacy: .public): \(error, privacy: .public)")
                        return (volume, nil)
                    }
                }
            }
            var out: [(LocalVolume, SizeInfo?)] = []
            for await r in group { out.append(r) }
            return out
        }
        for (volume, size) in results {
            if let size {
                var history = localHistories[volume.key] ?? VolumeHistory()
                history.appending(size, pollInterval: localPollInterval)
                localHistories[volume.key] = history
            }
        }

        // the stores are bounded (decision 4528); the view models get the
        // recent full-resolution tail, the chart reads the tiers
        return localHistories.mapValues { $0.raw }
    }


    // size of local volume
    func sizeOf(volume: LocalVolume, at timestamp: TimeInterval) async throws -> SizeInfo? {
        // one outstanding probe per volume: a stalled disk keeps its thread
        // blocked in the kernel, don't pile more on top of it
        let key = volume.key
        guard localInFlight.begin(key) else {
            throw DiskFreeError.probeStillInFlight(path: volume.mountPoint)
        }
        let inFlight = localInFlight
        let seam = localProbe
        let cache = capacityCache
        let timeout = localTimeoutSeconds
        let outcome: LocalProbeOutcome = try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce<LocalProbeOutcome>(continuation)
            DispatchQueue.global().async {
                let outcome = Manager.probe(volume, timestamp: timestamp, seam: seam, cache: cache)
                inFlight.end(key)
                once.resume(.success(outcome))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.resume(.failure(DiskFreeError.probeTimedOut(path: volume.mountPoint)))
            }
        }
        switch outcome {
        case .sample(let size): return size
        case .failed: return nil
        case .wrongVolume:
            Log.volumes.info("\(volume.mountPoint, privacy: .public) is not the expected volume; requesting a re-list")
            relistRequested = true
            return nil
        }
    }

    /// true once if a probe found something other than the expected volume
    func takeRelistRequest() -> Bool {
        defer { relistRequested = false }
        return relistRequested
    }

    /// Runs on a background thread.
    static func probe(_ volume: LocalVolume, timestamp: TimeInterval,
                      seam: LocalProbeSeam, cache: CapacityCache) -> LocalProbeOutcome
    {
        let path = volume.mountPoint
        guard let fs = seam.statfs(path, timestamp) else { return .failed }
        guard mountMatches(mountOn: fs.mountOn, expectedMount: path) else { return .wrongVolume }
        if let expected = volume.uuid, !expected.isEmpty {
            // unknown (nil) is not a mismatch; a different UUID is
            if let actual = seam.uuid(path), actual.caseInsensitiveCompare(expected) != .orderedSame {
                return .wrongVolume
            }
        }
        return .sample(cache.apply(key: volume.key, base: fs.size, now: timestamp) {
            seam.capacity(path)
        })
    }
    
    // true when statfs answered for the share itself. If the share is gone but
    // its mount-point directory remains, statfs describes the containing volume.
    static func mountMatches(mountOn: String, expectedMount: String) -> Bool {
        NetworkVolume.normalizedMountPath(mountOn) == NetworkVolume.normalizedMountPath(expectedMount)
    }

    static func sample(from fs: statfs, expectedMount: String, timestamp: TimeInterval) -> SizeInfo? {
        var fs = fs
        let on = withUnsafePointer(to: &fs.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard mountMatches(mountOn: on, expectedMount: expectedMount) else { return nil }
        return SizeInfo(statfs: fs, timestamp: timestamp)
    }

    // size of network volume
    func sizeOf(volume: NetworkVolume, at timestamp: TimeInterval) async throws -> SizeInfo? {
        if let networkSizeOverride {
            return try await networkSizeOverride(volume, timestamp)
        }
        // one outstanding probe per mount: a hung mount keeps its thread
        // blocked in the kernel, don't pile more on top of it
        let path = volume.localMount
        guard inFlightProbes.begin(path) else {
            throw DiskFreeError.probeStillInFlight(path: path)
        }
        let inFlight = inFlightProbes
        let probe = networkProbeOverride
        let timeout = dfTimeoutSeconds
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce<SizeInfo?>(continuation)
            DispatchQueue.global().async {
                let size: SizeInfo?
                if let probe {
                    size = probe(path, timestamp)
                } else {
                    var fs = statfs()
                    size = statfs(path, &fs) == 0
                        ? Manager.sample(from: fs, expectedMount: path, timestamp: timestamp)
                        : nil
                }
                inFlight.end(path)
                once.resume(.success(size))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.resume(.failure(DiskFreeError.probeTimedOut(path: path)))
            }
        }
    }
}

final class InFlightProbes: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: Set<String> = []
    func begin(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return paths.insert(path).inserted
    }
    func end(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        paths.remove(path)
    }
}

final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    init(_ c: CheckedContinuation<T, any Error>) { continuation = c }
    func resume(_ result: Result<T, any Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(with: result)
    }
}




/// What a local probe found.
enum LocalProbeOutcome: Sendable {
    case sample(SizeInfo)
    case failed
    case wrongVolume // statfs/UUID describe some other volume
}

struct LocalStatfs: Sendable {
    let mountOn: String
    let size: SizeInfo
}

/// The system calls behind a local probe, replaceable in tests.
struct LocalProbeSeam: Sendable {
    /// cheap: statfs of the path
    var statfs: @Sendable (_ path: String, _ timestamp: TimeInterval) -> LocalStatfs?
    /// expensive: (important, opportunistic) available capacity
    var capacity: @Sendable (_ path: String) -> (important: Int, opportunistic: Int)?
    /// the volume UUID string at the path
    var uuid: @Sendable (_ path: String) -> String?

    static let live = LocalProbeSeam(
        statfs: { path, ts in
            liveStatfs(path, timestamp: ts)
        },
        capacity: { path in
            let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey,
                                             .volumeAvailableCapacityForOpportunisticUsageKey]
            guard let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
                  let i = v.volumeAvailableCapacityForImportantUsage,
                  let o = v.volumeAvailableCapacityForOpportunisticUsage
            else { return nil }
            return (Int(i), Int(o))
        },
        uuid: { path in
            try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        })
}

/// Remembers, per volume, when the expensive important/opportunistic figures were
/// last read and how far they were from statfs's number, so polls in between can
/// apply that purgeable offset to the cheap statfs value.
final class CapacityCache: @unchecked Sendable {
    static let refreshInterval: TimeInterval = 60
    private struct Entry { var at: TimeInterval; var importantOffset: Int; var opportunisticExtra: Int }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func apply(key: String, base: SizeInfo, now: TimeInterval,
               lookup: () -> (important: Int, opportunistic: Int)?) -> SizeInfo
    {
        lock.lock()
        let entry = entries[key]
        lock.unlock()
        var e = entry
        if entry == nil || now - entry!.at >= Self.refreshInterval || now < entry!.at {
            if let c = lookup() {
                if c.important <= 0 && base.importantCapacity > 0 {
                    // macOS answered 0 for a volume statfs says has free space:
                    // no usable answer, keep the statfs figures (the entry is
                    // still stored, so the lookup runs at most once per interval)
                    e = Entry(at: now, importantOffset: 0, opportunisticExtra: 0)
                } else if c.opportunistic <= 0 {
                    // keep the important offset, but do not read "used" as the
                    // whole disk: no extra purgeable allowance this refresh
                    e = Entry(at: now,
                              importantOffset: c.important - base.importantCapacity,
                              opportunisticExtra: 0)
                } else {
                    e = Entry(at: now,
                              importantOffset: c.important - base.importantCapacity,
                              opportunisticExtra: c.opportunistic - c.important)
                }
                lock.lock(); entries[key] = e; lock.unlock()
            }
        }
        guard let e else { return base }
        let important = min(max(base.importantCapacity + e.importantOffset, 0), base.totalCapacity)
        let opportunistic = min(max(important + e.opportunisticExtra, 0), base.totalCapacity)
        return SizeInfo(importantCapacity: important, opportunisticCapacity: opportunistic,
                        totalCapacity: base.totalCapacity, timestamp: base.timestamp)
    }
}

private func liveStatfs(_ path: String, timestamp: TimeInterval) -> LocalStatfs? {
    var fs = statfs()
    guard statfs(path, &fs) == 0, let size = SizeInfo(statfs: fs, timestamp: timestamp) else { return nil }
    let on = withUnsafePointer(to: &fs.f_mntonname) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
    }
    return LocalStatfs(mountOn: on, size: size)
}
