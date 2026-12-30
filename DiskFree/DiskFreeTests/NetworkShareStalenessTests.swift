import Testing
import Foundation
@testable import DiskFree

/// A share that stops answering is shown as not connected after
/// `ViewModel.networkShareMissLimit` consecutive polls without a sample, and
/// comes straight back on the first good one.  Only failed probes count:
/// absence from the mount listing (an idle automounted share) is not evidence.
struct NetworkShareMissCountingTests {
    static func nv(_ mount: String = "/mnt/a") -> NetworkVolume {
        NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p", localMount: mount, type: "smbfs")
    }
    static func size(_ ts: TimeInterval) -> SizeInfo {
        SizeInfo(importantCapacity: 1, opportunisticCapacity: 1, totalCapacity: 2, timestamp: ts)
    }

    @Test func goodSampleClearsMisses() async throws {
        let m = Manager()
        let answering = Locked(false)
        await m.setProbeOverride({ _, ts in answering.value ? Self.size(ts) : nil })
        await m.setOverrides(mountListing: { [Self.nv()] }, networkSize: nil)
        _ = try await m.recordNetworkVolumeSizes()
        #expect(await m.networkShareMisses()["/mnt/a"] == 1)
        answering.value = true
        _ = try await m.recordNetworkVolumeSizes()
        #expect(await m.networkShareMisses()["/mnt/a"] == nil)
    }

    // A probe that timed out, or is still in flight, is a poll without a
    // sample; and no second probe is started for the mount (decision 0139).
    @Test func timedOutProbeCountsAsOneMissAndNoSecondProbeStarts() async throws {
        let entered = ProbeCounter()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let m = Manager()
        await m.setProbeOverride({ _, _ in
            entered.hit()
            release.wait()
            return Self.size(0)
        }, timeout: 0.2)
        await m.setOverrides(mountListing: { [Self.nv()] }, networkSize: nil)
        _ = try await m.recordNetworkVolumeSizes()
        #expect(await m.networkShareMisses()["/mnt/a"] == 1)
        _ = try await m.recordNetworkVolumeSizes()
        #expect(await m.networkShareMisses()["/mnt/a"] == 2)
        #expect(entered.count == 1) // the second poll hit the in-flight refusal
    }

    @Test func forgottenShareLosesItsMissCount() async throws {
        let m = Manager()
        let t0 = Locked(Date())
        await m.setClock { t0.value }
        await m.setProbeOverride({ _, _ in nil })
        await m.setOverrides(mountListing: { [Self.nv()] }, networkSize: nil)
        _ = try await m.recordNetworkVolumeSizes()
        #expect(await m.networkShareMisses()["/mnt/a"] == 1)
        await m.setOverrides(mountListing: { [] }, networkSize: nil)
        t0.value = t0.value.addingTimeInterval(Manager.knownShareExpiry + 60)
        _ = try await m.recordNetworkVolumeSizes()
        #expect(await m.knownShareMounts.isEmpty)
        #expect(await m.networkShareMisses().isEmpty)
    }
}

@MainActor
struct NetworkShareStalenessTests {
    nonisolated static func nv(_ mount: String = "/mnt/a") -> NetworkVolume {
        NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p", localMount: mount, type: "smbfs")
    }
    nonisolated static func size(_ ts: TimeInterval) -> SizeInfo {
        SizeInfo(importantCapacity: 100, opportunisticCapacity: 100, totalCapacity: 200, timestamp: ts)
    }

    /// A fresh model with no polling of any kind; tests drive one poll at a
    /// time through `networkPollOnce` or `reconcileNetworkShares` directly.
    func makeModel() -> ViewModel {
        let vm = ViewModel(preferenceLoader: { nil })
        vm.persistsToDisk = false
        return vm
    }

    @Test func singleMissStaysConnectedAndLimitMissesDisconnect() {
        let vm = makeModel()
        let share = Self.nv()
        vm.reconcileNetworkVolumes(with: [share], records: [:])
        let v = vm.networkVolumes[0]
        #expect(v.isMounted)
        vm.reconcileNetworkShares([share],
                                  missedPolls: [share.localMount: ViewModel.networkShareMissLimit - 1])
        #expect(v.isMounted)
        vm.reconcileNetworkShares([share],
                                  missedPolls: [share.localMount: ViewModel.networkShareMissLimit])
        #expect(!v.isMounted)
        // the first poll with a sample brings it straight back
        vm.reconcileNetworkShares([share])
        #expect(v.isMounted)
    }

