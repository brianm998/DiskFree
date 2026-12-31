import Testing
import Foundation
import SwiftUI
@testable import DiskFree

final class ProbeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    func hit() { lock.lock(); n += 1; lock.unlock() }
    func unhit() { lock.lock(); n -= 1; lock.unlock() }
    func set(_ v: Int) { lock.lock(); n = v; lock.unlock() }
}

@MainActor
struct ViewModelPollingTests {
    func nv() -> NetworkVolume {
        NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p", localMount: "/Volumes/t", type: "smbfs")
    }

    func makeModel(counter: ProbeCounter) async -> ViewModel {
        let vm = ViewModel()
        vm.persistsToDisk = false
        vm.networkPollIntervalOverride = 0
        let v = nv()
        await vm.manager.setProbeOverride({ _, ts in
            counter.hit()
            Thread.sleep(forTimeInterval: 0.01)
            return SizeInfo(importantCapacity: 1, opportunisticCapacity: 1, totalCapacity: 2, timestamp: ts)
        })
        await vm.manager.setOverrides(mountListing: { [v] }, networkSize: nil)
        return vm
    }

    func waitUntil(timeout: TimeInterval = 10, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() >= deadline {
                Issue.record("waitUntil timed out after \(timeout) s")
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @Test func stopPollingStopsNetworkLoop() async throws {
        let counter = ProbeCounter()
        let vm = await makeModel(counter: counter)
        vm.listNetworkVolumes()
        await waitUntil { counter.count >= 3 }
        #expect(counter.count >= 3)
        await vm.stopPollingAndWait() // joins any in-flight poll
        let after = counter.count
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(counter.count == after)
    }

    @Test func secondListNetworkVolumesStartsNoSecondLoop() async throws {
        let counter = ProbeCounter()
        let vm = await makeModel(counter: counter)
        let active = ProbeCounter(), maxActive = ProbeCounter()
        let v = nv()
        // a single loop never has two mount listings in flight at once
        await vm.manager.setOverrides(mountListing: { [v] in
            active.hit()
            let now = active.count
            if now > maxActive.count { maxActive.set(now) }
            try await Task.sleep(nanoseconds: 20_000_000)
            active.unhit()
            return [v]
        }, networkSize: nil)
        vm.listNetworkVolumes()
        vm.listNetworkVolumes()
        await waitUntil { counter.count >= 5 }
        await vm.stopPollingAndWait()
        #expect(counter.count >= 5)
        #expect(maxActive.count == 1)
    }
}

/// Merging the mounted network shares into the view models, by mount path.
@MainActor
struct NetworkVolumeReconcileTests {
    func makeModel() -> ViewModel {
        let vm = ViewModel()
        vm.persistsToDisk = false
        return vm
    }

    func nv(user: String, mount: String = "/mnt/x") -> NetworkVolume {
        NetworkVolume(username: user, remoteHost: "h", remotePath: "/p", localMount: mount, type: "smbfs")
    }

    func sizes(freeGB: Int, at seconds: TimeInterval) -> [SizeInfo] {
        let gb = 1_000_000_000
        return [SizeInfo(importantCapacity: freeGB*gb, opportunisticCapacity: freeGB*gb,
                         totalCapacity: 1000*gb, timestamp: seconds)]
    }

    /// The username the first network view model was made with.
    func user(of vm: VolumeViewModel) -> String? {
        guard case .network(let v) = vm.volume else { return nil }
        return v.username
    }

    /// A share remounted with another user is the same share: one view model,
    /// the same id, and the new user.  Matching on the whole volume instead of
    /// the key appends a second row that shows the same records.
    @Test func remountWithAnotherUserKeepsTheSameVolumeModel() {
        let vm = makeModel()
        vm.reconcileNetworkVolumes(with: [nv(user: "a")], records: ["/mnt/x": sizes(freeGB: 100, at: 1)])
        let first = vm.networkVolumes.first
        #expect(first?.id != nil)

        vm.reconcileNetworkVolumes(with: [nv(user: "b")], records: ["/mnt/x": sizes(freeGB: 200, at: 2)])

        #expect(vm.networkVolumes.count == 1)
        #expect(vm.networkVolumes.first?.id == first?.id)
        #expect(user(of: vm.networkVolumes[0]) == "b")
        // the records of the remounted share reach the kept view model
        #expect(vm.networkVolumes[0].sizes.count == 1)
        #expect(vm.networkVolumes[0].sizes.last?.gigsFree == 200)
    }

    /// An ordinary poll leaves the volume alone, so no view is invalidated.
    @Test func anOrdinaryPollKeepsTheSameVolume() {
        let vm = makeModel()
        vm.reconcileNetworkVolumes(with: [nv(user: "a")], records: [:])
        let volume = vm.networkVolumes[0].volume
        vm.reconcileNetworkVolumes(with: [nv(user: "a")], records: [:])
        #expect(vm.networkVolumes.count == 1)
        #expect(vm.networkVolumes[0].volume == volume)
    }

    /// A share the user deselected stays deselected across a remount: the kept
    /// view model is the one the Settings list is bound to.
    @Test func deselectedShareStaysDeselectedAfterARemount() {
        let vm = makeModel()
        vm.preferences.networkVolumesHidden.insert("/mnt/x")
        vm.reconcileNetworkVolumes(with: [nv(user: "a")], records: [:])
        #expect(vm.networkVolumes.count == 1)
        #expect(vm.networkVolumes[0].isSelected == false)

        vm.reconcileNetworkVolumes(with: [nv(user: "b")], records: [:])

        #expect(vm.networkVolumes.count == 1)
        #expect(vm.networkVolumes[0].isSelected == false)
    }

    /// Two shares mounted at different paths are two rows.
    @Test func sharesAtDifferentPathsAreTwoVolumeModels() {
        let vm = makeModel()
        let a = nv(user: "a", mount: "/mnt/a")
        let b = nv(user: "b", mount: "/mnt/b")
        vm.reconcileNetworkVolumes(with: [a, b], records: [:])
        #expect(vm.networkVolumes.count == 2)
        #expect(Set(vm.networkVolumes.map(\.volume.key)) == ["/mnt/a", "/mnt/b"])
        // and again, unchanged
        vm.reconcileNetworkVolumes(with: [a, b], records: [:])
        #expect(vm.networkVolumes.count == 2)
    }
}

/// The chart's Y axis when there is nothing to plot, and when there is.
@MainActor
struct ChartRangeTests {
    func vol(_ name: String) -> LocalVolume {
        LocalVolume(name: name, mountPoint: "/Volumes/\(name)", userVisibleMountPoint: "/Volumes/\(name)",
                    isInternal: false, isEjectable: true, uuid: "UUID-\(name)")
    }

    func size(freeGB: Int, totalGB: Int, at seconds: TimeInterval) -> SizeInfo {
        let gb = 1_000_000_000
        return SizeInfo(importantCapacity: freeGB*gb, opportunisticCapacity: freeGB*gb,
                        totalCapacity: totalGB*gb, timestamp: seconds)
    }

    /// A fresh model with no polling of any kind, so nothing discovers volumes.
    func makeModel() -> ViewModel {
        let vm = ViewModel()
        vm.persistsToDisk = false
        return vm
    }

    /// A selected, mounted volume with `count` samples 60 s apart, all with the
    /// same free space (so any plotted subset gives the same min and max).
    func volume(_ name: String, freeGB: Int, totalGB: Int, count: Int = 3) -> VolumeViewModel {
        let vm = VolumeViewModel(volume: .local(vol(name)), color: .purple, preferences: Preferences())
        let samples = (0..<count).map { size(freeGB: freeGB, totalGB: totalGB, at: 1_000 + Double($0)*60) }
        vm.sizes = samples
        if !samples.isEmpty { vm.history = VolumeHistory.seeded(with: samples, pollInterval: 60) }
        vm.lastSize = vm.sizes.last
        return vm
    }

    @Test func noVolumesGivesEmptyChartRange() {
        let vm = makeModel()
        #expect(vm.localVolumes.isEmpty)
        #expect(vm.chartRange(showFree: true, showUsed: true) == ViewModel.emptyChartRange)
        #expect(vm.chartRange(showFree: true, showUsed: true) == 0...100)
    }

    @Test func unselectedVolumeGivesEmptyChartRange() {
        let vm = makeModel()
        let v = volume("A", freeGB: 500, totalGB: 1000)
        v.isSelected = false
        vm.localVolumes = [v]
        #expect(vm.chartRange(showFree: true, showUsed: false) == 0...100)
        v.isSelected = true
        vm.localVolumes = [v]
        // A: min 480, max 500.  Buffer: (500-480)/8 = 2
        #expect(vm.chartRange(showFree: true, showUsed: false) == 478...502)
    }

    @Test func bothFlagsOffGivesEmptyChartRange() {
        let vm = makeModel()
        vm.localVolumes = [volume("A", freeGB: 500, totalGB: 1000)]
        #expect(vm.chartRange(showFree: false, showUsed: false) == 0...100)
    }

    @Test func selectedVolumeWithoutSamplesDoesNotAffectTheRange() {
        let vm = makeModel()
        let withSamples = volume("A", freeGB: 500, totalGB: 1000)
        let empty = volume("B", freeGB: 10, totalGB: 100, count: 0)
        #expect(empty.chartSizes.isEmpty)
        vm.localVolumes = [withSamples, empty]
        // same as A alone: the volume with no samples is not plotted
        #expect(vm.chartRange(showFree: true, showUsed: false) == 478...502)
    }

    @Test func zeroFreeSpaceStillGivesARangeWithHeight() {
        let vm = makeModel()
        vm.localVolumes = [volume("A", freeGB: 0, totalGB: 100)]
        let range = vm.chartRange(showFree: true, showUsed: false)
        #expect(range.lowerBound < range.upperBound)
        #expect(range == 0...1)
    }

    /// Pins the axis for two ordinary volumes: what the chart showed before the
    /// empty-range handling was added, so normal charts are unaffected.
    @Test func twoOrdinaryVolumesKeepTheirRange() {
        let vm = makeModel()
        vm.localVolumes = [volume("A", freeGB: 500, totalGB: 1000),
                           volume("B", freeGB: 600, totalGB: 1000)]
        // A: min 480, max 500.  B: min 580, max 600.  Buffer: (600-480)/8 = 15
        #expect(vm.chartRange(showFree: true, showUsed: false) == 465...615)
    }
}
