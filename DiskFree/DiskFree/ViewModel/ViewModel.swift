import os
import SwiftUI
import Combine

@MainActor @Observable
public final class ViewModel {

    /*
     property wrappers used with @Observable:
     
     @Bindable
     @State
     @Environment

     https://forums.developer.apple.com/forums/thread/735416
     
     */
    var localVolumes: [VolumeViewModel] = [] {
        didSet { refreshAllVolumes() }
    }
    var networkVolumes: [VolumeViewModel] = [] {
        didSet { refreshAllVolumes() }
    }

    /// local + network volumes, most free space first.  Stored so views don't
    /// re-sort on every access; refreshed when either list changes and in applyColors.
    private(set) var allVolumes: [VolumeViewModel] = []

    private func refreshAllVolumes() {
        let sorted = (localVolumes + networkVolumes)
          .sorted { $0.lastFreeSize() > $1.lastFreeSize() }
        // avoid invalidating observers when nothing changed
        if sorted.map(\.id) != allVolumes.map(\.id) {
            allVolumes = sorted
        }
        // Separate layout: local volumes by free space, then network volumes
        let separate = localVolumes.sorted { $0.lastFreeSize() > $1.lastFreeSize() } + networkVolumes
        if separate.map(\.id) != localVolumesSortedByEmptyFirst.map(\.id) {
            localVolumesSortedByEmptyFirst = separate
        }
    }
    
    var preferences = Preferences() {
        didSet {
            // clamp settings that could spin the poll loops
            let clean = preferences.sanitized()
            if clean.localPollIntervalSeconds != preferences.localPollIntervalSeconds
                || clean.networkPollIntervalSeconds != preferences.networkPollIntervalSeconds
                || clean.maxDataAgeMinutes != preferences.maxDataAgeMinutes
            {
                preferences = clean
            }
            pushThresholdsToVolumes()
        }
    }

    /// clamp preferences in place (call after the user edits a setting)
    func sanitizePreferences() { preferences = preferences.sanitized() }

    /// keep every volume's low-space thresholds in step with preferences;
    /// only assigns on change so unrelated edits don't invalidate volume views
    private func pushThresholdsToVolumes() {
        let warning = preferences.lowSpaceWarningThresholdGigs
        let error = preferences.lowSpaceErrorThresholdGigs
        // the poll interval each kind of volume samples at; the didSet on
        // pollIntervalSeconds only recomputes the chart on a real change
        let localInterval = TimeInterval(Self.effectiveLocalInterval(preferences.localPollIntervalSeconds))
        let networkInterval = TimeInterval(Self.effectiveNetworkInterval(preferences.networkPollIntervalSeconds))
        for v in localVolumes + networkVolumes {
            if v.lowSpaceWarningThresholdGigs != warning { v.lowSpaceWarningThresholdGigs = warning }
            if v.lowSpaceErrorThresholdGigs != error { v.lowSpaceErrorThresholdGigs = error }
            v.retentionSeconds = preferences.maxDataAgeMinutes * 60
            v.pollIntervalSeconds = v.isNetwork ? networkInterval : localInterval
        }
    }
    
    var warningLocalVolumes: Set<String> = []
    var errorLocalVolumes: Set<String> = []
    var warningNetworkVolumes: Set<String> = []
    var errorNetworkVolumes: Set<String> = []
    var volumeRecordsTimeDurationSeconds: TimeInterval = 0 {
        didSet { updateToolbarDuration() }
    }

    /// Toolbar text; whole minutes (seconds under a minute), so it changes
    /// once a minute rather than every poll.  Empty when there is no data.
    private(set) var toolbarDurationText: String = ""

    private func updateToolbarDuration() {
        let secs = volumeRecordsTimeDurationSeconds
        let text: String
        if secs <= 0 {
            text = ""
        } else if secs < 60 {
            text = "The last \(Int(secs)) seconds of free space"
        } else {
            text = "The last \(Int(secs / 60)) minutes of free space"
        }
        if text != toolbarDurationText { toolbarDurationText = text }
    }

    private var cancellables: Set<AnyCancellable> = []

    /// true only for App Store screenshot launches: demo data, no polling,
    /// nothing read from or written to disk
    let isDemo: Bool

    /// screenshot mode: deterministic demo volumes, see ScreenshotMode
    init(demo: Bool) {
        precondition(demo)
        self.isDemo = true
        ScreenshotMode.populate(self)
    }

    func applyDemoColors() { applyColors() }

    /// Loads the stored preferences (nil when there are none). Replaceable in tests.
    typealias PreferenceLoader = @Sendable () async -> Preferences?

