#if os(macOS)
import XCTest
@testable import AgentSwitchKit

/// A room's lifetime and Resume All from the phone's own client code (dispatch-rooms/phones.md), against a real daemon
/// over the pinned channel, as a paired phone. Opt-in: `AGENTSWITCH_E2E_LINK` is a fresh pairing link of a throw-away
/// daemon, and `AGENTSWITCH_E2E_ROOM` a made-up room on it given an `endsAt` (PATCH from the Mac's side).
final class LiveRoomLifetimeTests: XCTestCase {
    func testTheDateSeenAndTakenAwayFromAPairedPhone() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let link = env["AGENTSWITCH_E2E_LINK"], !link.isEmpty, let id = env["AGENTSWITCH_E2E_ROOM"], !id.isEmpty else {
            throw XCTSkip("set AGENTSWITCH_E2E_LINK and AGENTSWITCH_E2E_ROOM")
        }
        let payload = try PairingLink.parse(link)
        let transport = PinnedSessionTransport(fingerprint: payload.fp)
        let outcome = try await PairingService(transport: transport, discovery: nil).pair(payload, deviceName: "e2e lifetime")
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(outcome.endpoint), transport: transport, token: outcome.token)

        let list = try await api.rooms(etag: nil)
        let listed = try XCTUnwrap(list?.list.rooms.first { $0.id == id })
        let endsAt = try XCTUnwrap(listed.endsAt, "in the list")
        let got = try await api.room(id, etag: nil)
        let detail = try XCTUnwrap(got?.room)
        XCTAssertEqual(detail.room.endsAt, endsAt, "and in the room")
        let said = RoomLifetime.says(endsAt: endsAt)
        XCTAssertTrue(said == "2 小时后解散" || said == "120 分钟后解散", said)

        // No one has ended: nothing resumed, nothing failed.
        let resumed = try await api.resumeEnded(in: id)
        XCTAssertEqual(resumed, RoomResumed(resumed: [], failed: []))

        let room = try await api.cancelAutoDissolve(id)
        XCTAssertNil(room.endsAt)
        let gotAfter = try await api.room(id, etag: nil)
        let after = try XCTUnwrap(gotAfter?.room)
        XCTAssertNil(after.room.endsAt, "gone from the room")
        let listAgain = try await api.rooms(etag: nil)
        let again = try XCTUnwrap(listAgain?.list.rooms.first { $0.id == id })
        XCTAssertNil(again.endsAt, "and from the list")
    }
}
#endif
