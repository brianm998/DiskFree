import Testing
import Foundation
import SwiftUI
@testable import DiskFree

struct VolumeViewModelTests {
    static let g = SizeInfo.oneGiga

    // free and used in gigs, out of a 1000G volume
    func sample(free: Int, used: Int, t: TimeInterval = 0) -> SizeInfo {
        SizeInfo(importantCapacity: free * Self.g,
                 opportunisticCapacity: (1000 - used) * Self.g,
                 totalCapacity: 1000 * Self.g,
                 timestamp: t)
    }

    func model(_ samples: [SizeInfo] = [], prefs: Preferences = Preferences()) -> VolumeViewModel {
        let lv = LocalVolume(name: "t", mountPoint: "/Volumes/t",
                             userVisibleMountPoint: "/Volumes/t",
                             isInternal: true, isEjectable: false)
        let m = VolumeViewModel(volume: lv, color: .blue, preferences: prefs)
        m.sizes = samples
        if !samples.isEmpty { m.history = VolumeHistory.seeded(with: samples, pollInterval: 4) }
        m.lastSize = samples.last
        return m
    }

    @Test @MainActor func thresholdChangesReachExistingVolumes() {
        let vm = ViewModel(demo: true)
        let m = model([sample(free: 50, used: 50)])
        vm.localVolumes = [m]
        vm.preferences.lowSpaceWarningThresholdGigs = 100
        vm.preferences.lowSpaceErrorThresholdGigs = 60
        #expect(m.showLowSpaceWarning)
        #expect(m.showLowSpaceError)
        vm.preferences.lowSpaceWarningThresholdGigs = 40
        #expect(!m.showLowSpaceWarning)
        vm.preferences.lowSpaceErrorThresholdGigs = 10
        #expect(!m.showLowSpaceError)
    }

    @Test @MainActor func wholePreferencesAssignmentUpdatesVolumes() {
        let vm = ViewModel(demo: true)
        let m = model([sample(free: 50, used: 50)])
        vm.localVolumes = [m]
        var p = Preferences()
        p.lowSpaceWarningThresholdGigs = 40
        p.lowSpaceErrorThresholdGigs = 10
        vm.preferences = p
        #expect(m.lowSpaceWarningThresholdGigs == 40)
        #expect(m.lowSpaceErrorThresholdGigs == 10)
        #expect(!m.showLowSpaceWarning)
        p.lowSpaceWarningThresholdGigs = 60
        p.lowSpaceErrorThresholdGigs = 55
        vm.preferences = p
        #expect(m.showLowSpaceWarning)
        #expect(m.showLowSpaceError)
    }

    @Test @MainActor func sortedIfChangedNilWhenAlreadySorted() {
        let big = model([sample(free: 1, used: 1)])
        let small = model([sample(free: 1, used: 1)])
        big.lastSize = SizeInfo(importantCapacity: 0, opportunisticCapacity: 0, totalCapacity: 2000 * Self.g, timestamp: 0)
        #expect(ViewModel.sortedIfChanged([big, small]) == nil)
        let r = ViewModel.sortedIfChanged([small, big])
        #expect(r?.map(\.id) == [big.id, small.id])
    }

    // MARK: change rate

    /// free space in bytes at a time; only the rate looks at it
    func bytes(free: Int, t: TimeInterval) -> SizeInfo {
        SizeInfo(importantCapacity: free, opportunisticCapacity: free,
                 totalCapacity: 1000 * Self.g, timestamp: t)
    }

    /// the default poll interval of a local volume
    static let poll: TimeInterval = 4

    @Test func risingRateIsUp() {
        // 8 MB more free over 4 s: 2 MB/s up
        let r = VolumeViewModel.currentChangeRate([bytes(free: 1_000_000_000, t: 0),
                                                   bytes(free: 1_008_000_000, t: 4)],
                                                  pollInterval: Self.poll)
        #expect(r?.direction == .up)
        #expect(r?.bytesPerSecond == 2_000_000)
        #expect(r?.numberAndUnit.number == "2")
        #expect(r?.numberAndUnit.unit == "MB/s")
    }

    @Test func fallingRateHasSameMagnitudeIsDown() {
        // the mirror of risingRateIsUp: same magnitude, down
        let r = VolumeViewModel.currentChangeRate([bytes(free: 1_008_000_000, t: 0),
                                                   bytes(free: 1_000_000_000, t: 4)],
                                                  pollInterval: Self.poll)
        #expect(r?.direction == .down)
        #expect(r?.bytesPerSecond == 2_000_000)
    }

