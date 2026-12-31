import SwiftUI
import Combine


@Observable
class VolumeViewModel: Identifiable,
                       Hashable,
                       CustomStringConvertible,
                       Comparable
{
    var volume: VolumeType
    var lastSize: SizeInfo? 
    public var isSelected = true
    /// false while the volume is unplugged; its history is kept for when it returns
    var isMounted = true
    var lineColor: Color
    var chartFreeLineText: String {
        if self.sizes.count > 1 {
            let new = self.sizes[self.sizes.count-1]
            
            return "\(new.freeSizeInt)"
            
        } else if let lastSize = self.lastSize {
            return "\(lastSize.freeSizeInt)"
        } else {
            return ""
        }
    }

    var isInternal: Bool {
        switch volume {
        case .local(let volume):
            return volume.isInternal 
        case .network(_):
            return false
        }
    }
    
    var isNetwork: Bool {
        switch volume {
        case .local(_):
            return false
        case .network(_):
            return true
        }
    }
    
    static func < (lhs: VolumeViewModel, rhs: VolumeViewModel) -> Bool {
        lhs.volume < rhs.volume
    }
  
    var isMostEmpty = false
    var isMostFull = false

    /// low-space thresholds, pushed from ViewModel.preferences whenever they change
    var lowSpaceWarningThresholdGigs: UInt
    var lowSpaceErrorThresholdGigs: UInt
    
    enum Direction {
        case up
        case down
        case equal
    }
    
    public var sizes: [SizeInfo] = [] {
        didSet { recomputeCaches() }
    }

    /// maximum number of points plotted per line
    static let chartPointCap = 150

    /// One plotted point.  `segment` increments across gaps so lines aren't
    /// drawn through time the app wasn't sampling.
    struct ChartPoint: Equatable, Identifiable {
        let size: SizeInfo
        let segment: Int
        var id: TimeInterval { size.timestamp }
        var date: Date { Date(timeIntervalSince1970: size.timestamp) }
        var gigsFree: UInt { size.gigsFree }
        var gigsUsed: UInt { size.gigsUsed }
    }

    /// How fast free space is changing right now.  `nil` means there is no
    /// meaningful recent rate, and the legend shows nothing.
    struct ChangeRate: Equatable {
        let direction: Direction
        /// bytes per second, in decimal units, always positive
        let bytesPerSecond: Double

        /// The number and its unit, chosen together so they cannot disagree.
        /// Decimal units, the way Finder counts sizes (task 866).
        var numberAndUnit: (number: String, unit: String) {
            if bytesPerSecond >= Self.oneGigaPerSecond {
                return (String(format: "%.1f", bytesPerSecond / Self.oneGigaPerSecond), "GB/s")
            }
            return (String(format: "%.0f", bytesPerSecond / Self.oneMegaPerSecond), "MB/s")
        }

        static let oneMegaPerSecond: Double = 1_000_000
        static let oneGigaPerSecond: Double = 1_000_000_000
    }

    /// Rates at or below this are not shown: it was 1024 KB/s before decimal
    /// units, about 1 MB/s, so the legend keeps its present threshold.
    static let minimumDisplayedRateBytesPerSecond: Double = 1_000_000

    /// The time between two consecutive samples reads as a gap — the app was
    /// not sampling — when it is more than 3 poll intervals, and (when there
    /// is a previous spacing) more than 3 times that one, so a change of poll
    /// cadence is not a gap.  Decision 4512; the chart line uses the same rule.
    static func isGap(_ spacing: TimeInterval, previousSpacing: TimeInterval?,
                      pollInterval: TimeInterval) -> Bool {
        spacing > pollInterval * 3 && spacing > (previousSpacing ?? 0) * 3
    }

    /// The current rate of change of free space, or nil when there is no
    /// meaningful recent one: fewer than two samples, no pair of samples that
    /// does not span a gap, equal timestamps, or a rate at or below the display
    /// threshold.  When the last three samples are contiguous the rate is taken
    /// over the two-samples-back window, which smooths jitter.
    static func currentChangeRate(_ sizes: [SizeInfo], pollInterval: TimeInterval) -> ChangeRate? {
        guard sizes.count >= 2, let new = sizes.last else { return nil }

        // spacing of the last pair, then of the pair before it, then before that
        let lastSpacing = new.timestamp - sizes[sizes.count - 2].timestamp
        let prevSpacing: TimeInterval? = sizes.count >= 3
            ? sizes[sizes.count - 2].timestamp - sizes[sizes.count - 3].timestamp
            : nil
        let beforePrevSpacing: TimeInterval? = sizes.count >= 4
            ? sizes[sizes.count - 3].timestamp - sizes[sizes.count - 4].timestamp
            : nil

        // the two-samples-back window, but only when it is one continuous stretch
        var compared: SizeInfo?
        if sizes.count >= 3, let olderSpacing = prevSpacing,
           !Self.isGap(lastSpacing, previousSpacing: olderSpacing, pollInterval: pollInterval),
           !Self.isGap(olderSpacing, previousSpacing: beforePrevSpacing, pollInterval: pollInterval) {
            compared = sizes[sizes.count - 3]
        } else if !Self.isGap(lastSpacing, previousSpacing: prevSpacing, pollInterval: pollInterval) {
            compared = sizes[sizes.count - 2]
        }
        guard let old = compared else { return nil }

        let timeDiff = new.timestamp - old.timestamp
        guard timeDiff > 0 else { return nil }

        // bytes, not freeSize_k, which truncates
        let change = new.importantCapacity - old.importantCapacity
        let rate = abs(Double(change)) / timeDiff
        guard rate > Self.minimumDisplayedRateBytesPerSecond else { return nil }

        let direction: Direction = change > 0 ? .up : (change < 0 ? .down : .equal)
        return ChangeRate(direction: direction, bytesPerSecond: rate)
    }

    /// The rate shown beside this volume, or nil for nothing
    var changeRate: ChangeRate? {
        Self.currentChangeRate(sizes, pollInterval: pollIntervalSeconds)
    }

    /// the width of the chart's time range (preferences.historyRange,
    /// decision 4528)
    var rangeSeconds: TimeInterval = 3600 {
        didSet { if rangeSeconds != oldValue { recomputeCaches() } }
    }
    /// seconds between samples; a gap of more than 3 of these splits the line
    var pollIntervalSeconds: TimeInterval = 4 {
        didSet { if pollIntervalSeconds != oldValue { recomputeCaches() } }
    }

    /// the tiered, bounded history of this volume (decision 4528); the chart
    /// draws its points from it, `sizes` stays the recent raw tail
    var history = VolumeHistory() {
        didSet { recomputeCaches() }
    }

    /// Time-bucketed copy of the history: the entry with the lowest free
    /// space of every *completed* display bucket (the still-open bucket is
    /// left out, task 856), so it only changes when a bucket completes.
    private(set) var chartSizes: [ChartPoint] = []

    private(set) var cachedMaxUsed: UInt = 0
    private(set) var cachedMaxFree: UInt = 0
    private(set) var cachedMinUsed: UInt = 0
    private(set) var cachedMinFree: UInt = 0

    /// What the chart was last computed from: recomputing is skipped while
    /// none of these changed, so a poll that adds no completed bucket and
    /// no display bucket boundary does no chart work (task 856).
    private struct ChartGuard: Equatable {
        let range: TimeInterval
        let poll: TimeInterval
        let completed: Int
        let gaps: Int
        let displayBucket: Double
    }
    private var chartGuard: ChartGuard?

    /// Turns the visible entries of a history into plotted points: the entry
    /// with the lowest free space of every *completed* display bucket, at
    /// most `cap` points.  The line breaks across a gap: between raw samples
    /// the rule of decision 4512 (more than three poll intervals and three
    /// times the previous spacing), between bucket summaries a span wider
    /// than 1.5 bucket widths (a whole missing bucket: the app was not
    /// running), and at any entry flagged with a gap.
    static func chartPoints(_ entries: [HistoryEntry], range: TimeInterval,
                            pollInterval: TimeInterval, cap: Int) -> [ChartPoint] {
        guard let first = entries.first else { return [] }
        let width = max(range / Double(max(cap, 1)), 1)

        var out: [ChartPoint] = [ChartPoint(size: first.size, segment: 0)]
        var segment = 0
        var pendingMin = entries[0]   // lowest free space seen in pendingBucket
        var pendingBucket = (first.size.timestamp / width).rounded(.down)
        var prev = entries[0]
        var prevSpacing: TimeInterval?
        for e in entries.dropFirst() {
            let spacing = e.size.timestamp - prev.size.timestamp
            let rawPair = prev.expectedSpacing <= pollInterval
                && e.expectedSpacing <= pollInterval
            let gap: Bool
            if rawPair {
                // the rule of decision 4512, the same one the legend uses
                gap = Self.isGap(spacing, previousSpacing: prevSpacing,
                                 pollInterval: pollInterval)
            } else {
                gap = spacing > 1.5 * max(prev.expectedSpacing, e.expectedSpacing)
            }
            prevSpacing = spacing
            prev = e
            let bucket = (e.size.timestamp / width).rounded(.down)
            if bucket != pendingBucket {
                // pendingBucket completed; its lowest-free entry is plotted
                // with the segment it ended on.  The gap between the two sits
                // between them: the break applies to e and what follows.
                if out.last?.id != pendingMin.size.timestamp {
                    out.append(ChartPoint(size: pendingMin.size, segment: segment))
                }
                pendingBucket = bucket
                pendingMin = e
                if gap || e.hasGap { segment += 1 }
            } else {
                if gap || e.hasGap { segment += 1 }
                if e.size.importantCapacity < pendingMin.size.importantCapacity {
                    pendingMin = e
                }
            }
        }
        // `pendingMin` sits in the open bucket: not plotted
        if out.count > cap { out.removeFirst(out.count - cap) }
        return out
    }

    private func recomputeCaches() {
        let width = max(rangeSeconds / Double(max(Self.chartPointCap, 1)), 1)
        // "now" for the chart is the time of the last reading, not the store's
        // present: a clock that jumped ahead holds the present still for an
        // hour, and the chart stood still for all of it (decision 4539)
        let now = history.lastReadingTime ?? 0
        let guardKey = ChartGuard(range: rangeSeconds, poll: pollIntervalSeconds,
                                  completed: history.completedBuckets,
                                  gaps: history.gapCount,
                                  displayBucket: (now / width).rounded(.down))
        guard guardKey != chartGuard else { return }
        chartGuard = guardKey
        let entries = history.chartEntries(range: rangeSeconds, now: now,
                                           pollInterval: pollIntervalSeconds)
        let points = Self.chartPoints(entries, range: rangeSeconds,
                                      pollInterval: pollIntervalSeconds,
                                      cap: Self.chartPointCap)
        if points != chartSizes { chartSizes = points }
        var maxUsed: UInt = 0, maxFree: UInt = 0
        var minUsed = UInt.max, minFree: UInt = 8000000
        for p in points {
            let used = p.gigsUsed, free = p.gigsFree
            if used > maxUsed { maxUsed = used }
            if free > maxFree { maxFree = free }
            if used < minUsed { minUsed = used }
            if free < minFree { minFree = free }
        }
        let newMinUsed = points.isEmpty ? 0 : minUsed
        let newMinFree = points.isEmpty ? 0 : minFree
        if maxUsed != cachedMaxUsed { cachedMaxUsed = maxUsed }
        if maxFree != cachedMaxFree { cachedMaxFree = maxFree }
        if newMinUsed != cachedMinUsed { cachedMinUsed = newMinUsed }
        if newMinFree != cachedMinFree { cachedMinFree = newMinFree }
    }
    
    var id = UUID()

    func hash(into hasher: inout Hasher) {
        hasher.combine(self.volume)
    }

    func lastFreeSize() -> UInt {
        self.lastSize?.freeSize_k ?? 0
    }

    // between zero and one
    // zero is totally empty
    // one is totally full
    var amountFull: Double? {
        if let lastSize {
            let total = lastSize.totalCapacity
            let free = lastSize.importantCapacity
            return Double(total-free)/Double(total)
        }
        return nil
    }
    
    // between zero and one
    // zero is totally full
    // one is totally empty
    var amountEmpty: Double? {
        if let lastSize {
            let total = lastSize.totalCapacity
            let free = lastSize.importantCapacity
            return Double(free)/Double(total)
        }
        return nil
    }
    
    var description: String {
        "\(volume.name) \(chartFreeLineText)"
    }

    var weightAdjustedColor: Color {
        if showLowSpaceError {
            return .red
        } else if showLowSpaceWarning {
            return .yellow
        } else {
            return lineColor 
        }
    }

    static func == (lhs: VolumeViewModel, rhs: VolumeViewModel) -> Bool {
        lhs.volume == rhs.volume
    }

  public convenience init(volume: NetworkVolume, color: Color, preferences: Preferences) {
        self.init(volume: .network(volume), color: color, preferences: preferences)
    }

  public convenience init(volume: LocalVolume, color: Color, preferences: Preferences) {
        self.init(volume: .local(volume), color: color, preferences: preferences)
    }
    
    public convenience init(volume: VolumeType, color: Color, preferences: Preferences) {
        self.init(volume: volume, color: color,
                  lowSpaceWarningThresholdGigs: preferences.lowSpaceWarningThresholdGigs,
                  lowSpaceErrorThresholdGigs: preferences.lowSpaceErrorThresholdGigs)
        self.rangeSeconds = preferences.historyRange.seconds
        switch volume {
        case .network:
            self.pollIntervalSeconds = TimeInterval(ViewModel.effectiveNetworkInterval(preferences.networkPollIntervalSeconds))
        case .local:
            self.pollIntervalSeconds = TimeInterval(ViewModel.effectiveLocalInterval(preferences.localPollIntervalSeconds))
        }
    }

    public init(volume: VolumeType, color: Color,
                lowSpaceWarningThresholdGigs: UInt, lowSpaceErrorThresholdGigs: UInt) {
        self.volume = volume
        self.lineColor = color
        self.lowSpaceWarningThresholdGigs = lowSpaceWarningThresholdGigs
        self.lowSpaceErrorThresholdGigs = lowSpaceErrorThresholdGigs
    }

    public var showLowSpaceWarning: Bool {
        isBelow(gigs: self.lowSpaceWarningThresholdGigs)
    }
    
    public var showLowSpaceError: Bool {
        isBelow(gigs: self.lowSpaceErrorThresholdGigs)
    }
    
    public func isBelow(gigs: UInt) -> Bool {
        if let lastSize {
            return lastSize.gigsFree < gigs
        }
        return false            // don't want to create false positives
    }

    // make these published values that change when sizes do
    public var maxUsedGigs: UInt { cachedMaxUsed }
    public var maxFreeGigs: UInt { cachedMaxFree }
    public var minUsedGigs: UInt { cachedMinUsed }
    public var minFreeGigs: UInt { cachedMinFree }

    var chartUsedLineText: String {
        if let lastSize = self.lastSize {
            return "\(self.volume.name) - \(lastSize.usedSizeInt) used"
        } else {
            return self.volume.name
        }
    }
    
    public func maxGigs(showFree: Bool, showUsed: Bool) -> UInt {
        if showFree {
            if showUsed {
                return max(maxFreeGigs, maxUsedGigs)
            } else {
                return maxFreeGigs
            }
        } else {
            if showUsed {
                return maxUsedGigs
            } else {
                return 0
            }
        }
    }

    public func minGigs(showFree: Bool, showUsed: Bool) -> UInt {
        var ret: UInt = 0
        if showFree {
            if showUsed {
                ret = min(minFreeGigs, minUsedGigs)
            } else {
                ret = minFreeGigs
            }
        } else {
            if showUsed {
                ret = minUsedGigs
            } else {
                ret = 0
            }
        }

        // give some space at the bottom of the graph
        if ret > 50 {
            ret -= 20
        }

        return ret
    }

    public var helpText: String {
        var ret =  ""
        var volumeType = "External"

        if self.isNetwork {
            volumeType = "Network"
        } else if self.isInternal {
            volumeType = "Internal"
        }

        var lastSizeStr = ""
        
        if let lastSize = self.lastSize { lastSizeStr = "\(lastSize.totalSize) " }

        let readOnly = volume.isReadOnly ? " (read-only)" : ""
        return "\(lastSizeStr)\(volumeType) Volume \(volume.name)\(readOnly)\n is mounted on \(volume.mountPath)"
    }
}

