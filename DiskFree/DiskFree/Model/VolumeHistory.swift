import Foundation

/*

 Tiered, bounded free-space history for one volume (decision 4528).

 Recent samples stay at full resolution; older ones are summarised into
 progressively coarser time buckets, so the stored size per volume has a
 fixed upper bound no matter how long the app has been running:

   raw            full-resolution samples, the last hour      (<= 900 + slack)
   1-minute       buckets, age 1 hour .. 24 hours             (<= 1380)
   10-minute      buckets, age 24 hours .. 7 days             (<= 864)
   1-hour         buckets, age 7 days .. 30 days              (<= 552)

 Each bucket keeps the minimum, maximum and last free value with their
 timestamps, so a brief dip in free space survives summarising: the chart
 plots a bucket's minimum, which is what makes a dip visible in a coarse
 range.  Local and network volumes share this one implementation; they
 differ only in the key their store is kept under (decision 0840).

 `appending` is O(1) per sample apart from bucket rolls, which are
 amortised: each bucket is rolled and trimmed at most once, so the work
 one poll does does not grow with the length of the history.  `workCount`
 counts bucket visits (reads and writes) as a test seam for that.

 A clock that moves backwards never corrupts the store: a sample inside an
 existing bucket updates that bucket by timestamp, and a sample older than
 everything stored is dropped.

 */

/// The time range the chart shows: chosen by the range picker, saved in
/// preferences (decision 4528).
public enum HistoryRange: String, Codable, Sendable, CaseIterable, Identifiable {
    case hour1 = "1h"
    case hours24 = "24h"
    case days7 = "7d"
    case days30 = "30d"

    public var id: Self { self }

    /// the width of the range, in seconds
    public var seconds: TimeInterval {
        switch self {
        case .hour1: 3_600
        case .hours24: 86_400
        case .days7: 604_800
        case .days30: 2_592_000
        }
    }

    /// picker text
    public var label: String {
        switch self {
        case .hour1: "1 hour"
        case .hours24: "24 hours"
        case .days7: "7 days"
        case .days30: "30 days"
        }
    }

    /// toolbar text, in sensible units: "The last hour", not "The last 1 hour"
    public var toolbarText: String {
        switch self {
        case .hour1: "The last hour of free space"
        case .hours24: "The last 24 hours of free space"
        case .days7: "The last 7 days of free space"
        case .days30: "The last 30 days of free space"
        }
    }
}

/// One summarised time bucket of free-space samples.  Cells are
/// `[start, start + width)`; a bucket keeps enough to show a short dip in
/// free space (the minimum, the maximum and the last value), not only an
/// average.
public struct HistoryBucket: Codable, Sendable, Equatable {
    /// start of the bucket's time cell (inclusive)
    public var start: TimeInterval
    /// width of the bucket's time cell
    public var width: TimeInterval
    public var minFree: Int
    public var minFreeAt: TimeInterval
    public var maxFree: Int
    public var lastFree: Int
    public var lastAt: TimeInterval
    public var totalCapacity: Int
    /// how many samples the bucket summarises
    public var count: Int
    /// set when two samples inside the bucket were more than three poll
    /// intervals apart (decision 4512): the chart breaks its line there
    public var hasGap: Bool

    init(start: TimeInterval, width: TimeInterval, sample: SizeInfo) {
        self.start = start
        self.width = width
        self.minFree = sample.importantCapacity
        self.minFreeAt = sample.timestamp
        self.maxFree = sample.importantCapacity
        self.lastFree = sample.importantCapacity
        self.lastAt = sample.timestamp
        self.totalCapacity = sample.totalCapacity
        self.count = 1
        self.hasGap = false
    }

    /// folds one more sample into the bucket
    mutating func absorb(_ sample: SizeInfo, pollInterval: TimeInterval) {
        // the spacing to the previous sample is measured before lastAt moves
        let spacing = sample.timestamp - lastAt
        if sample.importantCapacity < minFree {
            minFree = sample.importantCapacity
            minFreeAt = sample.timestamp
        }
        if sample.importantCapacity > maxFree { maxFree = sample.importantCapacity }
        if sample.timestamp >= lastAt {
            lastFree = sample.importantCapacity
            lastAt = sample.timestamp
        }
        totalCapacity = sample.totalCapacity
        count += 1
        if spacing > 3 * pollInterval { hasGap = true }
    }