    /// Completes once the stored preferences have been applied.  Discovery and the
    /// first network reconcile await it so the saved choices are in place first.
    private(set) var preferencesLoaded: Task<Void, Never>?

    /// True once the stored preferences have been read (or found to be missing).
    /// Nothing is written to disk before then: an early save or quit would
    /// overwrite the user's file with the defaults.
    private var preferencesLoadCompleted = false

    init(preferenceLoader: PreferenceLoader? = nil) {
        self.isDemo = false
        Speaker.warmVoiceCache()
        observeTermination()
        let loader: PreferenceLoader = preferenceLoader ?? { [preferenceManager] in
            try? await preferenceManager?.loadPreferences()
            return await preferenceManager?.getPreferences()
        }
        preferencesLoaded = Task { [weak self] in
            defer { self?.preferencesLoadCompleted = true }
            guard let loaded = await loader() else { return }
            let clean = loaded.sanitized()
            guard let self else { return }
            self.preferences = clean
            await self.manager.set(maxDataAgeMinutes: clean.maxDataAgeMinutes)
        }
    }

    let manager = Manager()

    /// replaceable in tests (point them at a temporary directory)
    var localVolumeRecordKeeper = LocalVolumeRecordKeeper()
    var networkVolumeRecordKeeper = NetworkVolumeRecordKeeper()

    /// records are written to disk at most this often while polling
    nonisolated static let recordSaveInterval: TimeInterval = 5 * 60
    /// clock for the save policy; replaceable in tests
    var now: () -> Date = { Date() }
    private var lastRecordSave: Date?
    private var pendingLocalRecords: LocalVolumeRecords?
    private var pendingNetworkRecords: NetworkVolumeRecords?
    private var saveTask: Task<Void, Never>?

    /// Queue a save if the interval has passed (or `force`).  Superseded
    /// requests are dropped: only the newest records are written.
    private func requestRecordSave(local: LocalVolumeRecords? = nil,
                                   network: NetworkVolumeRecords? = nil,
                                   force: Bool = false)
    {
        guard persistsToDisk, !isDemo else { return }
        if let local { newLocalVolumeSizes = local }
        if let network { newNetworkVolumeSizes = network }
        let t = now()
        if !force {
            if let last = lastRecordSave, t.timeIntervalSince(last) < Self.recordSaveInterval { return }
        }
        lastRecordSave = t
        if !newLocalVolumeSizes.isEmpty { pendingLocalRecords = newLocalVolumeSizes }
        if !newNetworkVolumeSizes.isEmpty { pendingNetworkRecords = newNetworkVolumeSizes }
        if saveTask == nil { startSaveTask() }
    }

    private func startSaveTask() {
        saveTask = Task { [weak self] in
            while let self, let (l, n) = self.takePending() {
                if let l {
                    do { try await self.localVolumeRecordKeeper?.save(records: l) }
                    catch { Log.persistence.error("cannot save local volume records: \(error, privacy: .public)") }
                }
                if let n {
                    do { try await self.networkVolumeRecordKeeper?.save(records: n) }
                    catch { Log.persistence.error("cannot save network volume records: \(error, privacy: .public)") }
                }
            }
            self?.saveTask = nil
        }
    }

    private func takePending() -> (LocalVolumeRecords?, NetworkVolumeRecords?)? {
        if pendingLocalRecords == nil && pendingNetworkRecords == nil { return nil }
        defer { pendingLocalRecords = nil; pendingNetworkRecords = nil }
        return (pendingLocalRecords, pendingNetworkRecords)
    }

    /// Write the latest records now (window closed, app terminating).
    func saveRecordsNow() { requestRecordSave(force: true) }

    /// Wait for any queued record save to finish (tests).
    func flushSaves() async { await saveTask?.value }

