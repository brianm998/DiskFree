import Testing
import Foundation
@testable import DiskFree

/// The tiered history store (decision 4528): pure, clock-seam tests.  No
/// real waiting and no real Documents folder anywhere.
struct VolumeHistoryTests {
    static let g = SizeInfo.oneGiga

    func s(_ free: Int, _ t: TimeInterval) -> SizeInfo {
        SizeInfo(importantCapacity: free * Self.g, opportunisticCapacity: free * Self.g,
                 totalCapacity: 1000 * Self.g, timestamp: t)
    }

    // MARK: the bound

    /// 30 days of 4 s samples through the clock seam: the stored entry count
    /// per volume stays under the stated bound (decision 4528): raw 900 + 225
    /// trim slack, 1381 one-minute, 865 ten-minute and 553 one-hour buckets
    /// at most, so under 4,000 whatever the history grows to.
    @Test func storedCountStaysBoundedOver30Days() {
        var h = VolumeHistory()
        var t: TimeInterval = 0
        while t < 30 * 86_400 {
            h.appending(s(500, t), pollInterval: 4)
            t += 4
        }
        let expectedNewest: TimeInterval = 30 * 86_400 - 4
        #expect(h.newest == expectedNewest)
        #expect(h.raw.count <= VolumeHistory.rawCap + VolumeHistory.rawTrimSlack)
        #expect(h.bucketsMinute.count <= 1_381)
        #expect(h.bucketsTenMinute.count <= 865)
        #expect(h.bucketsHour.count <= 553)
        #expect(h.storedCount < 4_000)
    }

    // MARK: the dip

    /// A brief dip 20 days ago is still visible in the 30-day range: the
    /// one-hour bucket covering it carries the dip as its minimum, and the
    /// chart points for the range plot it.
    @Test func dipTwentyDaysAgoVisibleInThirtyDayRange() {
        let dipAt: TimeInterval = 10 * 86_400 // 20 days before "now"
        let now: TimeInterval = 30 * 86_400
        var h = VolumeHistory()
        var t: TimeInterval = 0
        while t < now {
            // a one-minute dip right at dipAt, 60 s cadence otherwise
            let free = (t >= dipAt && t < dipAt + 60) ? 10 : 500
            h.appending(s(free, t), pollInterval: 60)
            t += 60
        }
        // the bucket covering the dip carries it as its minimum
        let bucket = h.bucketsHour.first { $0.start <= dipAt && dipAt < $0.start + $0.width }
        #expect(bucket?.minFree == 10 * Self.g)
        #expect(bucket?.minFreeAt == dipAt)
        #expect(bucket?.lastFree == 500 * Self.g) // the dip recovered
        // ... and the 30-day chart points show it
        let entries = h.chartEntries(range: VolumeHistory.retention, now: now, pollInterval: 60)
        #expect(entries.contains { $0.size.importantCapacity == 10 * Self.g })
        let points = VolumeViewModel.chartPoints(entries, range: VolumeHistory.retention,
                                                 pollInterval: 60, cap: VolumeViewModel.chartPointCap)
        #expect(points.contains { $0.gigsFree == 10 })
        #expect(points.count <= VolumeViewModel.chartPointCap)
    }

    // MARK: bucket boundaries and rolls

    @Test func bucketBoundariesAndRolls() {
        var h = VolumeHistory()
        h.appending(s(500, 100_000), pollInterval: 4)            // the newest sample
        h.appending(s(400, 92_800), pollInterval: 4)             // age 2 h: a 1-minute bucket
        #expect(h.bucketsMinute.count == 1)
        #expect(h.bucketsMinute[0].start == 92_760)
        #expect(h.bucketsMinute[0].minFree == 400 * Self.g)
        // another sample in the same cell absorbs into it
        h.appending(s(300, 92_801), pollInterval: 4)
        #expect(h.bucketsMinute.count == 1)
        #expect(h.bucketsMinute[0].count == 2)
        #expect(h.bucketsMinute[0].minFree == 300 * Self.g)
        // the next cell opens a new bucket, completing the first
        h.appending(s(500, 92_820), pollInterval: 4)
        #expect(h.bucketsMinute.count == 2)
        #expect(h.bucketsMinute[1].start == 92_820)
        // a sample aged past 24 hours goes straight to the 10-minute tier
        h.appending(s(450, 100_000 - 25 * 3_600), pollInterval: 4)
        #expect(h.bucketsTenMinute.count == 1)
        // moving the newest past 24 hours rolls the 1-minute buckets into it
        let cellStart = h.bucketsMinute[0].start
        h.appending(s(500, cellStart + VolumeHistory.minuteEnd + 3_600), pollInterval: 4)
        // the 1-minute buckets are gone, rolled into the 10-minute tier.  The
        // tier itself is no longer empty: the raw sample from 23 hours ago has
        // aged out of the raw window by now, so it summarises into the
        // 1-minute tier instead of staying full resolution (raw rolls by age
        // at any poll interval, decision 4528)
        let left = h.bucketsMinute.map(\.start)
        #expect(!left.contains(cellStart))
        #expect(!left.contains(92_820))
        let rolled = h.bucketsTenMinute.first { $0.start == 92_400 }
        #expect(rolled != nil)
        #expect(rolled?.count == 3)             // the two 1-minute buckets merged
        #expect(rolled?.minFree == 300 * Self.g)
    }