    @Test func reconnectKeepsHistoryAndSelection() {
        let vm = makeModel()
        let share = Self.nv()
        vm.reconcileNetworkVolumes(with: [share],
                                   records: [share.localMount: [Self.size(1), Self.size(2)]])
        let v = vm.networkVolumes[0]
        v.isSelected = false
        vm.reconcileNetworkShares([share],
                                  missedPolls: [share.localMount: ViewModel.networkShareMissLimit])
        #expect(!v.isMounted)
        #expect(v.sizes.count == 2) // no sample: the history is kept
        // the first poll with a sample: same view model, history plus the new
        // sample, selection untouched
        vm.reconcileNetworkShares([share])
        vm.reconcileNetworkVolumes(with: [share],
                                   records: [share.localMount: [Self.size(1), Self.size(2), Self.size(3)]])
        #expect(v.isMounted)
        #expect(vm.networkVolumes[0] === v)
        #expect(v.sizes.count == 3)
        #expect(v.isSelected == false)
    }

    // An idle automounted share vanishes from the mount table when idle and
    // still works: absence from the listing is not a disconnect.
    @Test func idleAutomountMissingFromListingButAnsweringStaysConnected() async throws {
        let vm = makeModel()
        let share = Self.nv()
        let listings = Listings([[share], []])
        await vm.manager.setOverrides(mountListing: { await listings.next() },
                                      networkSize: { _, ts in Self.size(ts) })
        _ = await vm.networkPollOnce()
        _ = await vm.networkPollOnce()
        #expect(vm.networkVolumes.count == 1)
        #expect(vm.networkVolumes[0].isMounted)
        #expect(vm.networkVolumes[0].sizes.count == 2)
    }

    @Test func expiredShareLeavesTheList() async throws {
        let vm = makeModel()
        let share = Self.nv()
        let t0 = Locked(Date())
        await vm.manager.setClock { t0.value }
        let listings = Listings([[share], []])
        await vm.manager.setOverrides(mountListing: { await listings.next() },
                                      networkSize: { _, ts in Self.size(ts) })
        _ = await vm.networkPollOnce()
        #expect(vm.networkVolumes.count == 1)
        t0.value = t0.value.addingTimeInterval(Manager.knownShareExpiry + 60)
        _ = await vm.networkPollOnce()
        #expect(vm.networkVolumes.isEmpty)
        #expect(vm.allVolumes.isEmpty)
    }

    @Test func returningShareFollowsTheStoredHiddenChoice() async throws {
        let vm = makeModel()
        let share = Self.nv()
        vm.preferences.networkVolumesHidden = [share.localMount]
        let t0 = Locked(Date())
        await vm.manager.setClock { t0.value }
        let listings = Listings([[share], [], [share]])
        await vm.manager.setOverrides(mountListing: { await listings.next() },
                                      networkSize: { _, ts in Self.size(ts) })
        _ = await vm.networkPollOnce() // known and sampled
        #expect(vm.networkVolumes.count == 1)
        #expect(vm.networkVolumes[0].isSelected == false)
        t0.value = t0.value.addingTimeInterval(Manager.knownShareExpiry + 60)
        _ = await vm.networkPollOnce() // forgotten: leaves the list
        #expect(vm.networkVolumes.isEmpty)
        t0.value = t0.value.addingTimeInterval(1)
        _ = await vm.networkPollOnce() // listed again
        #expect(vm.networkVolumes.count == 1)
        #expect(vm.networkVolumes[0].isSelected == false) // the stored choice applies
    }

    @Test func staleShareIsLeftOutOfTheChart() {
        let vm = makeModel()
        let share = Self.nv()
        vm.reconcileNetworkVolumes(with: [share],
                                   records: [share.localMount: [Self.size(1)]])
        vm.reconcileNetworkShares([share],
                                  missedPolls: [share.localMount: ViewModel.networkShareMissLimit])
        #expect(!vm.networkVolumes[0].isMounted)
        #expect(vm.chartRange(showFree: true, showUsed: true) == ViewModel.emptyChartRange)
    }
}