    @Test func steadySamplesGiveNoRate() {
        let samples = (0..<5).map { bytes(free: 1_000_000_000, t: TimeInterval($0 * 4)) }
        #expect(VolumeViewModel.currentChangeRate(samples, pollInterval: Self.poll) == nil)
    }

    @Test func twoBackSmoothingWhenContiguous() {
        // +4 MB then +12 MB in 4 s steps.  The newest pair alone would read
        // 3 MB/s; the two-samples-back window reads 16 MB over 8 s: 2 MB/s.
        let r = VolumeViewModel.currentChangeRate([bytes(free: 1_000_000_000, t: 0),
                                                   bytes(free: 1_004_000_000, t: 4),
                                                   bytes(free: 1_016_000_000, t: 8)],
                                                  pollInterval: Self.poll)
        #expect(r?.bytesPerSecond == 2_000_000)
        #expect(r?.direction == .up)
    }

    @Test func samplesAWayApartGiveNoRate() {
        // the ticket's repro: 500 GB then 400 GB free, a day apart.  The old
        // code ignored the time between them and showed "1 mb/s".
        let day: TimeInterval = 86400
        #expect(VolumeViewModel.currentChangeRate([bytes(free: 500 * 1_000_000_000, t: 0),
                                                   bytes(free: 400 * 1_000_000_000, t: day)],
                                                  pollInterval: Self.poll) == nil)
    }

    @Test func rateStopsAcrossRestartGap() {
        // history from before the app was closed, then the first samples of a
        // new run: no rate until the new samples are contiguous with each other
        let day: TimeInterval = 86400
        let restart = [bytes(free: 500_000_000_000, t: 0),
                       bytes(free: 500_000_000_000, t: 4),
                       bytes(free: 400_000_000_000, t: day + 4)]
        #expect(VolumeViewModel.currentChangeRate(restart, pollInterval: Self.poll) == nil)
        // one contiguous sample after the gap: a rate again
        let r = VolumeViewModel.currentChangeRate(restart + [bytes(free: 401_000_000_000,
                                                                   t: day + 8)],
                                                  pollInterval: Self.poll)
        #expect(r?.direction == .up)
        #expect(r?.bytesPerSecond == 250_000_000)
    }

    @Test func equalTimestampsGiveNoRate() {
        // no division by zero
        #expect(VolumeViewModel.currentChangeRate([bytes(free: 1_000_000_000, t: 5),
                                                   bytes(free: 1_100_000_000, t: 5)],
                                                  pollInterval: Self.poll) == nil)
    }

    @Test func fewerThanTwoSamplesGiveNoRate() {
        #expect(VolumeViewModel.currentChangeRate([], pollInterval: Self.poll) == nil)
        #expect(VolumeViewModel.currentChangeRate([bytes(free: 1_000_000_000, t: 0)],
                                                  pollInterval: Self.poll) == nil)
    }

    @Test func thresholdHidesSlowRates() {
        // about 1 MB/s, strict: just below and exactly at it are hidden
        let base: TimeInterval = 0
        for extra in [999_999, 1_000_000] {
            #expect(VolumeViewModel.currentChangeRate([bytes(free: 1_000_000_000, t: base),
                                                       bytes(free: 1_000_000_000 + extra,
                                                              t: base + 1)],
                                                      pollInterval: Self.poll) == nil)
        }
        let r = VolumeViewModel.currentChangeRate([bytes(free: 1_000_000_000, t: base),
                                                   bytes(free: 1_001_000_001, t: base + 1)],
                                                  pollInterval: Self.poll)
        #expect(r != nil)
    }

    @Test func rateSwitchesToGBAtThousandMBPerSecond() {
        let mega = VolumeViewModel.currentChangeRate([bytes(free: 0, t: 0),
                                                      bytes(free: 999_000_000, t: 1)],
                                                     pollInterval: Self.poll)
        let giga = VolumeViewModel.currentChangeRate([bytes(free: 0, t: 0),
                                                      bytes(free: 1_000_000_000, t: 1)],
                                                     pollInterval: Self.poll)
        #expect(mega?.numberAndUnit.number == "999")
        #expect(mega?.numberAndUnit.unit == "MB/s")
        #expect(giga?.numberAndUnit.number == "1.0")
        #expect(giga?.numberAndUnit.unit == "GB/s")
    }

    @Test func slowerPollCadenceStillGivesARate() {
        // history recorded every 30 s while the interval says 4 s: the spacing
        // is within 3 times the previous one, so it is not a gap
        let samples = (0..<10).map { bytes(free: 1_000_000_000 + $0 * 60_000_000,
                                           t: TimeInterval($0 * 30)) }
        let r = VolumeViewModel.currentChangeRate(samples, pollInterval: Self.poll)
        // two samples back: 120 MB over 60 s
        #expect(r?.bytesPerSecond == 2_000_000)
    }

    @Test @MainActor func changeRateOnTheModel() {
        let m = model([bytes(free: 1_000_000_000, t: 0),
                       bytes(free: 1_008_000_000, t: 4)])
        #expect(m.changeRate?.direction == .up)
        #expect(m.changeRate?.numberAndUnit.unit == "MB/s")
        // nothing recent: no rate, and the legend shows nothing
        #expect(model().changeRate == nil)
    }

    @Test func isBelowWithoutSizeIsFalse() {
        #expect(!model().isBelow(gigs: 1000))
    }

    @Test func isBelowThreshold() {
        let m = model([sample(free: 50, used: 100)])
        #expect(m.isBelow(gigs: 51))
        #expect(!m.isBelow(gigs: 50))   // strictly below
        #expect(!m.isBelow(gigs: 10))
    }

    @Test func warningAndErrorFlags() {
        // defaults: warning 100G, error 20G
        #expect(model([sample(free: 500, used: 0)]).showLowSpaceWarning == false)
        let warn = model([sample(free: 60, used: 0)])
        #expect(warn.showLowSpaceWarning)
        #expect(!warn.showLowSpaceError)
        let err = model([sample(free: 5, used: 0)])
        #expect(err.showLowSpaceWarning)
        #expect(err.showLowSpaceError)
    }

    @Test func emptySizesGiveZeroGigs() {
        let m = model()
        for (f, u) in [(true, true), (true, false), (false, true), (false, false)] {
            #expect(m.maxGigs(showFree: f, showUsed: u) == 0)
            #expect(m.minGigs(showFree: f, showUsed: u) == 0)
        }
    }

    @Test func maxGigsForEachCombination() {
        let m = model([sample(free: 300, used: 600, t: 100),
                       sample(free: 100, used: 800, t: 200),
                       sample(free: 200, used: 700, t: 300),
                       sample(free: 200, used: 700, t: 400)])
        #expect(m.maxFreeGigs == 300)
        #expect(m.maxUsedGigs == 800)
        #expect(m.maxGigs(showFree: true, showUsed: false) == 300)
        #expect(m.maxGigs(showFree: false, showUsed: true) == 800)
        #expect(m.maxGigs(showFree: true, showUsed: true) == 800)
        #expect(m.maxGigs(showFree: false, showUsed: false) == 0)
    }

    @Test func minGigsForEachCombination() {
        let m = model([sample(free: 300, used: 600, t: 100),
                       sample(free: 100, used: 800, t: 200),
                       sample(free: 200, used: 700, t: 300),
                       sample(free: 200, used: 700, t: 400)])
        #expect(m.minFreeGigs == 100)
        #expect(m.minUsedGigs == 600)
        // results over 50 get 20 subtracted for chart padding
        #expect(m.minGigs(showFree: true, showUsed: false) == 80)
        #expect(m.minGigs(showFree: false, showUsed: true) == 580)
        #expect(m.minGigs(showFree: true, showUsed: true) == 80)
        #expect(m.minGigs(showFree: false, showUsed: false) == 0)
    }

    @Test func minGigsSmallValuesNotPadded() {
        let m = model([sample(free: 30, used: 40, t: 100), sample(free: 50, used: 45, t: 200),
                       sample(free: 50, used: 45, t: 300)])
        #expect(m.minGigs(showFree: true, showUsed: false) == 30)
        #expect(m.minGigs(showFree: true, showUsed: true) == 30)
        #expect(m.minGigs(showFree: false, showUsed: true) == 40)
    }

    @Test func amountFullAndEmpty() throws {
        #expect(model().amountFull == nil)
        #expect(model().amountEmpty == nil)
        let m = model([sample(free: 250, used: 750)])
        #expect(try #require(m.amountFull) == 0.75)
        #expect(try #require(m.amountEmpty) == 0.25)
    }

    // MARK: chart caches

    /// bucket width for the default 60 minute window and the cap
    static let width = 3600.0 / Double(VolumeViewModel.chartPointCap)

    @Test func chartSizesCapsAndKeepsFirst() {
        let samples = (0..<900).map { sample(free: 100 + $0 % 50, used: 500, t: TimeInterval($0 * 4)) }
        let m = model(samples)
        #expect(m.chartSizes.count <= VolumeViewModel.chartPointCap)
        #expect(m.chartSizes.first?.size == samples.first)
        #expect(m.sizes.count == 900)
    }

    @Test func sampleInsideOpenBucketLeavesChartSizesAlone() {
        let w = Self.width
        let samples = (0..<20).map { sample(free: 100, used: 500, t: TimeInterval($0 * 4)) }
        let m = model(samples)
        let before = m.chartSizes
        // same bucket as the last sample: floor(t / w) unchanged
        let last = samples.last!.timestamp
        let t = last + 1
        #expect(floor(t / w) == floor(last / w))
        var h = m.history
        h.appending(sample(free: 90, used: 510, t: t), pollInterval: 4)
        m.history = h
        #expect(m.chartSizes == before)
    }

    @Test func sampleCompletingABucketAddsOnePoint() {
        let w = Self.width
        let samples = (0..<20).map { sample(free: 100, used: 500, t: TimeInterval($0 * 4)) }
        let m = model(samples)
        let before = m.chartSizes.count
        // first sample of the next bucket completes the previous one
        let t = (floor(samples.last!.timestamp / w) + 1) * w
        var h = m.history
        h.appending(sample(free: 90, used: 510, t: t), pollInterval: 4)
        m.history = h
        #expect(m.chartSizes.count == before + 1)
    }

    @Test func gapLongerThanThreePollsSplitsSegments() {
        let near = (0..<10).map { sample(free: 100, used: 500, t: TimeInterval($0 * 4)) }
        // 100 s gap, then more samples spanning several buckets
        let far = (0..<40).map { sample(free: 100, used: 500, t: 200 + TimeInterval($0 * 4)) }
        let m = model(near + far)
        #expect(Set(m.chartSizes.map(\.segment)) == [0, 1])
        // within 3 intervals: still one segment
        let ok = model((0..<40).map { sample(free: 1, used: 1, t: TimeInterval($0 * 12)) })
        #expect(Set(ok.chartSizes.map(\.segment)) == [0])
    }

    @Test func localVolumeFollowsLocalPollInterval() {
        // "Check Every" of 30 s must reach local volumes, or every sample at
        // that cadence counts as a gap and the lines vanish
        var prefs = Preferences()
        prefs.localPollIntervalSeconds = 30
        let samples = (0..<100).map { sample(free: 100, used: 500, t: TimeInterval($0 * 30)) }
        let m = model(samples, prefs: prefs)
        #expect(Set(m.chartSizes.map(\.segment)) == [0])
    }

    @Test @MainActor func changingLocalIntervalReachesExistingVolumes() {
        let vm = ViewModel(demo: true)
        let local = model([sample(free: 100, used: 500)])
        let nv = NetworkVolume(username: "u", remoteHost: "host", remotePath: "/share",
                               localMount: "/Volumes/n", type: "smbfs")
        let network = VolumeViewModel(volume: nv, color: .purple, preferences: vm.preferences)
        vm.localVolumes = [local]
        vm.networkVolumes = [network]
        var p = vm.preferences
        p.localPollIntervalSeconds = 45
        vm.preferences = p
        #expect(local.pollIntervalSeconds == 45)
        // network volumes keep the network interval (default 30 s)
        #expect(network.pollIntervalSeconds == 30)
    }

    @Test func cadenceChangeDoesNotBreakUpHistory() {
        // history recorded at 30 s, then the interval drops to 4 s: the
        // change of cadence is not a gap
        var samples: [SizeInfo] = []
        var t: TimeInterval = 0
        for _ in 0..<20 { samples.append(sample(free: 100, used: 500, t: t)); t += 30 }
        for _ in 0..<20 { samples.append(sample(free: 100, used: 500, t: t)); t += 4 }
        let m = model(samples)   // default poll interval: 4 s
        #expect(Set(m.chartSizes.map(\.segment)).count <= 2)
    }

    @Test func hourLongGapStillSplitsSegments() {
        let near = (0..<10).map { sample(free: 100, used: 500, t: TimeInterval($0 * 4)) }
        let far = (0..<10).map { sample(free: 100, used: 500, t: 3600 + TimeInterval($0 * 4)) }
        let m = model(near + far)
        #expect(Set(m.chartSizes.map(\.segment)) == [0, 1])
    }

    @Test @MainActor func toolbarTextFollowsTheRange() {
        let vm = ViewModel(demo: true)
        #expect(vm.toolbarDurationText == "The last hour of free space")
        vm.preferences.historyRange = .hours24
        #expect(vm.toolbarDurationText == "The last 24 hours of free space")
        vm.preferences.historyRange = .days7
        #expect(vm.toolbarDurationText == "The last 7 days of free space")
        vm.preferences.historyRange = .days30
        #expect(vm.toolbarDurationText == "The last 30 days of free space")
    }

    /// Every range gives at most `chartPointCap` points per line, from a
    /// month of samples at the default 4 s cadence.
    @Test func everyRangeGivesAtMostCapPointsPerLine() {
        let m = model()
        var h = VolumeHistory()
        var t: TimeInterval = 0
        let end: TimeInterval = 30 * 86_400
        while t < end {
            h.appending(sample(free: 100 + Int(t) % 50, used: 500, t: t), pollInterval: 4)
            t += 4
        }
        m.history = h
        for range in HistoryRange.allCases {
            m.rangeSeconds = range.seconds
            #expect(m.chartSizes.count <= VolumeViewModel.chartPointCap,
                    "\(range.rawValue) range gave \(m.chartSizes.count) points")
        }
    }

    /// The chart follows the reading taken last, not the store's present
    /// (decision 4539, round 3 F).  A two-hour hole leaves the store holding
    /// the new time for an hour, and its present does not move meanwhile: the
    /// chart stood still for all of it and jumped to the present after an
    /// hour.  The last point of the 1-hour chart is less than a minute old at
    /// every moment after the hole, the hole is a gap in the ranges that span
    /// it, and a history that has been encoded and decoded draws the same.
    @Test func chartFollowsTheLastReadingAfterAHole() throws {
        var h = VolumeHistory()
        var t: TimeInterval = 1_000_000
        let before = t
        while t < before + 3_600 {
            h.appending(sample(free: 100, used: 500, t: t), pollInterval: 4)
            t += 4
        }
        let hole = t + 7_200            // the Mac asleep for two hours
        for minute in [1, 30, 55, 65] {
            let at = hole + TimeInterval(minute * 60)
            var a = hole
            while a < at {
                h.appending(sample(free: 100, used: 500, t: a), pollInterval: 4)
                a += 4
            }
            // the 1-hour chart: its last point is the reading just taken
            let hourChart = model()
            hourChart.history = h
            let last = try #require(hourChart.chartSizes.last)
            #expect(at - 4 - last.size.timestamp < 60, "minute \(minute)")
            // and the hole is a gap wherever the range spans it
            let wideChart = model()
            wideChart.rangeSeconds = 86_400
            wideChart.history = h
            // the hole is a gap wherever the range spans it and enough of the
            // session after it has been read to complete a display bucket
            // (the still-open one is not plotted, task 856)
            if minute >= 30 {
                #expect(Set(wideChart.chartSizes.map(\.segment)).count >= 2,
                        "minute \(minute)")
            }
        }
        // the same after encoding and decoding the history
        let decoded = try JSONDecoder().decode(VolumeHistory.self,
                                              from: JSONEncoder().encode(h))
        #expect(decoded.lastReadingTime == h.lastReadingTime)
        let direct = model()
        direct.history = h
        let roundTripped = model()
        roundTripped.history = decoded
        #expect(roundTripped.chartSizes.last?.size.timestamp
                == direct.chartSizes.last?.size.timestamp)
        #expect(roundTripped.chartSizes == direct.chartSizes)
    }

    @Test func cachedMinMaxMatchFullScan() {
        let samples = [sample(free: 300, used: 700, t: 100),
                       sample(free: 100, used: 900, t: 200),
                       sample(free: 500, used: 500, t: 300),
                       sample(free: 500, used: 500, t: 400)]
        let m = model(samples)
        #expect(m.minFreeGigs == 100)
        #expect(m.maxFreeGigs == 500)
        #expect(m.minUsedGigs == 500)
        #expect(m.maxUsedGigs == 900)
    }

    @Test func cachedMinMaxForEmptySizes() {
        let m = model([])
        #expect(m.minFreeGigs == 0)
        #expect(m.minUsedGigs == 0)
        #expect(m.maxFreeGigs == 0)
        #expect(m.maxUsedGigs == 0)
    }

    @Test func sizeInfoIdIsTimestamp() throws {
        let a = sample(free: 1, used: 1, t: 5)
        let b = sample(free: 1, used: 1, t: 6)
        #expect(a.id == 5)
        #expect(a.id != b.id)
        let data = try JSONEncoder().encode(a)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("\"id\""))
        #expect(try JSONDecoder().decode(SizeInfo.self, from: data) == a)
    }
}
