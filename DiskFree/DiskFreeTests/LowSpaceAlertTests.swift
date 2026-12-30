import Testing
import Foundation
@testable import DiskFree

@MainActor
struct LowSpaceAlertTests {
    func size(gigs: Int) -> SizeInfo {
        SizeInfo(importantCapacity: gigs * SizeInfo.oneGiga, opportunisticCapacity: 0,
                 totalCapacity: 1000 * SizeInfo.oneGiga, timestamp: 0)
    }

    func setup(selected: Bool = true) -> (ViewModel, VolumeViewModel, () -> [String]) {
        let vm = ViewModel()
        vm.preferences.soundVoiceOnWarnings = true
        vm.preferences.soundVoiceOnErrors = false
        vm.preferences.lowSpaceWarningThresholdGigs = 20
        let box = Box()
        vm.speak = { m, _ in box.said.append(m) }
        let n = NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p", localMount: "/mnt/x", type: "smbfs")
        let v = VolumeViewModel(volume: n, color: .blue, preferences: vm.preferences)
        v.isSelected = selected
        return (vm, v, { box.said })
    }

    final class Box { var said: [String] = [] }

    func feed(_ vm: ViewModel, _ v: VolumeViewModel, _ gigs: [Int]) {
        var old = size(gigs: 100)
        for g in gigs {
            let new = size(gigs: g)
            vm.checkSpaceAlerts(for: v, oldSize: old, newSize: new)
            old = new
        }
    }

    @Test func networkCrossingAnnouncesOnce() {
        let (vm, v, said) = setup()
        feed(vm, v, [30, 19, 18, 17])
        #expect(said().count == 1)
        #expect(said()[0].contains("/mnt/x"))
    }

    @Test func oscillationAnnouncesLowOnly() {
        let (vm, v, said) = setup()
        feed(vm, v, [19, 21, 19, 21, 19, 21])
        #expect(said().count == 1)
        #expect(said()[0].contains("Low Disk Space Warning"))
    }

    @Test func recoveryAnnouncedOnce() {
        let (vm, v, said) = setup()
        feed(vm, v, [19, 21, 23, 30, 31])
        #expect(said().count == 2)
        #expect(said()[1].contains("no longer low"))
    }

    @Test func unselectedNeverAnnounces() {
        let (vm, v, said) = setup(selected: false)
        feed(vm, v, [30, 10, 40, 5])
        #expect(said().isEmpty)
    }

    // A share that goes not connected speaks nothing, and reconnecting with a
    // still-low sample does not repeat the announcement.
    @Test func disconnectedShareSpeaksNothingOnStaleNorOnReconnect() async {
        let (vm, v, said) = setup()
        vm.persistsToDisk = false
        let share = NetworkVolume(username: "u", remoteHost: "h", remotePath: "/p",
                                  localMount: "/mnt/x", type: "smbfs")
        vm.networkVolumes = [v]
        // first poll records a healthy sample (no alert: nothing to compare to)
        await vm.networkRecordViewUpdate(volumes: [share],
                                         records: ["/mnt/x": [size(gigs: 100)]])
        #expect(said().isEmpty)
        // second poll drops below the warning threshold: announced once
        await vm.networkRecordViewUpdate(volumes: [share],
                                         records: ["/mnt/x": [size(gigs: 100), size(gigs: 19)]])
        #expect(said().count == 1)
        // the share stops answering: shown as not connected
        vm.reconcileNetworkShares([share],
                                  missedPolls: ["/mnt/x": ViewModel.networkShareMissLimit])
        #expect(!v.isMounted)
        await vm.networkRecordViewUpdate(volumes: [share],
                                         records: ["/mnt/x": [size(gigs: 100), size(gigs: 19)]])
        #expect(said().count == 1) // nothing for a disconnected share
        // it reconnects with a still-low sample: no repeated announcement
        vm.reconcileNetworkShares([share],
                                  records: ["/mnt/x": [size(gigs: 100), size(gigs: 19), size(gigs: 18)]])
        #expect(v.isMounted)
        await vm.networkRecordViewUpdate(volumes: [share],
                                         records: ["/mnt/x": [size(gigs: 100), size(gigs: 19), size(gigs: 18)]])
        #expect(said().count == 1)
    }
}