    /// the value the chart plots for this bucket: the minimum free space, at
    /// the bucket's start, so a dip stays visible and bucket points land on
    /// the grid (their spacing then marks a whole missing bucket as a gap)
    var representative: SizeInfo {
        SizeInfo(importantCapacity: minFree,
                 opportunisticCapacity: minFree,
                 totalCapacity: totalCapacity,
                 timestamp: start)
    }

    /// folds another bucket covering the same cell into this one
    mutating func merge(_ other: HistoryBucket) {
        if other.minFree < minFree {
            minFree = other.minFree
            minFreeAt = other.minFreeAt
        }
        if other.maxFree > maxFree { maxFree = other.maxFree }
        if other.lastAt >= lastAt {
            lastFree = other.lastFree
            lastAt = other.lastAt
        }
        totalCapacity = other.totalCapacity
        count += other.count
        hasGap = hasGap || other.hasGap
    }
}

/// One point the chart can plot: a raw sample, or a bucket's summary.
public struct HistoryEntry: Sendable, Equatable {
    public let size: SizeInfo
    /// the spacing the chart should expect around this entry: the poll
    /// interval for raw samples, the bucket width for summaries
    public let expectedSpacing: TimeInterval
    /// true when the entry's time span contains a gap the chart must not
    /// draw a line across
    public let hasGap: Bool

    public init(size: SizeInfo, expectedSpacing: TimeInterval, hasGap: Bool) {
        self.size = size
        self.expectedSpacing = expectedSpacing
        self.hasGap = hasGap
    }
}

public struct VolumeHistory: Codable, Sendable {

    // MARK: tier constants (decision 4528)

    /// full-resolution samples are kept for the last hour
    public static let rawWindow: TimeInterval = 3_600
    /// 1-minute buckets cover the age 1 hour .. 24 hours
    public static let minuteEnd: TimeInterval = 86_400
    /// 10-minute buckets cover the age 24 hours .. 7 days
    public static let tenMinuteEnd: TimeInterval = 604_800
    /// nothing older than 30 days is stored
    public static let retention: TimeInterval = 2_592_000

    static let minuteWidth: TimeInterval = 60
    static let tenMinuteWidth: TimeInterval = 600
    static let hourWidth: TimeInterval = 3_600

    /// raw samples kept at full resolution (900 at the default 4 s interval)
    static let rawCap = 900
    /// raw is trimmed in batches once it passes the cap plus this slack, so
    /// one poll does not pay a per-sample trim
    static let rawTrimSlack = 225

    // MARK: stored state

    /// full-resolution samples (a few aged ones may remain until the next
    /// batched trim)
    public var raw: [SizeInfo] = []
    /// 1-minute buckets, oldest first
    public var bucketsMinute: [HistoryBucket] = []
    /// 10-minute buckets, oldest first
    public var bucketsTenMinute: [HistoryBucket] = []
    /// 1-hour buckets, oldest first
    public var bucketsHour: [HistoryBucket] = []
    /// the newest timestamp stored; nil while empty
    public var newest: TimeInterval?

    // MARK: counters (not persisted)

