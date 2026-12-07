import Foundation
import Testing
@testable import HeatwaveCore

@Suite struct EpisodesTests {
    let loopParent = ProcessIdentity(pid: 100, startMicros: 1)

    func loop(cpu: Double = 50) -> Problem {
        Problem(
            key: "loop:100:1:/bin/perl", kind: .loop, level: .critical, title: "Crash loop: perl",
            detail: "\(cpu)", subject: loopParent
        )
    }

    let heat = Problem(key: "heat", kind: .heat, level: .warning, title: "Thermal state: Fair", detail: "")

    /// A snapshot at `time` in which `alive` run.
    func snapshot(_ time: Double, alive: [ProcessIdentity] = []) -> Snapshot {
        Snapshot(
            time: time, date: Date(timeIntervalSince1970: time),
            processes: alive.map { ProcessSample(pid: $0.pid, ppid: 1, uid: 501, name: "x", startMicros: $0.startMicros) },
            totalCPUPercent: nil, cpuCount: 8, memory: MemoryTotals(usedBytes: 1, totalBytes: 2),
            thermal: .nominal, psRan: false
        )
    }

    @Test func aProblemStaysUntilItsConditionHasFailedForClearSeconds() {
        var episodes = Episodes()
        #expect(episodes.update([loop()], latest: snapshot(0, alive: [loopParent]), clearSeconds: 60).map(\.key) == [loop().key])
        // The condition fails at 2 s; the last version of the problem stays.
        #expect(episodes.update([], latest: snapshot(2, alive: [loopParent]), clearSeconds: 60) == [loop()])
        #expect(episodes.update([], latest: snapshot(61, alive: [loopParent]), clearSeconds: 60) == [loop()])
        #expect(episodes.update([], latest: snapshot(62, alive: [loopParent]), clearSeconds: 60).isEmpty)
    }

    @Test func theCountStartsAtTheFirstSampleThatFails() {
        var episodes = Episodes()
        _ = episodes.update([heat], latest: snapshot(0), clearSeconds: 60)
        // The sampler was blocked for 70 s: the first sample after the stall starts
        // the count; it does not clear the problem at once.
        #expect(episodes.update([], latest: snapshot(70), clearSeconds: 60) == [heat])
        #expect(episodes.update([], latest: snapshot(129), clearSeconds: 60) == [heat])
        #expect(episodes.update([], latest: snapshot(130), clearSeconds: 60).isEmpty)
    }

    @Test func aReturnWithinTheHoldIsTheSameEpisode() throws {
        var episodes = Episodes()
        var notifier = Notifier()
        var posts: [String] = []
        var withdrawals: [String] = []
        // A crash loop that pauses for 26 s (a crashloop.sh run did) and goes on.
        for time in stride(from: 0.0, through: 120, by: 2) {
            let holds = !(40..<66).contains(time)
            let problems = episodes.update(
                holds ? [loop(cpu: time)] : [], latest: snapshot(time, alive: [loopParent]), clearSeconds: 60
            )
            let effects = notifier.update(problems)
            posts += effects.post.map(\.key)
            withdrawals += effects.withdraw
        }
        #expect(posts == [loop().key])
        #expect(withdrawals.isEmpty)
        // The problem shows its latest version.
        #expect(episodes.update([], latest: snapshot(122, alive: [loopParent]), clearSeconds: 60).first?.detail == "120.0")
    }

    @Test func aProblemWhoseSubjectIsGoneClearsAtOnce() {
        var episodes = Episodes()
        _ = episodes.update([loop()], latest: snapshot(0, alive: [loopParent]), clearSeconds: 60)
        // The simulator was shut down: its launchd_sim is gone.
        #expect(episodes.update([], latest: snapshot(2), clearSeconds: 60).isEmpty)
        // A reused pid is another process.
        _ = episodes.update([loop()], latest: snapshot(4, alive: [loopParent]), clearSeconds: 60)
        let reused = ProcessIdentity(pid: 100, startMicros: 2)
        #expect(episodes.update([], latest: snapshot(6, alive: [reused]), clearSeconds: 60).isEmpty)
    }

    @Test func zeroClearSecondsClearsAtOnce() {
        var episodes = Episodes()
        _ = episodes.update([heat], latest: snapshot(0), clearSeconds: 0)
        #expect(episodes.update([], latest: snapshot(2), clearSeconds: 0).isEmpty)
    }

    @Test func heldAndCurrentProblemsComeWorstFirst() {
        var episodes = Episodes()
        _ = episodes.update([loop()], latest: snapshot(0, alive: [loopParent]), clearSeconds: 60)
        let problems = episodes.update([heat], latest: snapshot(2, alive: [loopParent]), clearSeconds: 60)
        #expect(problems.map(\.key) == [loop().key, "heat"])
    }
}
