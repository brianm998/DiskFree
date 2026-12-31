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

 A clock that moves never corrupts the store, and never freezes it either:

 - a sample inside an existing bucket updates that bucket by timestamp, and
   a sample older than everything stored is dropped;
 - the reading taken last always reaches the raw tier, so the value shown is
   the last reading and not the one with the highest timestamp;
 - a timestamp far ahead of or far behind the present is a clock that jumped:
   the readings taken with it are kept and shown, but the store's present
   does not move and nothing is trimmed, rolled or removed until readings
   that agree at the new time for at least an hour confirm it (a Mac that
   was asleep for days does exactly this, and there the time is real, so its
   history ages an hour after it wakes);
 - when the clock comes back before the hour is up, the readings taken with
   the wrong time are removed and the rest of the history is as if they had
   not been there;
 - a backward confirmation takes the new time as the present and removes the
   entries later than it;
 - when the time goes forward twice — a reading arrives past the end of the
   claimed hour, so the Mac was away and came back at a later time — the claim
   was real: the last reading taken at the claimed time is the present, the
   store ages against it and the new reading is judged against it like any
   other.  Readings held ahead of the present are removed only when the clock
   goes back (decision 4539);
 - a small step (a time sync of some seconds) changes nothing.

 The store's own present is for ageing.  What the chart draws is the time of
 the last reading (`lastReadingTime`), which moves with every reading however
 the clock behaved: after a wake the chart follows the readings, not the
 present the store is still holding (decision 4539).

 Every caller passes the poll interval the loop really runs at, and no
 default lets one leave it out.  A sample is judged by decision 4512's rule
 when it is taken, at the interval in effect then, and carries that answer
 into the bucket it is summarised into: a store of samples taken every 30
 seconds is not marked as gapped by a caller that assumes 4, and shortening
 the interval does not mark the samples the old, longer cadence described
 (decision 4539).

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
    /// set when a sample inside the bucket arrived after a gap (decision
    /// 4512's rule, measured when the sample was taken): the chart breaks its
    /// line there
    public var hasGap: Bool

    init(start: TimeInterval, width: TimeInterval, sample: SizeInfo, gapped: Bool) {
        self.start = start
        self.width = width
        self.minFree = sample.importantCapacity
        self.minFreeAt = sample.timestamp
        self.maxFree = sample.importantCapacity
        self.lastFree = sample.importantCapacity
        self.lastAt = sample.timestamp
        self.totalCapacity = sample.totalCapacity
        self.count = 1
        self.hasGap = gapped
    }

    /// The coarse bucket covering an aged bucket's cell.  It is built from
    /// the whole aged bucket, so the maximum and the time of the minimum
    /// survive the roll and are not lost with the aged bucket.
    init(coarsened aged: HistoryBucket, start: TimeInterval, width: TimeInterval) {
        self.start = start
        self.width = width
        self.minFree = aged.minFree
        self.minFreeAt = aged.minFreeAt
        self.maxFree = aged.maxFree
        self.lastFree = aged.lastFree
        self.lastAt = aged.lastAt
        self.totalCapacity = aged.totalCapacity
        self.count = aged.count
        self.hasGap = aged.hasGap
    }

    /// folds one more sample into the bucket.  `gapped` is decision 4512's
    /// rule, measured on the samples as they were taken: the bucket carries it
    /// so the chart breaks its line there.
    mutating func absorb(_ sample: SizeInfo, gapped: Bool) {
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
        if gapped { hasGap = true }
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
    /// one poll does not pay a per-sample trim; the same batch bounds the
    /// samples that age out of the raw window at a slow poll interval
    static let rawTrimSlack = 225

    /// How far a timestamp may run ahead of the store's present before it is
    /// read as a clock that jumped ahead rather than a slow poll or a real
    /// gap: an hour, the raw window, and never less than ten polls.
    static func forwardStep(pollInterval: TimeInterval) -> TimeInterval {
        max(Self.rawWindow, 10 * pollInterval)
    }

    /// How far behind the present a timestamp may be before the clock is read
    /// as having been set back rather than as an old sample: four hours, the
    /// raw window and a slow probe, so a migration's late samples still land
    /// in the bucket their age puts them in.
    static func backwardStep(pollInterval: TimeInterval) -> TimeInterval {
        max(4 * Self.rawWindow, 10 * pollInterval)
    }

    /// How long readings have to agree at a claimed time before the claim is
    /// taken as the present: an hour of the new time, in either direction.
    /// One wrong reading, or two readings seconds apart, never confirms it
    /// (decision 4539).
    static let confirmWindow: TimeInterval = 3_600

    /// How far a reading may arrive before the claim it agrees with: a poll
    /// that arrives some milliseconds late, or a wrong clock that ticks.
    static func claimTolerance(pollInterval: TimeInterval) -> TimeInterval {
        max(3 * pollInterval, 60)
    }

    /// The latest reading that still confirms a claim: one poll past the
    /// confirmation window.  A reading further out is a clock that came back
    /// (or jumped somewhere else), not the confirmation of the claim.
    static func confirmUpperBound(claim: TimeInterval,
                                  pollInterval: TimeInterval) -> TimeInterval {
        claim + confirmWindow + max(10 * pollInterval, 300)
    }

    // MARK: stored state

    /// full-resolution samples (a few aged ones may remain until the next
    /// batched trim), in the order the samples were taken: the last one is
    /// the reading shown
    public var raw: [SizeInfo] = []
    /// 1-minute buckets, oldest first
    public var bucketsMinute: [HistoryBucket] = []
    /// 10-minute buckets, oldest first
    public var bucketsTenMinute: [HistoryBucket] = []
    /// 1-hour buckets, oldest first
    public var bucketsHour: [HistoryBucket] = []
    /// the store's present: the newest timestamp the store has taken as its
    /// own time.  A reading whose timestamp runs far ahead does not move it
    /// until later readings confirm the new time, so it is not the highest
    /// timestamp stored; nil while empty
    public var newest: TimeInterval?

    /// The time of the last reading taken: the last raw sample's timestamp,
    /// or the store's present when the raw tier is empty.
    ///
    /// Everything that draws uses this as "now" (decision 4539): `newest` is
    /// the store's own present, which a held claim keeps still for an hour
    /// while the readings taken with a wrong time are shown, so a chart that
    /// read it stood still for the first hour after every wake or relaunch.
    /// `newest` is only for ageing.
    public var lastReadingTime: TimeInterval? {
        raw.last?.timestamp ?? newest
    }

    /// true when the raw tier may hold a reading a wrong clock left past the
    /// store's present.  Set when such a reading is appended, when a file is
    /// decoded and when stores are merged, and cleared by the removal that
    /// runs on the next ordinary step: the tier is normally in time order, so
    /// the scans that have to look past its front run only after a fault
    /// rather than on every poll (decision 4539).
    private var mayHoldFutureRaw = false

    /// whether each raw sample arrived after a gap (decision 4512's rule,
    /// measured when the sample was taken): the answer travels with the sample
    /// into the bucket it is summarised into, so a sample the old, longer
    /// cadence described is not marked when the poll interval is shortened.
    /// In memory only: after a relaunch the chart measures the spacing of the
    /// raw samples itself.
    private var rawGaps: [Bool] = []
    /// the timestamp of the sample appended before this one, and the spacing
    /// before that: decision 4512's rule is measured on the pair
    private var previousSampleAt: TimeInterval?
    private var spacingBefore: TimeInterval?

    /// A time the store has seen that later readings have not confirmed yet:
    /// a clock that jumped ahead, or one that was set back.  Readings at it
    /// are kept and shown, but nothing ages until they agree at it for an
    /// hour (decision 4539); a reading that comes back to the old time
    /// removes the readings taken with the wrong time.  Held in memory only:
    /// a relaunch takes the file's newest as the present.
    private var unconfirmed: TimeInterval?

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
        noteStoredFutureRaw()
    }

    /// Marks the raw tier as one that may hold a reading a wrong clock left
    /// past the store's present: the file's `newest` may itself be in the
    /// future, or samples stored while a claim was held may sit past it.  The
    /// scan runs once, where the file is read; the removal it stands for runs
    /// on the first ordinary step after that.
    private mutating func noteStoredFutureRaw() {
        guard !raw.isEmpty else { mayHoldFutureRaw = false; return }
        if let newest {
            mayHoldFutureRaw = raw.contains { $0.timestamp > newest + Self.rawWindow }
        } else {
            mayHoldFutureRaw = true
        }
    }

    /// Decodes one stored volume — one value of a file already parsed into
    /// JSON — skipping an entry that cannot be decoded instead of losing the
    /// whole history: one damaged value must not take the rest of the file
    /// with it (the caller logs what it skipped).
    public static func decodeSkippingDamagedEntries(from value: Any) throws -> VolumeHistory {
        guard let object = value as? [String: Any] else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: [], debugDescription: "a stored volume is not a JSON object"))
        }
        var h = VolumeHistory()
        h.raw = Self.skippingDamaged(object["raw"], SizeInfo.self, "raw sample")
        h.bucketsMinute = Self.skippingDamaged(object["bucketsMinute"], HistoryBucket.self, "1-minute bucket")
        h.bucketsTenMinute = Self.skippingDamaged(object["bucketsTenMinute"], HistoryBucket.self, "10-minute bucket")
        h.bucketsHour = Self.skippingDamaged(object["bucketsHour"], HistoryBucket.self, "1-hour bucket")
        if let n = object["newest"] as? NSNumber { h.newest = n.doubleValue }
        h.noteStoredFutureRaw()
        return h
    }

    /// Decodes the entries of one stored tier one by one: an entry that
    /// cannot be decoded is logged and skipped, the ones around it are kept.
    private static func skippingDamaged<T: Decodable>(_ value: Any?, _ type: T.Type,
                                                      _ what: String) -> [T] {
        guard let array = value as? [Any] else { return [] }
        var out: [T] = []
        out.reserveCapacity(array.count)
        for element in array {
            guard let fragment = Self.fragment(of: element),
                  let decoded = try? JSONDecoder().decode(T.self, from: fragment)
            else {
                Log.persistence.error("skipping a stored \(what, privacy: .public) that cannot be decoded")
                continue
            }
            out.append(decoded)
        }
        return out
    }

    /// The JSON bytes of one stored value, or nil when it is not a JSON value
    /// to encode: a string where an object belongs, say.  Such a value cannot
    /// be decoded, and asking JSONSerialization for its bytes raises an
    /// Objective-C exception rather than throwing, so it is not asked for.
    private static func fragment(of value: Any) -> Data? {
        switch value {
        case is [String: Any], is [Any], is NSNumber, is NSNull:
            return try? JSONSerialization.data(withJSONObject: value)
        default:
            return nil
        }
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
    /// summarised through the same code a live poll runs, at the poll
    /// interval the samples were really taken at
    public static func seeded(with samples: [SizeInfo],
                              pollInterval: TimeInterval) -> VolumeHistory {
        var h = VolumeHistory()
        for s in samples.sorted(by: { $0.timestamp < $1.timestamp }) {
            h.appending(s, pollInterval: pollInterval, live: false)
        }
        return h
    }

    /// folds two stores together (records stored under a volume name and
    /// records stored under its key move to one store, decision 0840)
    public static func merged(_ a: VolumeHistory, _ b: VolumeHistory) -> VolumeHistory {
        var out = VolumeHistory()
        out.raw = (a.raw + b.raw).sorted { $0.timestamp < $1.timestamp }
        out.rawGaps = Array(repeating: false, count: out.raw.count)
        out.bucketsMinute = mergeCells(a.bucketsMinute, b.bucketsMinute)
        out.bucketsTenMinute = mergeCells(a.bucketsTenMinute, b.bucketsTenMinute)
        out.bucketsHour = mergeCells(a.bucketsHour, b.bucketsHour)
        let newest = max(a.newest ?? 0, b.newest ?? 0)
        out.newest = newest == 0 ? nil : newest
        out.mayHoldFutureRaw = a.mayHoldFutureRaw || b.mayHoldFutureRaw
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
    /// trimming the tiers the store's present has aged past.  Returns how
    /// many bucket cells were opened (each completes the bucket before it).
    /// A sample older than everything stored is dropped; a clock that moved
    /// backwards updates the bucket its timestamp falls in.  The sample
    /// always reaches the end of the raw tier while it is within the raw
    /// window of the present, or while the store is holding a reading taken
    /// with a wrong time, so the reading taken last is the one shown.
    ///
    /// `live` is false only for samples that were taken earlier and are being
    /// read in (`seeded`): those may be hours late and belong in the bucket of
    /// their age.  A live reading behind the raw window is a clock that was
    /// set back, and is held and shown like any other jump (decision 4539).
    @discardableResult
    public mutating func appending(_ sample: SizeInfo,
                                   pollInterval: TimeInterval,
                                   live: Bool = true) -> Int {
        let t = sample.timestamp
        // decision 4512's rule, measured on the samples as they are taken: a
        // spacing of more than three poll intervals, and more than three times
        // the spacing before it, is a gap.  Measured here rather than in the
        // bucket, the sample carries its own answer: a sample the old, longer
        // cadence described is not marked when the interval is shortened, and
        // a sample summarised an hour later keeps the answer it was given.
        let spacing = previousSampleAt.map { t - $0 }
        let gapped = spacing.map {
            $0 > 3 * pollInterval && $0 > 3 * (spacingBefore ?? 0)
        } ?? false
        spacingBefore = spacing
        previousSampleAt = t
        let outcome = clockStep(to: t, pollInterval: pollInterval, live: live)
        var opened = 0

        if t >= (newest ?? t) - Self.rawWindow || unconfirmed != nil {
            // within the raw window of the present, or a reading taken with a
            // wrong time the store is holding: the reading taken last always
            // reaches the end of the raw tier whatever its timestamp, so the
            // value shown is the one taken last.  A held reading is removed
            // if the clock comes back before the hour is up, and ages into a
            // bucket like any other once the new time is confirmed.
            raw.append(sample)
            rawGaps.append(gapped)
            noteFutureRaw(sample, pollInterval: pollInterval)
        } else {
            // an old sample (migration, or a clock that moved backwards a
            // step too small to be a claim): summarise it into the bucket its
            // age puts it in
            opened += routeToBucket(sample, now: newest ?? t, gapped: gapped)
        }

        if outcome == .proceed {
            let present = newest ?? t
            // after a reading that is an ordinary step, no claim held, the raw
            // tier holds no reading later than the present by more than a
            // forward step: the ones a wrong clock left are removed, before
            // they can stop the roll that ages the tier (decision 4539)
            removeFutureRawSamples(upperBound: present
                                    + Self.forwardStep(pollInterval: pollInterval))
            opened += rollAgedRaw(now: present)
            // buckets that have aged past their tier roll into the coarser one
            opened += rollMinuteBuckets(now: present)
            opened += rollTenMinuteBuckets(now: present)
            trimHourBuckets(now: present)
        }

        return opened
    }

    /// Ages the store against `now` without adding a sample: the raw tier
    /// rolls, the tiers roll and the retention trims, as they do on a poll.
    /// A volume that gives no sample (a drive that is not connected) still
    /// ages, so its history does not stay on disk for ever.  The clock is
    /// guarded the same way a sample is: one wrong time ages nothing, and a
    /// new time ages the history once readings agree at it for an hour.
    public mutating func aging(_ now: TimeInterval, pollInterval: TimeInterval) {
        guard clockStep(to: now, pollInterval: pollInterval) == .proceed else { return }
        let present = newest ?? now
        _ = rollAgedRaw(now: present)
        _ = rollMinuteBuckets(now: present)
        _ = rollTenMinuteBuckets(now: present)
        trimHourBuckets(now: present)
    }

    /// Ages the store against a present its caller has already guarded: the
    /// Manager keeps one present for the whole app, confirmed by every poll
    /// the way a sample's is (decision 4539), and ages every stored history
    /// against it — connected or not — so the ageing does not depend on how
    /// far this store's own last sample is behind, nor on the boundary of
    /// one poll's step.  This store's own present does not move: it is the
    /// newest timestamp its samples reached.
    public mutating func aging(againstGuardedPresent present: TimeInterval) {
        _ = rollAgedRaw(now: present)
        _ = rollMinuteBuckets(now: present)
        _ = rollTenMinuteBuckets(now: present)
        trimHourBuckets(now: present)
    }

    /// What a clock step did: whether the time-based work (the raw roll, the
    /// bucket rolls, the retention trim) may run against the store now.
    private enum ClockOutcome {
        case proceed
        case held
    }

    /// Moves the store's present, and says whether the time-based work may run
    /// against it now.
    ///
    /// A timestamp far ahead of or far behind the present is a clock that
    /// jumped: the reading is kept and shown, but the present does not move
    /// and nothing is trimmed, rolled or removed until readings that agree at
    /// the new time for at least an hour (`confirmWindow`) confirm it, so one
    /// wrong reading — or two readings seconds apart — changes nothing.  A Mac
    /// that was off or asleep for days makes the same step, and there the time
    /// is real: the history ages an hour after the wake.  When the clock comes
    /// back before the hour is up, the readings taken with the wrong time are
    /// removed and the store goes on as if they had not been there.
    ///
    /// Readings held ahead of the present are removed only when the clock goes
    /// **back**.  A reading later than the end of the claimed hour is time
    /// going forward twice — the Mac was away for the claimed hour's length
    /// and came back at a later time — and there the claim was real: the last
    /// reading taken at the claimed time is the present, the store ages
    /// against it and the new reading is judged against that present.  A
    /// claim behind the present is resolved as before.
    ///
    /// A backward confirmation takes the new time as the present and removes
    /// the entries later than it.  A step of some seconds changes nothing.
    private mutating func clockStep(to t: TimeInterval,
                                    pollInterval: TimeInterval,
                                    live: Bool = false) -> ClockOutcome {
        guard newest != nil else {
            // the first reading of a run, or of a file just loaded: it is the
            // present, and anything stored after it (a file whose newest a
            // wrong clock left in the future) goes
            newest = t
            unconfirmed = nil
            if storedCount > 0 { removeEntriesLaterThan(t) }
            return .proceed
        }
        var present = newest ?? t
        let forward = Self.forwardStep(pollInterval: pollInterval)
        // a live reading behind the raw window would go into a bucket and not
        // be shown, so for one the step back is the raw window itself
        let backward = live ? Self.rawWindow : Self.backwardStep(pollInterval: pollInterval)
        let tolerance = Self.claimTolerance(pollInterval: pollInterval)

        if let claim = unconfirmed {
            let upper = Self.confirmUpperBound(claim: claim, pollInterval: pollInterval)
            if t >= claim - tolerance, t <= upper {
                if t >= claim + Self.confirmWindow {
                    // confirmed: readings agreed at the new time for an hour.
                    // A claim behind the present was a clock that was set
                    // back: the present takes the new time and the entries
                    // later than it go.  A claim ahead of it (a Mac that
                    // slept) keeps its entries: they were real readings.
                    unconfirmed = nil
                    if t < present { removeEntriesLaterThan(t) }
                    newest = t
                    return .proceed
                }
                // still at the claimed time: the reading is shown and kept,
                // and nothing ages
                return .held
            }
            if t < claim - tolerance {
                // the clock went back (or jumped somewhere else): the readings
                // taken with the wrong time go, and the store goes on
                removeWrongTimeEntries(claim: claim, aheadOfPresent: claim > present,
                                       pollInterval: pollInterval)
                unconfirmed = nil
            } else if claim < present {
                // a claim behind the present, resolved from the far side: as
                // before, the readings taken with the wrong time go and the
                // new reading is judged against the present
                removeWrongTimeEntries(claim: claim, aheadOfPresent: false,
                                       pollInterval: pollInterval)
                unconfirmed = nil
            } else {
                // time went forward twice: the claim was real, the Mac was
                // away and came back at a later time.  The last reading taken
                // at the claimed time is the present; the store ages against
                // it, and the new reading is judged against it like any other.
                let adopted = lastHeldReading(claim: claim, upper: upper) ?? claim
                newest = adopted
                unconfirmed = nil
                present = adopted
                if t > adopted + forward {
                    // the new reading is itself a step ahead of that present:
                    // it is held, and the ageing of the last claim still runs,
                    // so the held tier does not grow from session to session
                    _ = rollAgedRaw(now: adopted)
                    _ = rollMinuteBuckets(now: adopted)
                    _ = rollTenMinuteBuckets(now: adopted)
                    trimHourBuckets(now: adopted)
                    unconfirmed = t
                    return .held
                }
            }
        }

        if t < present - backward {
            // one reading before the present: held until readings agree at the
            // new time for an hour
            unconfirmed = t
            return .held
        }

        if t > present + forward {
            // one reading ahead of the present: held the same way
            unconfirmed = t
            return .held
        }

        // an ordinary step, or a step back of some seconds: the present stays
        // at the newest reading, so a time sync of some seconds changes nothing
        newest = max(present, t)
        return .proceed
    }

    /// The last reading the store is holding at a claimed time: the newest of
    /// them in the order the readings were taken.  Nil when the raw tier holds
    /// none (a relaunch keeps no claim, so this is the claim itself).
    private func lastHeldReading(claim: TimeInterval, upper: TimeInterval) -> TimeInterval? {
        raw.last { $0.timestamp >= claim && $0.timestamp <= upper }?.timestamp
    }

    /// Removes the readings taken with a wrong time: the entries a claim that
    /// was not confirmed left behind.  A claim ahead of the present: every
    /// raw sample at the claimed time and after it (the genuine ones are at
    /// or before the present, and the claim is further ahead than any poll).
    /// A claim behind it: the raw samples in the hour the claim was held and
    /// no further (the genuine ones are at or after the raw window of the
    /// present).  Everything else is as if they had not been there.
    private mutating func removeWrongTimeEntries(claim: TimeInterval, aheadOfPresent: Bool,
                                                 pollInterval: TimeInterval) {
        let lower = claim - Self.claimTolerance(pollInterval: pollInterval)
        let upper: TimeInterval
        if aheadOfPresent {
            upper = .greatestFiniteMagnitude
        } else {
            upper = min(Self.confirmUpperBound(claim: claim, pollInterval: pollInterval),
                        (newest ?? claim) - Self.rawWindow)
        }
        syncRawGaps()
        var keptRaw: [SizeInfo] = []
        var keptGaps: [Bool] = []
        keptRaw.reserveCapacity(raw.count)
        keptGaps.reserveCapacity(rawGaps.count)
        for (i, sample) in raw.enumerated() {
            if sample.timestamp >= lower, sample.timestamp < upper { continue }
            keptRaw.append(sample)
            keptGaps.append(i < rawGaps.count ? rawGaps[i] : false)
        }
        raw = keptRaw
        rawGaps = keptGaps
        // whatever the claim left is gone with it; a reading appended at a
        // wrong time again sets the mark
        mayHoldFutureRaw = false
    }

    /// Removes everything stored after `t`: a clock that was set back took
    /// those entries with a time that never was.  The whole tier is filtered,
    /// not only its front: a wrong clock leaves readings out of time order,
    /// and a front scan stops at the first of them (decision 4539).
    private mutating func removeEntriesLaterThan(_ t: TimeInterval) {
        syncRawGaps()
        var keptRaw: [SizeInfo] = []
        var keptGaps: [Bool] = []
        keptRaw.reserveCapacity(raw.count)
        keptGaps.reserveCapacity(rawGaps.count)
        for (i, sample) in raw.enumerated() {
            if sample.timestamp > t { continue }
            keptRaw.append(sample)
            keptGaps.append(i < rawGaps.count ? rawGaps[i] : false)
        }
        raw = keptRaw
        rawGaps = keptGaps
        mayHoldFutureRaw = false
        bucketsMinute.removeAll { $0.start >= t }
        bucketsTenMinute.removeAll { $0.start >= t }
        bucketsHour.removeAll { $0.start >= t }
        // a reading the store has not confirmed either
        if let held = unconfirmed, held > t { unconfirmed = nil }
    }

    /// Clears the gap marks a version 1 file carries.  That version measured
    /// the spacing against a four-second poll interval whatever the volume
    /// was polled at, so a share polled every 30 seconds had every bucket
    /// marked; the marks are wrong and are cleared, the values stay.  A real
    /// gap still shows, because the chart sees the missing bucket.
    public mutating func clearGapMarks() {
        var marked = 0
        for cells in [bucketsMinute, bucketsTenMinute, bucketsHour] {
            marked += cells.count(where: { $0.hasGap })
        }
        gapCount = max(0, gapCount - marked)
        for i in bucketsMinute.indices { bucketsMinute[i].hasGap = false }
        for i in bucketsTenMinute.indices { bucketsTenMinute[i].hasGap = false }
        for i in bucketsHour.indices { bucketsHour[i].hasGap = false }
    }

    /// Marks the raw tier as one that may hold a reading a wrong clock left
    /// past the store's present, so the removal and the roll that have to look
    /// past the tier's front run for it (decision 4539).
    private mutating func noteFutureRaw(_ sample: SizeInfo, pollInterval: TimeInterval) {
        if sample.timestamp > (newest ?? sample.timestamp)
            + Self.forwardStep(pollInterval: pollInterval) {
            mayHoldFutureRaw = true
        }
    }

    /// Removes the readings a wrong clock left past `upperBound`.  After a
    /// reading that is an ordinary step — no claim held — the raw tier holds no
    /// reading later than the present by more than a forward step; a restart
    /// during a wrong clock used to leave the future readings in the tier for
    /// ever, and they stopped both the roll and the removal at the front of
    /// it, so the tier grew without a bound.
    private mutating func removeFutureRawSamples(upperBound: TimeInterval) {
        guard mayHoldFutureRaw else { return }
        mayHoldFutureRaw = false
        syncRawGaps()
        var keptRaw: [SizeInfo] = []
        var keptGaps: [Bool] = []
        keptRaw.reserveCapacity(raw.count)
        keptGaps.reserveCapacity(rawGaps.count)
        for (i, sample) in raw.enumerated() {
            if sample.timestamp > upperBound { continue }
            keptRaw.append(sample)
            keptGaps.append(i < rawGaps.count ? rawGaps[i] : false)
        }
        raw = keptRaw
        rawGaps = keptGaps
    }

    /// keeps the gap flags of the raw tier in step with the samples: a store
    /// built by merging two of them, or decoded from a file that has no flags,
    /// has none to give a rolled sample
    private mutating func syncRawGaps() {
        if rawGaps.count < raw.count {
            rawGaps.append(contentsOf: repeatElement(false, count: raw.count - rawGaps.count))
        } else if rawGaps.count > raw.count {
            rawGaps.removeLast(rawGaps.count - raw.count)
        }
    }

    /// Rolls the raw samples that have aged out of the raw window into
    /// buckets.  The aged ones are the front of the tier (samples arrive in
    /// time order) and at most one batch leaves per poll, so the work stays
    /// bounded at any poll interval.  Samples inside the raw window are never
    /// rolled: only the age puts them out, never the size of the tier.
    ///
    /// A tier a wrong clock left out of time order (a reading in the future,
    /// kept there while the claim stood) would stop the scan at the first
    /// young sample for ever, so while the tier may hold such a reading every
    /// aged sample is taken, in the same batch (decision 4539).
    private mutating func rollAgedRaw(now: TimeInterval) -> Int {
        guard !raw.isEmpty else { return 0 }
        let cutoff = now - Self.rawWindow
        let batch = Self.rawCap + Self.rawTrimSlack
        // Only the samples the age puts past the window leave: the count rule
        // that used to roll the whole tier once it passed the cap rolled the
        // samples inside the window too, the ones still being shown.  A clock
        // that stepped back a little leaves an older sample behind the stop
        // point of the scan, and the scan reaches it once the samples around
        // it have aged too.
        var cut = 0
        while cut < raw.count, raw[cut].timestamp < cutoff { cut += 1 }
        var aged: [SizeInfo]
        var agedGaps: [Bool]
        if cut > 0 {
            cut = min(cut, batch)
            syncRawGaps()
            aged = Array(raw.prefix(cut))
            agedGaps = Array(rawGaps.prefix(cut))
            raw.removeFirst(cut)
            rawGaps.removeFirst(cut)
        } else if mayHoldFutureRaw {
            // out of time order: the aged ones are not only the front
            syncRawGaps()
            var taken = 0
            aged = []
            agedGaps = []
            var keptRaw: [SizeInfo] = []
            var keptGaps: [Bool] = []
            keptRaw.reserveCapacity(raw.count)
            keptGaps.reserveCapacity(rawGaps.count)
            for (i, sample) in raw.enumerated() {
                if sample.timestamp < cutoff, taken < batch {
                    aged.append(sample)
                    agedGaps.append(i < rawGaps.count ? rawGaps[i] : false)
                    taken += 1
                } else {
                    keptRaw.append(sample)
                    keptGaps.append(i < rawGaps.count ? rawGaps[i] : false)
                }
            }
            guard taken > 0 else { return 0 }
            raw = keptRaw
            rawGaps = keptGaps
        } else {
            return 0
        }
        var opened = 0
        for (s, gapped) in zip(aged, agedGaps) {
            opened += routeToBucket(s, now: now, gapped: gapped)
        }
        return opened
    }

    /// summarises one sample into the bucket tier its age puts it in;
    /// returns how many bucket cells were opened
    private mutating func routeToBucket(_ sample: SizeInfo, now: TimeInterval,
                                        gapped: Bool) -> Int {
        // a sample later than the present never enters a bucket: a wrong clock
        // must not open a cell in the future, which every sample that follows
        // would then be older than
        guard sample.timestamp <= now else { return 0 }
        let age = now - sample.timestamp
        workCount += 1 // the visit
        var cells: [HistoryBucket]
        var width: TimeInterval
        if age < Self.minuteEnd {
            cells = bucketsMinute; width = Self.minuteWidth
        } else if age < Self.tenMinuteEnd {
            cells = bucketsTenMinute; width = Self.tenMinuteWidth
        } else if age <= Self.retention {
            cells = bucketsHour; width = Self.hourWidth
        } else {
            return 0 // older than everything kept: dropped
        }
        let r = Self.updateBucket(&cells, width: width, sample: sample, gapped: gapped)
        switch age {
        case ..<Self.minuteEnd: bucketsMinute = cells
        case ..<Self.tenMinuteEnd: bucketsTenMinute = cells
        default: bucketsHour = cells
        }
        if r.gapFlagged { gapCount += 1 }
        if r.opened > 0 { completedBuckets += 1 }
        return r.opened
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
                                     sample: SizeInfo, gapped: Bool) -> BucketUpdate {
        let cell = (sample.timestamp / width).rounded(.down) * width
        var result = BucketUpdate()
        if let last = cells.last {
            if last.start == cell {
                let hadGap = cells[cells.count - 1].hasGap
                cells[cells.count - 1].absorb(sample, gapped: gapped)
                result.gapFlagged = cells[cells.count - 1].hasGap && !hadGap
                return result
            }
            if last.start < cell {
                // a new cell: the bucket before it is complete
                cells.append(HistoryBucket(start: cell, width: width, sample: sample, gapped: gapped))
                result.opened = 1
                return result
            }
            // a cell older than the newest: find it (a clock moved backwards);
            // one that is missing is opened in order, not dropped — the sample
            // is the volume's history, and dropping it because the tier holds
            // a cell further ahead would lose everything after it
            if let found = cells.firstIndex(where: { $0.start == cell }) {
                let hadGap = cells[found].hasGap
                cells[found].absorb(sample, gapped: gapped)
                result.gapFlagged = cells[found].hasGap && !hadGap
                return result
            }
            let bucket = HistoryBucket(start: cell, width: width, sample: sample,
                                       gapped: gapped)
            if let index = cells.firstIndex(where: { $0.start > cell }) {
                cells.insert(bucket, at: index)
            } else {
                cells.append(bucket)
            }
            result.opened = 1
            return result
        }
        cells.append(HistoryBucket(start: cell, width: width, sample: sample, gapped: gapped))
        result.opened = 1
        return result
    }

    /// rolls 1-minute buckets whose age passed 24 hours into the 10-minute
    /// tier; returns how many bucket cells were opened
    private mutating func rollMinuteBuckets(now: TimeInterval) -> Int {
        roll(Self.rollTier(bucketsMinute, into: bucketsTenMinute,
                           width: Self.tenMinuteWidth, when: now - Self.minuteEnd),
             source: \.bucketsMinute, coarse: \.bucketsTenMinute)
    }

    /// rolls 10-minute buckets whose age passed 7 days into the 1-hour tier;
    /// returns how many bucket cells were opened
    private mutating func rollTenMinuteBuckets(now: TimeInterval) -> Int {
        roll(Self.rollTier(bucketsTenMinute, into: bucketsHour,
                           width: Self.hourWidth, when: now - Self.tenMinuteEnd),
             source: \.bucketsTenMinute, coarse: \.bucketsHour)
    }

    /// Puts a tier roll back and counts its work: a rolled bucket costs a
    /// removal and a fold, an opened cell one visit.
    private mutating func roll(_ r: Roll,
                               source: WritableKeyPath<VolumeHistory, [HistoryBucket]>,
                               coarse: WritableKeyPath<VolumeHistory, [HistoryBucket]>) -> Int
    {
        guard r.rolled > 0 else { return 0 }
        self[keyPath: source] = r.kept
        self[keyPath: coarse] = r.coarse
        workCount += 2 * r.rolled + r.opened + r.placed
        completedBuckets += r.opened
        if r.gapFlagged { gapCount += 1 }
        return r.opened
    }

    /// One roll, for both tiers: moves the buckets of `cells` whose cell ended
    /// before `when` into the coarser tier `coarse`.  The coarse bucket is
    /// built from the *whole* aged bucket, so its maximum and the time of its
    /// minimum survive the roll and are not lost with it.
    private static func rollTier(_ cells: [HistoryBucket], into coarse: [HistoryBucket],
                                 width: TimeInterval, when: TimeInterval) -> Roll
    {
        var cells = cells          // copy on write: nothing is copied while no bucket ages
        var coarse = coarse
        var result = Roll()
        // buckets the coarse tier has already moved past: a clock that jumped,
        // or samples that aged straight past the coarser tier.  They are
        // placed in order at the end, not dropped: their data is the history.
        var late: [HistoryBucket] = []
        while let first = cells.first, first.start + first.width <= when {
            let aged = cells.removeFirst()
            result.rolled += 1
            let cell = (aged.start / width).rounded(.down) * width
            if let last = coarse.last, last.start == cell {
                let hadGap = coarse[coarse.count - 1].hasGap
                coarse[coarse.count - 1].merge(aged)
                if coarse[coarse.count - 1].hasGap && !hadGap { result.gapFlagged = true }
            } else if let last = coarse.last, last.start > cell {
                late.append(HistoryBucket(coarsened: aged, start: cell, width: width))
            } else {
                coarse.append(HistoryBucket(coarsened: aged, start: cell, width: width))
                result.opened += 1
            }
        }
        if !late.isEmpty {
            coarse = Self.placedInOrder(late, into: coarse)
            result.placed += late.count
        }
        result.kept = cells
        result.coarse = coarse
        return result
    }

    /// Puts buckets whose cell is older than the coarse tier's last cell into
    /// order, merging one that lands on a cell the tier already holds.  A
    /// bucket is only ever placed here out of the order the roll made it in
    /// when a clock jumped or samples aged straight past the coarser tier;
    /// dropping it would lose the volume's history.
    private static func placedInOrder(_ buckets: [HistoryBucket],
                                      into cells: [HistoryBucket]) -> [HistoryBucket] {
        var out = cells
        for bucket in buckets {
            if let index = out.firstIndex(where: { $0.start == bucket.start && $0.width == bucket.width }) {
                var merged = out[index]
                merged.merge(bucket)
                out[index] = merged
            } else if let index = out.firstIndex(where: { $0.start > bucket.start }) {
                out.insert(bucket, at: index)
            } else {
                out.append(bucket)
            }
        }
        return out
    }

    /// What one tier roll did.
    private struct Roll {
        var kept: [HistoryBucket] = []
        var coarse: [HistoryBucket] = []
        /// buckets that left the tier
        var rolled = 0
        /// coarse bucket cells opened
        var opened = 0
        /// buckets placed behind the coarse tier's last cell
        var placed = 0
        var gapFlagged = false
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
        // a sample the store has not taken as its own time yet (a clock that
        // jumped ahead and has not been confirmed) is not plotted: it sits
        // past the right edge of every range
        for sample in raw where sample.timestamp >= windowStart && sample.timestamp <= now {
            out.append(HistoryEntry(size: sample,
                                    expectedSpacing: pollInterval,
                                    hasGap: false))
        }
        out.sort { $0.size.timestamp < $1.size.timestamp }
        return out
    }
}