    // MARK: gaps

    /// A gap inside a bucket (two samples more than three poll intervals
    /// apart) flags the bucket, and the chart breaks its line there.
    @Test func gapInsideABucketFlagsItAndSplitsTheLine() {
        var h = VolumeHistory()
        // raw samples across several display buckets of the 1-hour range
        for t in stride(from: TimeInterval(99_900), through: 100_000, by: 4) {
            h.appending(s(500, t), pollInterval: 4)
        }
        // a 1-minute bucket with a gap inside it (30 s between two samples)
        h.appending(s(500, 96_360), pollInterval: 4)             // age 1 h: the 1-minute bucket
        h.appending(s(500, 96_364), pollInterval: 4)             // 4 s later
        h.appending(s(500, 96_394), pollInterval: 4)             // 30 s later: inside the gap rule
        #expect(h.bucketsMinute.count == 1)
        #expect(h.bucketsMinute[0].hasGap)
        let entries = h.chartEntries(range: 3_600, now: 100_000, pollInterval: 4)
        #expect(entries.first?.hasGap == true)
        let points = VolumeViewModel.chartPoints(entries, range: 3_600, pollInterval: 4,
                                                 cap: VolumeViewModel.chartPointCap)
        #expect(Set(points.map(\.segment)) == [0, 1])
    }

    /// A whole missing bucket (the app was not running) leaves a span wider
    /// than 1.5 bucket widths, and the chart breaks its line across it.
    @Test func missingBucketSplitsTheLine() {
        // a day of 4 s samples aged into the 1-minute tier, with one whole
        // cell missing (the app off for a minute)
        let missing: TimeInterval = 250_020
        var samples: [SizeInfo] = []
        var t: TimeInterval = 213_604
        while t < 296_400 {
            let inMissingCell = t >= missing && t < missing + 60
            if !inMissingCell { samples.append(s(500, t)) }
            t += 4
        }
        let h = VolumeHistory.seeded(with: samples, pollInterval: 4)
        let newest = h.newest ?? 0
        // the missing cell leaves no bucket behind
        #expect(!h.bucketsMinute.contains { $0.start == missing })
        #expect(h.bucketsMinute.contains { $0.start == missing - 60 })
        #expect(h.bucketsMinute.contains { $0.start == missing + 60 })
        let entries = h.chartEntries(range: 86_400, now: newest, pollInterval: 4)
        let points = VolumeViewModel.chartPoints(entries, range: 86_400, pollInterval: 4,
                                                 cap: VolumeViewModel.chartPointCap)
        #expect(points.count <= VolumeViewModel.chartPointCap)
        // the missing minute is a gap, not a line drawn across it
        #expect(Set(points.map(\.segment)) == [0, 1])
    }

    // MARK: a clock that moves backwards

    @Test func clockMovingBackwardsUpdatesByTimestamp() {
        var h = VolumeHistory()
        h.appending(s(500, 100_000), pollInterval: 4)            // the newest sample
        h.appending(s(400, 92_761), pollInterval: 4)             // age 2 h: a 1-minute bucket
        #expect(h.newest == 100_000)
        // a sample inside the existing bucket, older than its last one
        h.appending(s(300, 92_760), pollInterval: 4)
        #expect(h.newest == 100_000)            // the clock did not move back
        let b = h.bucketsMinute[0]
        #expect(b.count == 2)
        #expect(b.minFree == 300 * Self.g)
        #expect(b.minFreeAt == 92_760)
        #expect(b.lastAt == 92_761)             // the last stays the newest in the bucket
        #expect(b.lastFree == 400 * Self.g)
        // a sample older than everything stored is dropped
        h.appending(s(100, 100_000 - 3_000_000), pollInterval: 4)
        #expect(h.storedCount == 2)             // the raw sample plus the bucket
        #expect(h.newest == 100_000)
    }