    /// bucket visits (reads and writes) since the store was made: a test
    /// seam showing that the work one append does does not grow with the
    /// length of the history
    public private(set) var workCount = 0
    /// how many bucket cells have been opened; each one completes the
    /// bucket before it, so the chart only redraws when this changes
    public private(set) var completedBuckets = 0
    /// how many times a bucket picked up a gap flag
    public private(set) var gapCount = 0

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case raw, bucketsMinute, bucketsTenMinute, bucketsHour, newest
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        raw = try c.decodeIfPresent([SizeInfo].self, forKey: .raw) ?? []
        bucketsMinute = try c.decodeIfPresent([HistoryBucket].self, forKey: .bucketsMinute) ?? []
        bucketsTenMinute = try c.decodeIfPresent([HistoryBucket].self, forKey: .bucketsTenMinute) ?? []
        bucketsHour = try c.decodeIfPresent([HistoryBucket].self, forKey: .bucketsHour) ?? []
        newest = try c.decodeIfPresent(TimeInterval?.self, forKey: .newest) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(raw, forKey: .raw)
        try c.encode(bucketsMinute, forKey: .bucketsMinute)
        try c.encode(bucketsTenMinute, forKey: .bucketsTenMinute)
        try c.encode(bucketsHour, forKey: .bucketsHour)
        try c.encode(newest, forKey: .newest)
    }

    /// total number of stored entries (raw samples plus buckets)
    public var storedCount: Int {
        raw.count + bucketsMinute.count + bucketsTenMinute.count + bucketsHour.count
    }

    /// a store seeded from samples (migration and tests); the samples are
    /// summarised through the same code a live poll runs
    public static func seeded(with samples: [SizeInfo],
                              pollInterval: TimeInterval = 4) -> VolumeHistory {
        var h = VolumeHistory()
        for s in samples.sorted(by: { $0.timestamp < $1.timestamp }) {
            h.appending(s, pollInterval: pollInterval)
        }
        return h
    }

    /// folds two stores together (records stored under a volume name and
    /// records stored under its key move to one store, decision 0840)
    public static func merged(_ a: VolumeHistory, _ b: VolumeHistory) -> VolumeHistory {
        var out = VolumeHistory()
        out.raw = (a.raw + b.raw).sorted { $0.timestamp < $1.timestamp }
        out.bucketsMinute = mergeCells(a.bucketsMinute, b.bucketsMinute)
        out.bucketsTenMinute = mergeCells(a.bucketsTenMinute, b.bucketsTenMinute)
        out.bucketsHour = mergeCells(a.bucketsHour, b.bucketsHour)
        let newest = max(a.newest ?? 0, b.newest ?? 0)
        out.newest = newest == 0 ? nil : newest
        return out
    }

    private static func mergeCells(_ a: [HistoryBucket], _ b: [HistoryBucket]) -> [HistoryBucket] {
        var out: [HistoryBucket] = []
        for bucket in (a + b).sorted(by: { $0.start < $1.start }) {
            if var last = out.last, last.start == bucket.start, last.width == bucket.width {
                last.merge(bucket)
                out[out.count - 1] = last
            } else {
                out.append(bucket)
            }
        }
        return out
    }

    // MARK: appending

    /// Adds one sample, summarising it into the right tier and rolling and
    /// trimming the tiers the newest timestamp has aged past.  Returns how
    /// many bucket cells were opened (each completes the bucket before it).
    /// A sample older than everything stored is dropped; a clock that moved
    /// backwards updates the bucket its timestamp falls in.
    @discardableResult
    public mutating func appending(_ sample: SizeInfo,
                                   pollInterval: TimeInterval = 4) -> Int {
        let t = sample.timestamp
        let now = max(newest ?? t, t)
        var opened = 0

        if t >= (newest ?? t) - Self.rawWindow {
            // within the raw window of the newest sample: full resolution
            raw.append(sample)
        } else {
            // an old sample (migration, or a clock that moved backwards):
            // summarise it into the bucket its age puts it in
            opened += routeToBucket(sample, now: now, pollInterval: pollInterval)
        }
        newest = now

        // raw samples that have aged out of the window roll into buckets,
        // trimmed in batches so one poll pays at most one batch
        if raw.count > Self.rawCap + Self.rawTrimSlack {
            let aged = raw.filter { $0.timestamp < now - Self.rawWindow }
            if !aged.isEmpty {
                raw.removeAll { $0.timestamp < now - Self.rawWindow }
                for s in aged.sorted(by: { $0.timestamp < $1.timestamp }) {
                    opened += routeToBucket(s, now: now, pollInterval: pollInterval)
                }
            }
        }

        // buckets that have aged past their tier roll into the coarser one
        opened += rollMinuteBuckets(now: now)
        opened += rollTenMinuteBuckets(now: now)
        trimHourBuckets(now: now)

        return opened
    }

    /// summarises one sample into the bucket tier its age puts it in;
    /// returns how many bucket cells were opened
    private mutating func routeToBucket(_ sample: SizeInfo, now: TimeInterval,
                                        pollInterval: TimeInterval) -> Int {
        let age = now - sample.timestamp
        workCount += 1 // the visit
        if age < Self.minuteEnd {
            let r = Self.updateBucket(&bucketsMinute, width: Self.minuteWidth,
                                      sample: sample, pollInterval: pollInterval)
            if r.gapFlagged { gapCount += 1 }
            if r.opened > 0 { completedBuckets += 1 }
            return r.opened
        } else if age < Self.tenMinuteEnd {
            let r = Self.updateBucket(&bucketsTenMinute, width: Self.tenMinuteWidth,
                                      sample: sample, pollInterval: pollInterval)
            if r.gapFlagged { gapCount += 1 }
            if r.opened > 0 { completedBuckets += 1 }
            return r.opened
        } else if age <= Self.retention {
            let r = Self.updateBucket(&bucketsHour, width: Self.hourWidth,
                                      sample: sample, pollInterval: pollInterval)
            if r.gapFlagged { gapCount += 1 }
            if r.opened > 0 { completedBuckets += 1 }
            return r.opened
        }
        return 0 // older than everything kept: dropped
    }

    /// What a bucket update did: a new cell was opened, and/or the bucket
    /// picked up its gap flag.
    private struct BucketUpdate {
        var opened = 0
        var gapFlagged = false
    }

    /// folds a sample into the bucket of its time cell; a backwards clock
    /// lands in an existing bucket and updates it by timestamp
    private static func updateBucket(_ cells: inout [HistoryBucket], width: TimeInterval,
                                     sample: SizeInfo, pollInterval: TimeInterval) -> BucketUpdate {
        let cell = (sample.timestamp / width).rounded(.down) * width
        var result = BucketUpdate()
        if let last = cells.last {
            if last.start == cell {
                let hadGap = cells[cells.count - 1].hasGap
                cells[cells.count - 1].absorb(sample, pollInterval: pollInterval)
                result.gapFlagged = cells[cells.count - 1].hasGap && !hadGap
                return result
            }
            if last.start < cell {
                // a new cell: the bucket before it is complete
                cells.append(HistoryBucket(start: cell, width: width, sample: sample))
                result.opened = 1
                return result
            }
            // a cell older than the newest: find it (a clock moved backwards)
            if let found = cells.firstIndex(where: { $0.start == cell }) {
                let hadGap = cells[found].hasGap
                cells[found].absorb(sample, pollInterval: pollInterval)
                result.gapFlagged = cells[found].hasGap && !hadGap
            }
            return result
        }
        cells.append(HistoryBucket(start: cell, width: width, sample: sample))
        result.opened = 1
        return result
    }

    /// rolls 1-minute buckets whose age passed 24 hours into the 10-minute
    /// tier; returns how many bucket cells were opened
    private mutating func rollMinuteBuckets(now: TimeInterval) -> Int {
        var opened = 0
        while let first = bucketsMinute.first,
              first.start + first.width <= now - Self.minuteEnd {
            let aged = bucketsMinute.removeFirst()
            workCount += 1 // the removal
            workCount += 1 // the fold below
            let cell = (aged.start / Self.tenMinuteWidth).rounded(.down) * Self.tenMinuteWidth
            if let last = bucketsTenMinute.last, last.start == cell {
                let hadGap = bucketsTenMinute[bucketsTenMinute.count - 1].hasGap
                bucketsTenMinute[bucketsTenMinute.count - 1].merge(aged)
                if bucketsTenMinute[bucketsTenMinute.count - 1].hasGap && !hadGap { gapCount += 1 }
            } else if let last = bucketsTenMinute.last, last.start > cell {
                // a clock moved backwards past the coarser tier: the aged
                // bucket cannot be placed and is dropped
            } else {
                var bucket = HistoryBucket(start: cell, width: Self.tenMinuteWidth,
                                           sample: SizeInfo(importantCapacity: aged.minFree,
                                                            opportunisticCapacity: aged.minFree,
                                                            totalCapacity: aged.totalCapacity,
                                                            timestamp: aged.start))
                bucket.count = aged.count
                bucket.hasGap = aged.hasGap
                if aged.lastAt >= bucket.lastAt {
                    bucket.lastFree = aged.lastFree
                    bucket.lastAt = aged.lastAt
                }
                bucketsTenMinute.append(bucket)
                completedBuckets += 1
                opened += 1
                workCount += 1
            }
        }
        return opened
    }

    /// rolls 10-minute buckets whose age passed 7 days into the 1-hour tier;
    /// returns how many bucket cells were opened
    private mutating func rollTenMinuteBuckets(now: TimeInterval) -> Int {
        var opened = 0
        while let first = bucketsTenMinute.first,
              first.start + first.width <= now - Self.tenMinuteEnd {
            let aged = bucketsTenMinute.removeFirst()
            workCount += 1 // the removal
            workCount += 1 // the fold below
            let cell = (aged.start / Self.hourWidth).rounded(.down) * Self.hourWidth
            if let last = bucketsHour.last, last.start == cell {
                bucketsHour[bucketsHour.count - 1].merge(aged)
            } else if let last = bucketsHour.last, last.start > cell {
                // a clock moved backwards past the coarsest tier
            } else {
                var bucket = HistoryBucket(start: cell, width: Self.hourWidth,
                                           sample: SizeInfo(importantCapacity: aged.minFree,
                                                            opportunisticCapacity: aged.minFree,
                                                            totalCapacity: aged.totalCapacity,
                                                            timestamp: aged.start))
                bucket.count = aged.count
                bucket.hasGap = aged.hasGap
                if aged.lastAt >= bucket.lastAt {
                    bucket.lastFree = aged.lastFree
                    bucket.lastAt = aged.lastAt
                }
                bucketsHour.append(bucket)
                completedBuckets += 1
                opened += 1
                workCount += 1
            }
        }
        return opened
    }

    /// drops 1-hour buckets whose age passed 30 days
    private mutating func trimHourBuckets(now: TimeInterval) {
        while let first = bucketsHour.first,
              first.start + first.width <= now - Self.retention {
            bucketsHour.removeFirst()
            workCount += 1
        }
    }

    // MARK: charting

    /// The entries the chart plots for `range`: raw samples and bucket
    /// summaries whose time overlaps `[now - range, now]`, oldest first.
    /// A bucket is summarised by its minimum free space (at its start), so
    /// a brief dip stays visible; a bucket with a gap flag, or a span wider
    /// than 1.5 bucket widths (a whole missing bucket: the app was not
    /// running), tells the chart to break its line.
    public func chartEntries(range: TimeInterval, now: TimeInterval,
                             pollInterval: TimeInterval) -> [HistoryEntry] {
        let windowStart = now - range
        var out: [HistoryEntry] = []
        out.reserveCapacity(storedCount)
        for bucket in bucketsHour where bucket.start + bucket.width > windowStart && bucket.start < now {
            out.append(HistoryEntry(size: bucket.representative,
                                    expectedSpacing: Self.hourWidth,
                                    hasGap: bucket.hasGap))
        }
        for bucket in bucketsTenMinute where bucket.start + bucket.width > windowStart && bucket.start < now {
            out.append(HistoryEntry(size: bucket.representative,
                                    expectedSpacing: Self.tenMinuteWidth,
                                    hasGap: bucket.hasGap))
        }
        for bucket in bucketsMinute where bucket.start + bucket.width > windowStart && bucket.start < now {
            out.append(HistoryEntry(size: bucket.representative,
                                    expectedSpacing: Self.minuteWidth,
                                    hasGap: bucket.hasGap))
        }
        for sample in raw where sample.timestamp >= windowStart {
            out.append(HistoryEntry(size: sample,
                                    expectedSpacing: pollInterval,
                                    hasGap: false))
        }
        out.sort { $0.size.timestamp < $1.size.timestamp }
        return out
    }
}