import XCTest
@testable import AgentSwitchMacCore

/// Save & Restart one at a time, on the service it began with (review #4099's case: 11111 → 22222, then → 33333).
@MainActor
final class PortSaveTests: XCTestCase {
    private func ports(_ local: Int) -> PortSettings { PortSettings.defaults.with(local: local) }

    /// Where each step went, as the fake service and the fake question saw it.
    private final class Seen {
        var ports: PortSettings
        var service: Int32? = 100
        var said: [String] = []
        var count: CheckedContinuation<Int, Error>?
        init(_ ports: PortSettings) { self.ports = ports }
    }

    private func steps(_ seen: Seen, service: Int, answer: Bool = true, endFails: Bool = false) -> PortSave.Steps {
        PortSave.Steps(
            current: { PortSave.Source(ports: seen.ports, service: seen.service) },
            count: { try await withCheckedThrowingContinuation { seen.count = $0 } },
            confirm: { running in seen.said.append("asked \(running.map(String.init) ?? "?")"); return answer },
            end: { seen.said.append("end on \(service)"); if endFails { throw DaemonError.unreachable("down") } },
            apply: { seen.said.append("apply \($0.local)"); seen.ports = $0 },
            failed: { seen.said.append("failed: \($0)") })
    }

    func testASecondSaveWaitsAndTheFirstEndsOnTheServiceItBeganWith() async {
        let seen = Seen(ports(11111)), save = PortSave()
        let first = Task { await save.save(to: ports(22222), held: true, steps(seen, service: 11111)) }
        while seen.count == nil { await Task.yield() }
        XCTAssertTrue(save.busy, "the buttons wait")
        let second = await save.save(to: ports(33333), held: true, steps(seen, service: 11111))
        XCTAssertEqual(second, .busy, "one at a time")
        seen.count?.resume(returning: 2)
        let outcome = await first.value
        XCTAssertEqual(outcome, .applied)
        XCTAssertEqual(seen.said, ["asked 2", "end on 11111", "apply 22222"])
        XCTAssertFalse(save.busy)
    }

    func testPortsChangedMeanwhileGiveUpBeforeAskingEndingOrApplying() async {
        // Changed while it counted: nothing asked, ended or applied.
        let seen = Seen(ports(11111)), save = PortSave()
        let one = Task { await save.save(to: ports(22222), held: true, steps(seen, service: 11111)) }
        while seen.count == nil { await Task.yield() }
        seen.ports = ports(44444)
        seen.count?.resume(returning: 1)
        let outcome = await one.value
        XCTAssertEqual(outcome, .stale)
        XCTAssertEqual(seen.said, [])
        // Changed while the question was open: nothing ended or applied.
        let later = Seen(ports(11111))
        var s = steps(later, service: 11111)
        s = PortSave.Steps(current: s.current, count: { 1 }, confirm: { _ in later.ports = self.ports(55555); return true },
                           end: s.end, apply: s.apply, failed: s.failed)
        let asked = await save.save(to: ports(22222), held: true, s)
        XCTAssertEqual(asked, .stale)
        XCTAssertEqual(later.said, [])
    }

    /// Review #4103: the service restarted on the same port while the question was open: the new one's terminals are
    /// not ended.
    func testAServiceStartedAgainMeanwhileGivesUp() async {
        let seen = Seen(ports(11111)), save = PortSave()
        var s = steps(seen, service: 11111)
        s = PortSave.Steps(current: s.current, count: { 1 }, confirm: { _ in seen.service = 200; return true },
                           end: s.end, apply: s.apply, failed: s.failed)
        let outcome = await save.save(to: ports(22222), held: true, s)
        XCTAssertEqual(outcome, .stale)
        XCTAssertEqual(seen.said, [])
    }

    func testCancelAFailedEndAndWhatNeedsNoQuestion() async {
        let save = PortSave()
        let no = Seen(ports(11111))
        var s = steps(no, service: 11111, answer: false)
        s = PortSave.Steps(current: s.current, count: { 1 }, confirm: s.confirm, end: s.end, apply: s.apply, failed: s.failed)
        let cancelled = await save.save(to: ports(22222), held: true, s)
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertEqual(no.said, ["asked 1"])
        let down = Seen(ports(11111))
        var d = steps(down, service: 11111, endFails: true)
        d = PortSave.Steps(current: d.current, count: { 1 }, confirm: d.confirm, end: d.end, apply: d.apply, failed: d.failed)
        let failed = await save.save(to: ports(22222), held: true, d)
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(down.ports.local, 11111, "the old ports stay")
        XCTAssertEqual(down.said.prefix(2), ["asked 1", "end on 11111"])
        // Nothing held, the same Local port, or none running: applied, nothing asked.
        for (held, to, running) in [(false, 22222, 2), (true, 11111, 2), (true, 22222, 0)] {
            let seen = Seen(ports(11111))
            var q = steps(seen, service: 11111)
            q = PortSave.Steps(current: q.current, count: { running }, confirm: q.confirm, end: q.end, apply: q.apply, failed: q.failed)
            let outcome = await save.save(to: ports(to).with(remote: 4999), held: held, q)
            XCTAssertEqual(outcome, .applied)
            XCTAssertEqual(seen.said, ["apply \(to)"])
        }
    }
}