    private var terminationObserver: NSObjectProtocol?
    func observeTermination() {
        guard terminationObserver == nil, !isDemo else { return }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main)
        { [weak self] _ in
            MainActor.assumeIsolated { self?.saveOnTermination() }
        }
    }

    /// How long the final write may take before the process exits without it.
    nonisolated static let terminationSaveTimeout: TimeInterval = 5

    /// Blocking final write of the latest preferences and volume records; the
    /// process may exit right after this returns.  Preferences go first, so the
    /// bounded wait below is spent on them.  Nothing is written before the stored
    /// preferences have loaded: a quit that early would replace the user's file
    /// with the defaults.
    func saveOnTermination() {
        guard persistsToDisk, !isDemo else { return }
        let l = newLocalVolumeSizes, n = newNetworkVolumeSizes
        let lk = localVolumeRecordKeeper, nk = networkVolumeRecordKeeper
        let writePrefs = preferencesLoadCompleted
        let prefs = preferences, pm = preferenceManager
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            if writePrefs, let pm {
                do {
                    await pm.set(preferences: prefs)
                    try await pm.writePreferences()
                } catch {
                    Log.persistence.error("error saving preferences: \(error, privacy: .public)")
                }
            }
            if !l.isEmpty { try? await lk?.save(records: l) }
            if !n.isEmpty { try? await nk?.save(records: n) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + Self.terminationSaveTimeout)
    }

    var preferenceManager = PreferenceManager()
    
    var newLocalVolumeSizes: LocalVolumeRecords = [:]

    var newNetworkVolumeSizes: NetworkVolumeRecords = [:]

    func decreaseFontSize() {
        if preferences.legendFontSize > 4 { // XXX hardcoded minimum
            preferences.legendFontSize -= 1
        }
        savePreferences()
    }

    func increaseFontSize() {
        preferences.legendFontSize += 1
        savePreferences()
    }

    /// Separate-layout order; stored (see refreshAllVolumes), not sorted in body
    private(set) var localVolumesSortedByEmptyFirst: [VolumeViewModel] = []

    /// false in tests: skip writing record and preference files
    var persistsToDisk = !TestHost.isActive
    /// test seam: the async preference load in init() would overwrite preferences
    var networkPollIntervalOverride: Int?
    /// test seam, like networkPollIntervalOverride (bypasses the clamp)
    var localPollIntervalOverride: Int?

    /// interval the local loop actually sleeps: preference clamped to its range
    nonisolated static func effectiveLocalInterval(_ seconds: Int) -> Int {
        min(max(seconds, Preferences.localPollIntervalRange.lowerBound), Preferences.localPollIntervalRange.upperBound)
    }
    nonisolated static func effectiveNetworkInterval(_ seconds: Int) -> Int {
        min(max(seconds, Preferences.networkPollIntervalRange.lowerBound), Preferences.networkPollIntervalRange.upperBound)
    }
    var currentLocalPollInterval: Int {
        localPollIntervalOverride ?? Self.effectiveLocalInterval(preferences.localPollIntervalSeconds)
    }

    func listNetworkVolumes() {
        if networkVolumeTask != nil { return }
        let manager = self.manager
        self.networkVolumeTask = Task.detached { [weak self] in
            _ = await manager.loadStoredNetworkVolumeRecords()

            var isFirst = true
            // iterate until we are cancelled or the model goes away
            while !Task.isCancelled {
                guard let seconds = await self?.networkPollOnce() else { return }
                if Task.isCancelled { return }
                // don't sleep the first time so the graph updates quicker
                if !isFirst {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(max(seconds, 0)*1_000_000_000))
                    } catch { return }
                }
                isFirst = false
            }
        }
    }

    /// Consecutive polls without a sample after which a network share is
    /// shown as not connected.  The network poll runs every
    /// `preferences.networkPollIntervalSeconds` (30 s by default, 5 s at the
    /// shortest), so three misses are about 90 s of silence at the default
    /// interval: one would dim the legend for a single slow probe, which is
    /// already bounded by `Manager.dfTimeoutSeconds` (10 s), and three keeps
    /// a share that comes back from reading as broken for minutes.
    nonisolated static let networkShareMissLimit = 3

    /// One network poll.  Returns the poll interval, or nil if cancelled.
    func networkPollOnce() async -> Int? {
        await preferencesLoaded?.value
        do {
            let (newNetworkVolumes, sizeRecords) =
              try await manager.recordNetworkVolumeSizes()

            // Reconcile before the view update: the not-connected state comes
            // from probe evidence only, and checkSpaceAlerts (called from
            // networkRecordViewUpdate) then stays quiet about a share that
            // just went stale, and says nothing again merely because it
            // reconnected.
            let missedPolls = await manager.networkShareMisses()
            reconcileNetworkShares(newNetworkVolumes,
                                   missedPolls: missedPolls,
                                   records: sizeRecords)

            await networkRecordViewUpdate(volumes: newNetworkVolumes,
                                          records: sizeRecords)
        } catch is CancellationError {
            return nil
        } catch {
            Log.volumes.error("\(error, privacy: .public)")
        }
        return networkPollIntervalOverride ?? Self.effectiveNetworkInterval(preferences.networkPollIntervalSeconds)
    }

    func listLocalVolumes() {
        if listingTask != nil { return }
        startObservingMounts()
        self.listingTask = Task.detached { [weak self] in
            do {
                guard let found = try await self?.discoverLocalVolumes() else { return }
                _ = found
                if Task.isCancelled { return }
                await self?.startLocalVolumeTask()
            } catch {
                Log.volumes.error("\(error, privacy: .public)")
            }
        }
    }

    func discoverLocalVolumes(listing: (() async throws -> [LocalVolume])? = nil) async throws -> [LocalVolume] {
        await preferencesLoaded?.value
        let volumes: [LocalVolume]
        if let listing { volumes = try await listing() } else { volumes = try await manager.listLocalVolumes() }
        await manager.loadStoredLocalVolumeRecords(volumes: volumes)
        migrateHiddenNames(discovered: volumes)
        migrateLegacySelection(discovered: volumes)
        var colorIndex = 0
        localVolumes = volumes.map {
            let ret = VolumeViewModel(volume: $0,
                                      color: lineColors[colorIndex],
                                      preferences: preferences)
            colorIndex += 1
            if colorIndex >= lineColors.count { colorIndex = 0 }
            ret.isSelected = !preferences.localVolumesHidden.contains($0.key)
            return ret
        }
        return volumes
    }

    // MARK: mount notifications

    /// test seam: where mount notifications are observed
    var mountNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    /// delay that coalesces bursts of notifications (a mount posts several)
    var mountDebounceSeconds: Double = 0.5
    private var mountObservers: [NSObjectProtocol] = []
    private var mountDebounceTask: Task<Void,Never>?

    var isObservingMounts: Bool { !mountObservers.isEmpty }

    func startObservingMounts() {
        if isObservingMounts { return }
        let names: [Notification.Name] = [NSWorkspace.didMountNotification,
                                          NSWorkspace.didUnmountNotification,
                                          NSWorkspace.didRenameVolumeNotification]
        mountObservers = names.map { name in
            mountNotificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleMountNotification() }
            }
        }
    }

    func stopObservingMounts() {
        for o in mountObservers { mountNotificationCenter.removeObserver(o) }
        mountObservers = []
        mountDebounceTask?.cancel()
        mountDebounceTask = nil
    }

    /// A volume was mounted, unmounted or renamed: re-list shortly, and poll
    /// the network volumes now (Finder-mounted shares post these too).
    func handleMountNotification() {
        guard isObservingMounts else { return }
        mountDebounceTask?.cancel()
        let delay = mountDebounceSeconds
        mountDebounceTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(max(delay, 0)*1_000_000_000)) }
            catch { return }
            guard let self, self.isObservingMounts else { return }
            await self.rediscoverLocalVolumes()
            if self.networkVolumeTask != nil, !Task.isCancelled {
                _ = await self.networkPollOnce()
            }
        }
    }

    private var listingTask: Task<Void,Never>?
    private var localVolumeTask: Task<Void,Never>?
    private var networkVolumeTask: Task<Void,Never>?

    /// True while the polling loops are running.
    var isPolling: Bool { listingTask != nil && networkVolumeTask != nil }

    /// Starts the local and network polling loops.  Idempotent: calling it again
    /// (or from a second window) never starts a second set of loops.
    func startPolling() {
        if isDemo { return }
        listLocalVolumes()
        listNetworkVolumes()
    }

    /// Cancel all polling loops (app shutting down).  A later listLocalVolumes() /
    /// listNetworkVolumes() starts them again.
    func stopPolling() {
        stopObservingMounts()
        listingTask?.cancel()
        localVolumeTask?.cancel()
        networkVolumeTask?.cancel()
        listingTask = nil
        localVolumeTask = nil
        networkVolumeTask = nil
        saveRecordsNow()
    }

    /// Like stopPolling(), but returns only after the cancelled loops have finished.
    func stopPollingAndWait() async {
        let tasks = [listingTask, localVolumeTask, networkVolumeTask]
        stopPolling()
        for t in tasks { t?.cancel(); await t?.value }
    }

    /// The Y axis to use when there is nothing to plot (no volumes yet, none
    /// selected, or both curves switched off): a small, usable range instead of
    /// a sentinel or a zero-height axis.
    static let emptyChartRange: ClosedRange<UInt> = 0...100

    public func chartRange(showFree: Bool, showUsed: Bool) -> ClosedRange<UInt> {
        guard showFree || showUsed else { return Self.emptyChartRange }

        // only volumes that will actually draw a line can shape the axis
        let plotted = (localVolumes + networkVolumes).filter {
            $0.isSelected && $0.isMounted && !$0.chartSizes.isEmpty
        }
        guard !plotted.isEmpty else { return Self.emptyChartRange }

        let plotMin = plotted.reduce(UInt.max) { Swift.min($0, $1.minGigs(showFree: showFree, showUsed: showUsed)) }
        let plotMax = plotted.reduce(UInt(0)) { Swift.max($0, $1.maxGigs(showFree: showFree, showUsed: showUsed)) }

        guard plotMin < plotMax else {
            // a flat line still needs an axis with some height
            return 0...Swift.max(plotMax, 1)
        }

        let bufferGigs = (plotMax-plotMin)/8

        let min = plotMin > bufferGigs ? plotMin - bufferGigs : 0
        let max = plotMax < UInt.max - bufferGigs ? plotMax + bufferGigs : UInt.max

        return min...max
    }
    
    func clearAll() {
        for volumeViewModel in localVolumes {
            volumeViewModel.isSelected = false
            preferences.localVolumesHidden.insert(volumeViewModel.volume.key)
        }
        savePreferences()
    }

    func selectAll() {
        for volumeViewModel in localVolumes {
            volumeViewModel.isSelected = true
            preferences.localVolumesHidden.remove(volumeViewModel.volume.key)
        }
        savePreferences()
    }

    /// An older preferences file only had the set of volumes to show.  Use it once:
    /// hide the discovered volumes that are not in it.
    func migrateLegacySelection(discovered volumes: [LocalVolume]) {
        guard let legacy = preferences.legacyLocalVolumesToShow else { return }
        preferences.legacyLocalVolumesToShow = nil
        preferences.localVolumesHidden = Set(volumes.filter { !legacy.contains($0.name) }.map { $0.key })
        savePreferences()
    }

    /// Hidden entries stored by volume name move to the key of the one mounted
    /// volume with that name; other names are dropped.
    func migrateHiddenNames(discovered volumes: [LocalVolume]) {
        let hidden = preferences.localVolumesHidden
        let migrated = Set(Manager.migrateNameKeys(Dictionary(uniqueKeysWithValues: hidden.map { ($0, ()) }),
                                                   volumes: volumes,
                                                   merge: { a, _ in a }).keys)
        if migrated != hidden {
            preferences.localVolumesHidden = migrated
            savePreferences()
        }
    }

    /// Where spoken alerts go; tests replace it. `voice` is an installed voice id or
    /// "" for the system default.
    @ObservationIgnored nonisolated(unsafe) var speak: (String, String) -> Void = { message, voice in
        say(message, as: voice)
    }

    /// Free space must rise this far above the threshold before a low volume is
    /// announced as recovered, so a disk hovering at the threshold stays quiet.
    static func recoveryMargin(for threshold: UInt) -> UInt {
        max(2, (threshold + 19) / 20)
    }

    /// The one alert path for local and network volumes.
    func checkSpaceAlerts(for volume: VolumeViewModel, oldSize: SizeInfo?, newSize: SizeInfo?) {
        guard volume.isSelected, volume.isMounted, oldSize != nil, let newSize else { return }
        let isNetwork: Bool
        if case .network = volume.volume { isNetwork = true } else { isNetwork = false }
        if preferences.soundVoiceOnErrors {
            potentialSizeAudio(newSize: newSize, of: volume,
                               warningThreshold: preferences.lowSpaceErrorThresholdGigs,
                               badText: "Low Disk Space Error.  $0 is running EXTREMELY low on free space.  It now has only $1 gigabytes of free space left.",
                               goodText: "$0 is no longer extremely low on free space.  It now has $1 gigabytes of free space left.",
                               lowVolumes: isNetwork ? \.errorNetworkVolumes : \.errorLocalVolumes,
                               with: preferences.errorVoice)
        }
        if preferences.soundVoiceOnWarnings {
            potentialSizeAudio(newSize: newSize, of: volume,
                               warningThreshold: preferences.lowSpaceWarningThresholdGigs,
                               badText: "Low Disk Space Warning.  $0 is running low on free space.  It now has only $1 gigabytes of free space left.",
                               goodText: "$0 is no longer low on free space.  It now has $1 gigabytes of free space left.",
                               lowVolumes: isNetwork ? \.warningNetworkVolumes : \.warningLocalVolumes,
                               with: preferences.warningVoice)
        }
    }

    private func potentialSizeAudio(newSize: SizeInfo,
                                    of volume: VolumeViewModel,
                                    warningThreshold: UInt,
                                    badText: String,
                                    goodText: String,
                                    lowVolumes: ReferenceWritableKeyPath<ViewModel, Set<String>>,
                                    with voice: String)
    {
        let key = volume.volume.key
        let fill = { (text: String) in
            text.replacingOccurrences(of: "$0", with: volume.volume.name)
                .replacingOccurrences(of: "$1", with: "\(newSize.gigsFree)")
        }
        if self[keyPath: lowVolumes].contains(key) {
            if newSize.gigsFree > warningThreshold + Self.recoveryMargin(for: warningThreshold) {
                self[keyPath: lowVolumes].remove(key)
                speak(fill(goodText), voice)
            }
        } else if newSize.gigsFree < warningThreshold {
            Log.volumes.info("low space: \(volume.volume.name, privacy: .public) gigsFree \(newSize.gigsFree, privacy: .public)")
            self[keyPath: lowVolumes].insert(key)
            speak(fill(badText), voice)
        }
    }

    private let lineColors: [Color] =
      [
        .blue,
        .cyan,
        .indigo,
        .brown,
        .yellow,
        .pink,
        .orange,
        .purple,
      ]
    /*
     [.mint,
     .green,
     
     .orange,

     .teal,

     */

    func networkRecordViewUpdate(volumes: [NetworkVolume],
                                         records: NetworkVolumeRecords,
                                         shouldSave: Bool = true) async
    {
        if shouldSave { requestRecordSave(network: records) }


        await MainActor.run {
            self.newNetworkVolumeSizes = records
            
            for volume in self.networkVolumes {
                if let newSizes = self.newNetworkVolumeSizes[volume.volume.key] {
                    let oldSize = volume.lastSize
                    volume.lastSize = newSizes.last
                    volume.sizes = newSizes
                    checkSpaceAlerts(for: volume, oldSize: oldSize, newSize: newSizes.last)
                }
            }

            // apply colors here
            applyColors()
        }
    }

    func localRecordViewUpdate(records: LocalVolumeRecords,
                                       duration: TimeInterval,
                                       shouldSave: Bool = true) async
    {

        if shouldSave { requestRecordSave(local: records) }

        await MainActor.run {
            self.newLocalVolumeSizes = records

            self.volumeRecordsTimeDurationSeconds = duration
            
            for volume in self.localVolumes {

                if let newSizes = self.newLocalVolumeSizes[volume.volume.key] {

                    let oldSize = volume.lastSize
                    let newSize = newSizes.last
                    
                    volume.lastSize = newSize
                    volume.sizes = newSizes

                    checkSpaceAlerts(for: volume, oldSize: oldSize, newSize: newSize)

                }
            }
            // only assign when the order changed, so Observation doesn't
            // invalidate every view reading localVolumes on each poll
            if let sorted = Self.sortedIfChanged(self.localVolumes) {
                self.localVolumes = sorted
            }

            // apply colors here
            applyColors()
        }
    }

    /// Volumes sorted by total size (largest first), or nil if already in that order.
    static func sortedIfChanged(_ volumes: [VolumeViewModel]) -> [VolumeViewModel]? {
        let sorted = volumes.sorted {
            $0.lastSize?.totalSize_k ?? 0 > $1.lastSize?.totalSize_k ?? 0
        }
        return sorted.map(\.id) == volumes.map(\.id) ? nil : sorted
    }

    func applyColors() {
        refreshAllVolumes()   // lastSize values may have changed
        let volumesEmptyFirst = self.allVolumes.filter { $0.isSelected && $0.isMounted }
        
        var colorIndex = 0
        var lastSelectedViewModel: VolumeViewModel? = nil
        var firstSelectedViewModel: VolumeViewModel? = nil

        let minHue = 0.3
        let maxHue = 1.0

        
        var hueStep = 1.0
        if volumesEmptyFirst.count > 1 {
            hueStep = (maxHue-minHue)/Double(volumesEmptyFirst.count-1)
        }

        var currentHue = minHue 
        
        for volumeViewModel in volumesEmptyFirst {
            // guarded below: every poll must not invalidate the chart

            if firstSelectedViewModel == nil {
                firstSelectedViewModel = volumeViewModel
                //                    volumeViewModel.lineColor = .green
            } else {
                //                    volumeViewModel.lineColor = lineColors[colorIndex]
                colorIndex += 1
                if colorIndex >= lineColors.count { colorIndex = 0 }
            }
            // 0.00 - dark red
            // 0.25 - greenish
            // 0.50 - bluish
            // 0.75 - purple
            // 1.00 - red again
            
            let hueColor = Color(hue: currentHue, saturation: 1, brightness: 1)
            if volumeViewModel.lineColor != hueColor { volumeViewModel.lineColor = hueColor }
            currentHue += hueStep
            lastSelectedViewModel = volumeViewModel
        }

        for v in self.allVolumes {
            let full = v === lastSelectedViewModel
            let empty = v === firstSelectedViewModel
            if v.isMostFull != full { v.isMostFull = full }
            if v.isMostEmpty != empty { v.isMostEmpty = empty }
        }
    }
    
    private func startLocalVolumeTask() {
        if localVolumeTask != nil { return }
        self.localVolumeTask = Task.detached { [weak self] in
            var isFirst = true
            var pollCount = 0
            // iterate until we are cancelled or the model goes away
            while !Task.isCancelled {
                guard let seconds = await self?.localPollOnce() else { return }

                if Task.isCancelled { return }

                // don't sleep the first time so the graph updates quicker
                if !isFirst {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(max(seconds, 0)*1_000_000_000))
                    } catch { return }
                }
                isFirst = false

                // periodically re-discover local volumes
                pollCount += 1
                let every = Self.rediscoveryPollCount(pollIntervalSeconds: seconds)
                if pollCount >= every {
                    pollCount = 0
                    await self?.rediscoverLocalVolumes()
                }
            }
        }
    }

    /// One local poll.  Returns the poll interval, or nil if cancelled.
    private func localPollOnce() async -> Int? {
        do {
                    let records = try await self.manager.recordLocalVolumeSizes()
            // time span of the records, computed off the main actor
            let duration = Date().timeIntervalSince1970 - oldestTime(from: records)
                    await self.localRecordViewUpdate(records: records, duration: duration)
            // a probe hit the wrong volume (unclean eject): re-list now
            if await manager.takeRelistRequest() { await rediscoverLocalVolumes() }
        } catch is CancellationError {
            return nil
        } catch {
            Log.volumes.error("\(error, privacy: .public)")
        }
        return currentLocalPollInterval
    }

    func rediscoverLocalVolumes() async {
        do {
            let volumes = try await manager.listLocalVolumes()
            reconcileLocalVolumes(with: volumes)
        } catch {
            Log.volumes.error("error re-listing local volumes: \(error, privacy: .public)")
        }
    }

    /// number of polls between local volume re-discovery (about once a minute)
    nonisolated static func rediscoveryPollCount(pollIntervalSeconds: Int) -> Int {
        guard pollIntervalSeconds > 0 else { return 1 }
        return max(1, Int((60.0 / Double(pollIntervalSeconds)).rounded(.up)))
    }

    /// Merge freshly discovered volumes into localVolumes, by key.  Existing view
    /// models are kept (with the new name and mount point); new volumes are appended;
    /// volumes no longer present are kept with their history but marked not mounted.
    func reconcileLocalVolumes(with volumes: [LocalVolume]) {
        let present = Set(volumes.map(\.key))
        for existing in localVolumes {
            let mounted = present.contains(existing.volume.key)
            if existing.isMounted != mounted { existing.isMounted = mounted }
        }
        for volume in volumes {
            if let existing = localVolumes.first(where: { $0.volume.key == volume.key }) {
                // equality is by key only, so always replace to pick up a new name or mount point
                existing.volume = .local(volume)
            } else {
                let vm = VolumeViewModel(volume: volume,
                                         color: lineColors[localVolumes.count % lineColors.count],
                                         preferences: preferences)
                vm.isSelected = !preferences.localVolumesHidden.contains(volume.key)
                localVolumes.append(vm)
            }
        }
    }

    /// Merge the manager's known shares into networkVolumes, by mount.  Like
    /// `reconcileLocalVolumes`, existing view models are kept with their
    /// history and selection; a share remounted with another user, host or
    /// protocol keeps its view model — so its id, selection, history and alert
    /// state survive — and takes the new volume only when it really changed
    /// (decision 4518), so an ordinary poll invalidates no views.  New shares
    /// are appended selected from the hidden set.  This mirrors
    /// `reconcileNetworkVolumes`, plus the not-connected state; the poll calls
    /// this one.  `missedPolls` (from
    /// `Manager.networkShareMisses()`) counts each mount's consecutive polls
    /// without a sample: at `networkShareMissLimit` or more the share is
    /// marked not connected, and the first good sample puts it straight back.
    /// A share the manager has forgotten leaves the list; one that returns
    /// later gets a fresh view model following the stored hidden/shown choice.
    /// Returns whether anything changed.
    @discardableResult
    func reconcileNetworkShares(_ shares: [NetworkVolume],
                                missedPolls: [String: Int] = [:],
                                records: NetworkVolumeRecords = [:]) -> Bool
    {
        let known = Set(shares.map(\.localMount))
        var changed = false
        // a share the manager has forgotten (knownShareExpiry) leaves the list
        if networkVolumes.contains(where: { !known.contains($0.volume.key) }) {
            networkVolumes.removeAll { !known.contains($0.volume.key) }
            changed = true
        }
        for share in shares {
            let mounted = (missedPolls[share.localMount] ?? 0) < Self.networkShareMissLimit
            if let existing = networkVolumes.first(where: { $0.volume.key == share.localMount }) {
                if existing.volume != .network(share) {
                    existing.volume = .network(share)
                    changed = true
                }
                if existing.isMounted != mounted {
                    existing.isMounted = mounted
                    changed = true
                }
                if let sizes = records[share.localMount], sizes != existing.sizes {
                    existing.sizes = sizes
                    changed = true
                }
            } else {
                let vm = VolumeViewModel(volume: share,
                                          color: .purple,
                                          preferences: preferences)
                vm.isSelected = !preferences.networkVolumesHidden.contains(share.localMount)
                if let sizes = records[share.localMount] {
                    vm.sizes = sizes
                }
                networkVolumes.append(vm)
                changed = true
            }
        }
        return changed
    }

    /// Merge the currently mounted network shares into networkVolumes, by key
    /// (the mount path, which is also what the records and the hidden set use).
    /// A share remounted with another user, host or protocol keeps its view model
    /// — so its id, selection, history and alert state survive — and only its
    /// volume is replaced, and only when it really changed, so an ordinary poll
    /// does not invalidate the views.  Shares never seen before are appended.
    func reconcileNetworkVolumes(with volumes: [NetworkVolume], records: NetworkVolumeRecords) {
        for newVolume in volumes {
            if let existing = networkVolumes.first(where: { $0.volume.key == newVolume.localMount }) {
                if !(existing.volume == newVolume) {
                    existing.volume = .network(newVolume)
                }
                if let sizes = records[newVolume.localMount] {
                    existing.sizes = sizes
                }
            } else {
                let viewModel = VolumeViewModel(volume: .network(newVolume),
                                                color: .purple,
                                                preferences: preferences)
                viewModel.isSelected = !preferences.networkVolumesHidden.contains(newVolume.localMount)
                if let sizes = records[newVolume.localMount] {
                    viewModel.sizes = sizes
                }
                networkVolumes.append(viewModel)
            }
        }
    }

    func updateManager() {
        Task.detached {
          await self.manager.set(maxDataAgeMinutes: self.preferences.maxDataAgeMinutes)
        }
    }
    
    func update() {
        savePreferences()
    }

    func update(for volumeViewModel: VolumeViewModel? = nil) { 
        if let volumeViewModel {
            let name = volumeViewModel.volume.key
            let hide = !volumeViewModel.isSelected
            switch volumeViewModel.volume {
            case .network:
                if hide { preferences.networkVolumesHidden.insert(name) }
                else { preferences.networkVolumesHidden.remove(name) }
            case .local:
                if hide { preferences.localVolumesHidden.insert(name) }
                else { preferences.localVolumesHidden.remove(name) }
            }
        }
        savePreferences()
    }

    private var pendingPreferenceSave = false
    private var preferenceSaveTask: Task<Void, Never>?

    /// Queue a save of the current preferences.  Changes are coalesced: one
    /// writer runs at a time and each pass writes the preferences as they are
    /// then, so the newest change is the last one on disk however quickly they
    /// arrive.  The writer waits for the stored preferences to load first, so an
    /// early save cannot replace the user's file with the defaults.
    func savePreferences() {
        if isDemo || !persistsToDisk { return }
        pendingPreferenceSave = true
        if preferenceSaveTask == nil { startPreferenceSaveTask() }
    }

    private func startPreferenceSaveTask() {
        preferenceSaveTask = Task { [weak self] in
            while let self {
                await self.preferencesLoaded?.value
                // nothing is written before the stored preferences have loaded
                guard self.preferencesLoadCompleted, self.pendingPreferenceSave else { break }
                let prefsToSave = self.preferences
                self.pendingPreferenceSave = false
                do {
                    await self.preferenceManager?.set(preferences: prefsToSave)
                    try await self.preferenceManager?.writePreferences()
                } catch {
                    Log.persistence.error("error saving preferences: \(error, privacy: .public)")
                }
            }
            self?.preferenceSaveTask = nil
        }
    }

    /// Wait for any queued preference save to finish (tests).
    func flushPreferenceSaves() async { await preferenceSaveTask?.value }
}

