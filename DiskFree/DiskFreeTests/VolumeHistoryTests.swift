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

    /// How many readings the store represents: the raw samples plus the
    /// counts the buckets carry.  `storedCount` counts bucket *cells*, so it
    /// goes down when samples roll into cells that are already there; this
    /// is the count that says whether a reading was kept.
    static func represented(_ h: VolumeHistory) -> Int {
        h.raw.count
            + h.bucketsMinute.reduce(0) { $0 + $1.count }
            + h.bucketsTenMinute.reduce(0) { $0 + $1.count }
            + h.bucketsHour.reduce(0) { $0 + $1.count }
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
        h.appending(s(400, 92_800), pollInterval: 4, live: false)  // age 2 h: a 1-minute bucket
        #expect(h.bucketsMinute.count == 1)
        #expect(h.bucketsMinute[0].start == 92_760)
        #expect(h.bucketsMinute[0].minFree == 400 * Self.g)
        // another sample in the same cell absorbs into it
        h.appending(s(300, 92_801), pollInterval: 4, live: false)
        #expect(h.bucketsMinute.count == 1)
        #expect(h.bucketsMinute[0].count == 2)
        #expect(h.bucketsMinute[0].minFree == 300 * Self.g)
        // the next cell opens a new bucket, completing the first
        h.appending(s(500, 92_820), pollInterval: 4, live: false)
        #expect(h.bucketsMinute.count == 2)
        #expect(h.bucketsMinute[1].start == 92_820)
        // a migration sample aged past 24 hours is summarised into the
        // 10-minute tier by its age, on the path `seeded` runs (a live
        // reading that far behind the present is a clock that was set back,
        // and is held in the raw tier until readings agree at the new time,
        // decision 4539)
        let migrated = VolumeHistory.seeded(with: (0...1_666).map { s(450, Double($0) * 60) },
                                            pollInterval: 60)
        #expect(!migrated.bucketsTenMinute.isEmpty)
        #expect(migrated.bucketsTenMinute.allSatisfy { $0.minFree == 450 * Self.g })
        // moving the newest past 24 hours rolls the 1-minute buckets into it.
        // The step is 23 hours, so the store holds it back until readings
        // agree at the new time for an hour (decision 4539): the second
        // reading here is that confirming one.
        let cellStart = h.bucketsMinute[0].start
        h.appending(s(500, cellStart + VolumeHistory.minuteEnd + 3_600), pollInterval: 4)
        h.appending(s(500, cellStart + VolumeHistory.minuteEnd + 2 * 3_600), pollInterval: 4)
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
        h.appending(s(500, 96_360), pollInterval: 4, live: false)  // age 1 h: the 1-minute bucket
        h.appending(s(500, 96_364), pollInterval: 4, live: false)  // 4 s later
        h.appending(s(500, 96_394), pollInterval: 4, live: false)  // 30 s later: inside the gap rule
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
        h.appending(s(400, 92_761), pollInterval: 4, live: false)  // age 2 h: a 1-minute bucket
        #expect(h.newest == 100_000)
        // a sample inside the existing bucket, older than its last one
        h.appending(s(300, 92_760), pollInterval: 4, live: false)
        #expect(h.newest == 100_000)            // the clock did not move back
        let b = h.bucketsMinute[0]
        #expect(b.count == 2)
        #expect(b.minFree == 300 * Self.g)
        #expect(b.minFreeAt == 92_760)
        #expect(b.lastAt == 92_761)             // the last stays the newest in the bucket
        #expect(b.lastFree == 400 * Self.g)
        // a reading far behind the present is a clock that was set back: it
        // is kept and shown, the present does not move on it, and once the
        // clock comes back the reading is removed, as if it had not been
        // there (decision 4539)
        h.appending(s(100, 100_000 - 3_000_000), pollInterval: 4)
        #expect(h.raw.last?.importantCapacity == 100 * Self.g)
        #expect(h.newest == 100_000)
        #expect(h.storedCount == 3)             // the raw sample, the bucket and the held reading
        h.appending(s(101, 100_004), pollInterval: 4)
        #expect(h.newest == 100_004)
        #expect(h.raw.map(\.timestamp) == [100_000, 100_004])
        #expect(h.storedCount == 3)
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

    // MARK: the poll interval the loop really runs at

    /// Every bucket is measured against the poll interval the loop really runs
    /// at.  A share polled every 30 seconds used to be measured against the
    /// four-second default, so every 1-minute bucket was marked and the long
    /// charts fell apart into points that are not drawn.
    @Test func samplesAtTheRealIntervalMarkNoBucket() {
        for (interval, span) in [(TimeInterval(30), TimeInterval(3 * 3600)),
                             (TimeInterval(60), TimeInterval(3 * 3600))] {
            var h = VolumeHistory()
            var t: TimeInterval = 0
            while t < span {
                h.appending(s(500, t), pollInterval: interval)
                t += interval
            }
            #expect(h.bucketsMinute.allSatisfy { !$0.hasGap }, "interval \(interval)")
            #expect(h.bucketsTenMinute.allSatisfy { !$0.hasGap }, "interval \(interval)")
            #expect(h.gapCount == 0, "interval \(interval)")
        }
    }

    /// Shortening the poll interval does not mark the samples the old, longer
    /// spacing still describes (decision 4512's rule for raw samples), and a
    /// real gap at the new interval still marks.
    @Test func shorteningTheIntervalDoesNotMarkTheOldSpacing() {
        // a share polled every 30 s, aged into the 10-minute tier
        var h = VolumeHistory()
        var t: TimeInterval = 100_000
        let end = t + 3600
        while t < end {
            h.appending(s(500, t), pollInterval: 30)
            t += 30
        }
        let marked = h.bucketsTenMinute.filter { $0.hasGap }.count
        // the interval is now 5 s: the next sample is 30 s after the last one
        // of its bucket, the spacing the old cadence left
        h.appending(s(500, t), pollInterval: 5)
        #expect(h.bucketsTenMinute.filter { $0.hasGap }.count == marked)
        // a real gap at the new interval still marks: a store of 5 s samples
        // with a ten-minute hole, summarised at 5 s
        var gapped = VolumeHistory()
        var u: TimeInterval = 0
        // the hole is more than the raw window before the end, so the sample
        // after it is summarised into a bucket rather than kept full resolution
        let hole: TimeInterval = 1_800
        while u < 7_200 {
            if !(u >= hole && u < hole + 600) {
                gapped.appending(s(500, u), pollInterval: 5)
            }
            u += 5
        }
        #expect(gapped.bucketsMinute.contains { $0.hasGap })
        #expect(gapped.bucketsMinute.first { $0.hasGap }?.start == hole + 600)
    }

    // MARK: a clock that jumps

    /// A clock that jumps ahead keeps the reading it took — the value shown is
    /// the reading taken last, not the one with the highest timestamp — trims
    /// nothing on its own, and keeps the history from before the jump when the
    /// right time comes back.  A jump of 2 hours, 5 days and 10 years behaves
    /// the same.
    @Test func jumpAheadKeepsTheReadingAndTheHistory() {
        for jump in [TimeInterval(2 * 3600), TimeInterval(5 * 86_400), TimeInterval(10 * 365 * 86_400)] {
            var h = VolumeHistory()
            var t: TimeInterval = 1_000_000
            let start = t
            while t < start + 3 * 3600 {
                h.appending(s(500, t), pollInterval: 4)
                t += 4
            }
            let before = Self.represented(h)
            // the clock jumps ahead: the reading is still taken and shown
            h.appending(s(100, t + jump), pollInterval: 4)
            #expect(h.raw.last?.importantCapacity == 100 * Self.g, "jump \(jump)")
            #expect(Self.represented(h) >= before, "jump \(jump) trims nothing")
            // the clock is right again: the next reading is the one shown
            h.appending(s(120, t + 4), pollInterval: 4)
            #expect(h.raw.last?.importantCapacity == 120 * Self.g, "jump \(jump)")
            // the history is kept: the wrong-time reading is removed and the
            // corrected one takes its place, every reading before the jump
            // still represented
            #expect(Self.represented(h) >= before, "jump \(jump) keeps the history")
        }
    }

    /// A Mac that was off or asleep for days makes the same step forward and
    /// there the time is real: the next readings confirm it and the history
    /// ages, leaving the time off as a gap the chart shows.
    @Test func asleepForFiveDaysAgesTheHistoryAndShowsAGap() {
        var h = VolumeHistory()
        var t: TimeInterval = 0
        while t < 2 * 3600 {
            h.appending(s(500, t), pollInterval: 4)
            t += 4
        }
        let asleep = t
        h.appending(s(500, asleep + 5 * 86_400), pollInterval: 4)
        h.appending(s(500, asleep + 5 * 86_400 + 4), pollInterval: 4)
        // and the polling goes on: two hours of samples after the sleep
        var after = asleep + 5 * 86_400 + 8
        while after < asleep + 5 * 86_400 + 2 * 3600 {
            h.appending(s(500, after), pollInterval: 4)
            after += 4
        }
        #expect(h.newest! > asleep + 86_400)          // the time is confirmed
        let entries = h.chartEntries(range: HistoryRange.days7.seconds, now: h.newest!, pollInterval: 4)
        let points = VolumeViewModel.chartPoints(entries, range: HistoryRange.days7.seconds,
                                                 pollInterval: 4, cap: VolumeViewModel.chartPointCap)
        // the five days off are a gap, not a line drawn across them
        #expect(Set(points.map(\.segment)).count >= 2)
        // and the history from before the sleep is still there
        #expect(entries.contains { $0.size.timestamp < asleep })
    }

    /// A file whose `newest` a wrong clock left in the future recovers: the
    /// readings that follow are the present, and the entries after them go.
    @Test func futureNewestInAFileRecovers() throws {
        var h = VolumeHistory()
        for k in 0..<100 { h.appending(s(500, Double(k) * 4), pollInterval: 4) }
        let future = (h.newest ?? 0) + 10 * 365 * 86_400
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(h))
        var json = try #require(object as? [String: Any])
        json["newest"] = future
        var loaded = try JSONDecoder().decode(VolumeHistory.self,
                                              from: JSONSerialization.data(withJSONObject: json))
        #expect(loaded.newest == future)
        let real: TimeInterval = 500
        loaded.appending(s(300, real), pollInterval: 4)
        loaded.appending(s(310, real + 4), pollInterval: 4)
        // the readings are shown at once; two of them do not move the present
        #expect(loaded.raw.last?.timestamp == real + 4)
        #expect(loaded.newest == future)
        // an hour of the new time confirms it: the present takes it and the
        // entries later than it go, and the history from before is kept
        var r = real + 8
        while r < real + VolumeHistory.confirmWindow {
            loaded.appending(s(310, r), pollInterval: 4)
            r += 4
        }
        let confirmed = real + VolumeHistory.confirmWindow + 4
        loaded.appending(s(311, confirmed), pollInterval: 4)
        #expect(loaded.newest == confirmed)
        #expect(loaded.newest! < future)
        #expect(loaded.raw.last?.timestamp == confirmed)
        #expect(loaded.storedCount >= 100)
    }

    /// A clock that was set back takes the new time as the present and removes
    /// the entries later than it; a step of some seconds changes nothing.
    @Test func clockSetBackTakesTheNewTimeAsThePresent() {
        var h = VolumeHistory()
        var t: TimeInterval = 0
        while t < 3 * 3600 {
            h.appending(s(500, t), pollInterval: 4)
            t += 4
        }
        let count = h.storedCount
        let lastSample = t - 4
        // a time sync of some seconds changes nothing visible
        h.appending(s(480, lastSample - 5), pollInterval: 4)
        #expect(h.newest == lastSample)
        #expect(h.raw.last?.importantCapacity == 480 * Self.g)
        #expect(h.storedCount >= count)
        // the clock is set back by a day: the readings are kept and shown,
        // but two of them do not take the present (decision 4539)
        let back = t - 86_400
        h.appending(s(470, back), pollInterval: 4)
        h.appending(s(471, back + 4), pollInterval: 4)
        #expect(h.newest == lastSample)
        #expect(h.raw.last?.timestamp == back + 4)
        #expect(h.storedCount >= count)
        // an hour of the new time confirms it: the present takes the new time
        // and the entries later than it go
        var c = back + 8
        while c < back + VolumeHistory.confirmWindow {
            h.appending(s(471, c), pollInterval: 4)
            c += 4
        }
        let confirmed = back + VolumeHistory.confirmWindow + 4
        h.appending(s(472, confirmed), pollInterval: 4)
        #expect(h.newest == confirmed)
        #expect(!h.raw.contains { $0.timestamp > confirmed })
    }

    // MARK: one wrong reading loses nothing (decision 4539, round 2)

    /// One reading in the future must not lose everything recorded after it:
    /// the future sample never enters a bucket and is removed from raw once
    /// normal readings follow it, samples inside the raw window are never
    /// rolled, and at least 99 % of the readings are in the stored counts.
    @Test func oneFutureReadingKeepsTheReadingsAfterIt() {
        for interval in [TimeInterval(4), TimeInterval(30)] {
            let span: TimeInterval = 2 * 86_400
            var h = VolumeHistory()
            var t: TimeInterval = 0
            while t < span {
                h.appending(s(500, t), pollInterval: interval)
                t += interval
            }
            let readings = Int(span / interval)
            // one reading five days ahead, then two days of normal polling
            h.appending(s(400, span + 5 * 86_400), pollInterval: interval)
            t = span
            while t < span + span {
                h.appending(s(500, t), pollInterval: interval)
                t += interval
            }
            let represented = h.raw.count
                + h.bucketsMinute.reduce(0) { $0 + $1.count }
                + h.bucketsTenMinute.reduce(0) { $0 + $1.count }
                + h.bucketsHour.reduce(0) { $0 + $1.count }
            #expect(represented >= Int(0.99 * Double(2 * readings)), "interval \(interval)")
            // and nothing is stored past the present: the future reading is
            // gone and no bucket cell was opened in the future
            let present = h.newest ?? 0
            #expect(h.raw.allSatisfy { $0.timestamp <= present }, "interval \(interval)")
            #expect(h.bucketsMinute.allSatisfy { $0.start < present }, "interval \(interval)")
        }
    }

    /// A bucket cell that is missing between stored ones is opened in order
    /// and the sample is kept: dropping it because the tier holds a cell
    /// further ahead would lose the volume's history.
    @Test func missingBucketCellIsInsertedInOrder() {
        var h = VolumeHistory()
        h.appending(s(500, 100_000), pollInterval: 4)     // the newest sample
        h.appending(s(400, 92_800), pollInterval: 4, live: false)  // the cell 92_760
        h.appending(s(350, 93_400), pollInterval: 4, live: false)  // the cell 93_360
        // a sample for the cell between them arrives out of order
        h.appending(s(300, 92_820), pollInterval: 4, live: false)
        #expect(h.bucketsMinute.map(\.start) == [92_760, 92_820, 93_360])
        #expect(h.bucketsMinute.contains { $0.minFree == 300 * Self.g })
    }

    /// A clock that is wrong for five minutes (75 readings) and then right
    /// again, forward and back, for jumps from half an hour to ten years: the
    /// first correct reading is the shown value at once, the entries from
    /// before the jump are kept, at least 99 % of the readings of the two
    /// days after the fault are in the stored counts, and no wrong-time
    /// reading reached a bucket.
    @Test func wrongClockForFiveMinutesShowsTheNextReading() {
        let jumps: [TimeInterval] = [30 * 60, 90 * 60, 2 * 3600, 3 * 3600, 5 * 3600,
                                     5 * 86_400, 10 * 365 * 86_400,
                                     -86_400, -5 * 86_400, -10 * 365 * 86_400]
        for jump in jumps {
            var h = VolumeHistory()
            var t: TimeInterval = 1_000_000
            let before = t
            while t < before + 2 * 86_400 {
                h.appending(s(500, t), pollInterval: 4)
                t += 4
            }
            let countBefore = Self.represented(h)
            // the clock runs wrong for five minutes: 75 readings at 400 GB,
            // a value nothing else in the run carries
            var w = t + jump
            for _ in 0..<75 {
                h.appending(s(400, w), pollInterval: 4)
                w += 4
            }
            // the clock is right again and the volume is nearly full
            h.appending(s(100, t + 4), pollInterval: 4)
            #expect(h.raw.last?.importantCapacity == 100 * Self.g, "jump \(jump)")
            // the wrong-time readings are removed and the corrected one takes
            // its place: the history from before the jump is all still there
            #expect(Self.represented(h) >= countBefore, "jump \(jump)")
            // and two days of normal polling afterwards keep at least 99 %
            // of the readings
            t += 4
            let after = t
            while t < after + 2 * 86_400 {
                h.appending(s(500, t), pollInterval: 4)
                t += 4
            }
            let represented = Self.represented(h)
            let readings = Int(4 * 86_400 / 4) + 1   // the two days, plus the corrected reading
            #expect(represented >= Int(0.99 * Double(readings)), "jump \(jump)")
            // for a jump the clock rule holds (at least an hour ahead, four
            // behind): no wrong-time reading reached a bucket or is still
            // stored.  A half-hour jump is within the step the present takes,
            // so its readings are genuine and stay.
            if abs(jump) >= 3_600 {
                #expect(!h.bucketsMinute.contains { $0.minFree == 400 * Self.g }, "jump \(jump)")
                #expect(!h.bucketsTenMinute.contains { $0.minFree == 400 * Self.g }, "jump \(jump)")
                #expect(!h.bucketsHour.contains { $0.minFree == 400 * Self.g }, "jump \(jump)")
                #expect(!h.raw.contains { $0.importantCapacity == 400 * Self.g }, "jump \(jump)")
            }
        }
    }

    /// Two readings seconds apart confirm nothing, ahead or behind: the
    /// present does not move, nothing is trimmed or rolled, and the readings
    /// are gone when the clock comes back.
    @Test func twoReadingsAheadConfirmNothing() {
        var h = VolumeHistory()
        var t: TimeInterval = 0
        while t < 3 * 3600 {
            h.appending(s(500, t), pollInterval: 4)
            t += 4
        }
        let before = Self.represented(h)
        let ahead = t + 10 * 365 * 86_400
        h.appending(s(400, ahead), pollInterval: 4)
        h.appending(s(401, ahead + 4), pollInterval: 4)
        #expect(h.newest == t - 4)                  // the present did not move
        #expect(Self.represented(h) >= before)      // nothing was trimmed or rolled
        h.appending(s(402, t + 4), pollInterval: 4)
        #expect(h.newest == t + 4)
        #expect(!h.raw.contains { $0.timestamp >= ahead })  // the wrong-time readings are gone
        #expect(Self.represented(h) >= before)
    }

    /// A Mac that slept for five days ages its history an hour after it
    /// wakes: until readings agree at the new time for an hour, nothing
    /// ages; the reading that confirms it lets the old history age.
    @Test func sleepAgesTheHistoryAnHourAfterWaking() {
        var h = VolumeHistory()
        var t: TimeInterval = 0
        while t < 3_600 {
            h.appending(s(500, t), pollInterval: 4)
            t += 4
        }
        let wake = t + 5 * 86_400
        h.appending(s(500, wake), pollInterval: 4)
        // an hour of readings at the new time: nothing ages yet
        var a = wake + 4
        while a < wake + VolumeHistory.confirmWindow - 4 {
            h.appending(s(500, a), pollInterval: 4)
            a += 4
        }
        #expect(h.newest! < wake)                        // the present has not moved
        #expect(h.raw.contains { $0.timestamp < wake })  // the old raw tier is untouched
        // the next reading confirms: the history ages
        let confirmed = wake + VolumeHistory.confirmWindow + 4
        h.appending(s(500, confirmed), pollInterval: 4)
        #expect(h.newest == confirmed)
        #expect(h.raw.allSatisfy { $0.timestamp >= wake })
        #expect(h.bucketsTenMinute.contains { $0.start < wake })
    }

    /// A clock that is one day behind for two readings removes nothing: the
    /// readings are shown, the present does not move, and when the clock comes
    /// back the readings are gone and the rest is as if they had not been
    /// there.
    @Test func clockOneDayBehindForTwoReadingsRemovesNothing() {
        var h = VolumeHistory()
        var t: TimeInterval = 0
        while t < 3 * 3600 {
            h.appending(s(500, t), pollInterval: 4)
            t += 4
        }
        let count = h.storedCount
        let back = t - 86_400
        h.appending(s(470, back), pollInterval: 4)
        h.appending(s(471, back + 4), pollInterval: 4)
        #expect(h.newest == t - 4)                   // the present does not move
        #expect(h.storedCount >= count)              // nothing is removed
        #expect(h.raw.last?.timestamp == back + 4)   // the reading is shown
        // the clock comes back
        h.appending(s(472, t), pollInterval: 4)
        #expect(h.newest == t)
        #expect(!h.raw.contains { $0.timestamp <= back + 4 })
        #expect(h.storedCount >= count)
    }

    // MARK: short sessions (decision 4539, round 3 G and H)

    /// Sessions shorter than an hour, eight hours apart: every reading of
    /// every session is counted in the store.  The next session starts later
    /// than the claim the last one left held — time went forward twice, the
    /// Mac was away — and the readings held ahead of the present are removed
    /// only when the clock goes back.  Before, each new session deleted the
    /// one before it: 450 of 2,700 readings survived.
    @Test func shortSessionsEightHoursApartKeepEveryReading() {
        for (interval, minutes) in [(TimeInterval(4), 30), (TimeInterval(30), 30)] {
            var h = VolumeHistory()
            var start: TimeInterval = 1_000_000
            let session = TimeInterval(minutes * 60)
            let away: TimeInterval = 8 * 3600
            for _ in 0..<6 {
                var t = start
                while t < start + session {
                    h.appending(s(500, t), pollInterval: interval)
                    t += interval
                }
                start += session + away
            }
            let readings = Int(6 * session / interval)
            #expect(Self.represented(h) >= readings, "interval \(interval)")
            // the readings of the last session are the ones shown
            #expect(h.lastReadingTime! >= start - away - interval, "interval \(interval)")
        }
    }

    /// Two hundred short sessions stay under the bound of 4,000 entries per
    /// volume (decision 4528): the raw tier of a held session does not grow
    /// from session to session, because the store ages against the last
    /// reading of the one before it.
    @Test func twoHundredShortSessionsStayUnderTheBound() {
        var h = VolumeHistory()
        var start: TimeInterval = 0
        let session: TimeInterval = 30 * 60
        let away: TimeInterval = 8 * 3600
        for _ in 0..<200 {
            var t = start
            while t < start + session {
                h.appending(s(500, t), pollInterval: 4)
                t += 4
            }
            start += session + away
        }
        #expect(h.raw.count <= VolumeHistory.rawCap + VolumeHistory.rawTrimSlack)
        #expect(h.storedCount < 4_000)
    }

    /// After a restart during a wrong clock the raw tier is trimmed again
    /// (decision 4539, round 3 H): a file that holds readings a wrong clock
    /// left past its own present does not keep them for ever, and a day of
    /// correct polling leaves the tier within its cap.
    @Test func rawTierIsTrimmedAgainAfterARestartDuringAWrongClock() throws {
        for jump in [TimeInterval(3 * 3600), TimeInterval(5 * 86_400),
                     TimeInterval(10 * 365 * 86_400)] {
            var h = VolumeHistory()
            let t: TimeInterval = 1_000_000
            // the app starts with the clock wrong: the first reading is the
            // present, so the 75 readings of the wrong clock set it and they
            // are all in the raw tier
            var wrong = t + jump
            for _ in 0..<75 {
                h.appending(s(400, wrong), pollInterval: 4)
                wrong += 4
            }
            // a few correct readings are stored with them, out of time order
            var r = t
            for _ in 0..<15 {
                h.appending(s(500, r), pollInterval: 4)
                r += 4
            }
            var saved = try JSONDecoder().decode(VolumeHistory.self,
                                                 from: JSONEncoder().encode(h))
            // a day of correct polling
            var c = r
            while c < r + 86_400 {
                saved.appending(s(500, c), pollInterval: 4)
                c += 4
            }
            let present = saved.newest ?? 0
            #expect(saved.raw.allSatisfy { $0.timestamp <= present + VolumeHistory.forwardStep(pollInterval: 4) },
                    "jump \(jump)")
            #expect(!saved.raw.contains { $0.importantCapacity == 400 * Self.g },
                    "jump \(jump)")
            #expect(saved.raw.count <= VolumeHistory.rawCap + VolumeHistory.rawTrimSlack,
                    "jump \(jump)")
            // and the readings of the correct day are still represented
            #expect(Self.represented(saved) >= Int(86_400 / 4) * 99 / 100, "jump \(jump)")
        }
    }

    // MARK: the stored maximum

    /// The maximum and the time of the minimum survive both rolls: the coarse
    /// bucket is built from the whole aged bucket, not from its minimum.
    @Test func maximumAndMinimumTimeSurviveBothRolls() {
        var h = VolumeHistory()
        var t: TimeInterval = 0
        let end: TimeInterval = 30 * 86_400
        while t < end {
            // a spike of 900 GB once an hour, 100 GB in between
            let free = Int(t) % 3600 == 0 ? 900 : 100
            h.appending(s(free, t), pollInterval: 60)
            t += 60
        }
        #expect(h.bucketsTenMinute.contains { $0.maxFree >= 900 * Self.g })
        #expect(h.bucketsHour.contains { $0.maxFree >= 900 * Self.g })
        #expect(h.bucketsHour.contains { $0.minFree <= 100 * Self.g })
        #expect(h.bucketsHour.allSatisfy { $0.minFreeAt >= $0.start && $0.minFreeAt < $0.start + $0.width })
    }

    // MARK: the raw tier at a slow poll interval

    /// Raw samples older than the raw window roll into buckets at any poll
    /// interval: an hourly poll used to keep them all, because the raw tier
    /// was only trimmed once it passed its cap.
    @Test func hourlyPollingRollsRawSamplesByAge() {
        var h = VolumeHistory()
        var t: TimeInterval = 0
        let end: TimeInterval = 45 * 86_400
        while t < end {
            h.appending(s(500, t), pollInterval: 3600)
            t += 3600
        }
        let batch = Double(VolumeHistory.rawCap + VolumeHistory.rawTrimSlack)
        let oldest = (h.raw.map(\.timestamp).min()) ?? 0
        #expect(oldest >= (h.newest ?? 0) - VolumeHistory.rawWindow - batch)
        #expect(h.raw.count <= 2)                     // one sample an hour
        // and the history is still there, summarised into the tiers
        #expect(h.bucketsMinute.count > 20)
        #expect(h.bucketsTenMinute.count > 100)
        #expect(h.bucketsHour.count > 400)
        #expect(h.storedCount > 500)
    }

    /// A history is aged against the present whether or not its volume gave a
    /// sample, so a drive that is never reconnected does not keep everything.
    /// One wrong time ages nothing.
    @Test func agingWithoutASampleAgesTheStore() {
        func store() -> VolumeHistory {
            var h = VolumeHistory()
            var t: TimeInterval = 0
            while t < 3600 {
                h.appending(s(500, t), pollInterval: 4)
                t += 4
            }
            return h
        }
        // a drive not seen for 31 days ages out
        var gone = store()
        gone.aging(31 * 86_400, pollInterval: 4)
        gone.aging(31 * 86_400 + 3600, pollInterval: 4)
        #expect(gone.storedCount == 0)
        // one not seen for 5 days keeps its last 30 days
        var kept = store()
        kept.aging(5 * 86_400, pollInterval: 4)
        kept.aging(5 * 86_400 + 3600, pollInterval: 4)
        #expect(kept.storedCount > 0)
        // one wrong time removes nothing, and the next reading recovers
        var wrong = store()
        let count = wrong.storedCount
        wrong.aging(10 * 365 * 86_400, pollInterval: 4)
        #expect(wrong.storedCount == count)
        wrong.aging(3604, pollInterval: 4)
        #expect(wrong.storedCount == count)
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