    // MARK: work per poll

    /// The work one poll does does not depend on how much history exists:
    /// identical poll sequences on a 1-hour store and a 30-day store cost the
    /// same bounded work, counted in bucket visits rather than timed.
    @Test func workPerPollStaysBoundedWithThirtyDaysOfHistory() {
        var a = VolumeHistory()
        var t: TimeInterval = 0
        while t < 3_600 {
            a.appending(s(500, t), pollInterval: 4)
            t += 4
        }
        var b = VolumeHistory()
        t = 0
        while t < 30 * 86_400 {
            b.appending(s(500, t), pollInterval: 4)
            t += 4
        }
        // settle the raw tier of the 30-day store to its trimmed size, so the
        // measured window contains no raw-trim burst in either store
        while b.raw.count > 901 {
            b.appending(s(500, (b.newest ?? 0) + 4), pollInterval: 4)
        }
        // the same 15-poll sequence on top of each store
        var da = 0, db = 0
        for _ in 0..<15 {
            let beforeA = a.workCount
            a.appending(s(500, (a.newest ?? 0) + 4), pollInterval: 4)
            da += a.workCount - beforeA
            let beforeB = b.workCount
            b.appending(s(500, (b.newest ?? 0) + 4), pollInterval: 4)
            db += b.workCount - beforeB
        }
        // both bounded per poll ...
        #expect(da <= 15 * 8)
        #expect(db <= 15 * 8)
        // ... and the 30-day store does at most a small constant more than the
        // 1-hour one: tier maintenance happens at most once per tier per poll
        // window and does not grow with the length of the history (a store
        // that scanned its 3,700 entries per poll would cost thousands here)
        #expect(db <= da + 12)
    }

    // MARK: unplugged and reconnected

    /// A volume unplugged for a week keeps its history and reconnects with a
    /// gap, not a line drawn across the week off.
    @Test func unpluggedForAWeekAndReconnected() {
        var h = VolumeHistory()
        func add(_ from: TimeInterval, _ to: TimeInterval) {
            var t = from
            while t < to {
                h.appending(s(500, t), pollInterval: 60)
                t += 60
            }
        }
        add(0, 7 * 86_400)                // a week of samples
        add(14 * 86_400, 15 * 86_400)     // unplugged for a week, reconnected
        // the first week survived, as buckets
        #expect(!h.bucketsHour.isEmpty || !h.bucketsTenMinute.isEmpty)
        let entries = h.chartEntries(range: VolumeHistory.retention, now: h.newest!, pollInterval: 60)
        #expect(entries.contains { $0.size.timestamp < 86_400 })       // the first week
        #expect(entries.contains { $0.size.timestamp > 14 * 86_400 })  // the second week
        let points = VolumeViewModel.chartPoints(entries, range: VolumeHistory.retention,
                                                 pollInterval: 60, cap: VolumeViewModel.chartPointCap)
        // the week off is a gap, not a line drawn across it
        #expect(Set(points.map(\.segment)).count >= 2)
    }

    // MARK: merging and coding

    @Test func mergedCombinesStores() {
        let a = VolumeHistory.seeded(with: [s(500, 1_000), s(500, 1_004)], pollInterval: 4)
        let b = VolumeHistory.seeded(with: [s(400, 1_002), s(400, 1_006)], pollInterval: 4)
        let m = VolumeHistory.merged(a, b)
        #expect(m.raw.count == 4)
        #expect(m.raw.map(\.timestamp) == [1_000, 1_002, 1_004, 1_006])
        #expect(m.newest == 1_006)
    }

    @Test func codableRoundTripKeepsTiersAndDropsCounters() throws {
        var h = VolumeHistory()
        for t in stride(from: TimeInterval(0), to: 7_200, by: 4) {
            h.appending(s(500, t), pollInterval: 4)
        }
        let data = try JSONEncoder().encode(h)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("workCount"))
        #expect(!json.contains("completedBuckets"))
        let q = try JSONDecoder().decode(VolumeHistory.self, from: data)
        #expect(q.storedCount == h.storedCount)
        #expect(q.newest == h.newest)
        #expect(q.raw == h.raw)
    }
}