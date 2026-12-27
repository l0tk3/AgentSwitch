import AgentSwitchMacCore
import Foundation
import XCTest
@testable import AgentSwitchMac

private actor NodesStoreTestTransport: HTTPTransport {
    private(set) var calls: [String] = []
    private var handlers: [String: @Sendable () -> (Int, String)] = [:]

    func on(_ key: String, status: Int = 200, body: String) {
        handlers[key] = { (status, body) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let query = request.url?.query.map { "?" + $0 } ?? ""
        let full = "\(method) \(path)\(query)"
        calls.append(full)
        let (status, body) = handlers[full]?() ?? handlers["\(method) \(path)"]?() ?? (200, "{}")
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// Regression tests for `#6209`: Settings › Nodes polling refreshes inbound `devices` quietly,
/// and removing a stale node/device handles HTTP 404 idempotently without surfacing an error.
@MainActor
final class NodesStoreTests: XCTestCase {
    private let emptyNodesJSON = #"{"self":{"name":"This Mac","kind":"mac","fingerprint":"aa","port":4713,"listening":true},"nodes":[]}"#
    private let oneNodeJSON = #"""
    {"self":{"name":"This Mac","kind":"mac","fingerprint":"aa","port":4713,"listening":true},
     "nodes":[{"id":"n-1","name":"iPhoneXR","kind":"ios","port":4713,"fingerprint":"bb","lan":[],"tailnet":[],"deviceId":"d-there","inbound":"d-in","state":"online"}]}
    """#
    private let oneDeviceJSON = #"""
    {"devices":[{"id":"d-in","name":"iPhoneXR","platform":"ios","createdAt":1700000000000,"lastSeenAt":1700000001000,"revokedAt":null,"online":true}]}
    """#

    func testPollWatchedRefreshesBothNodesAndInboundDevicesQuietly() async throws {
        let transport = NodesStoreTestTransport()
        await transport.on("GET /nodes", body: oneNodeJSON)
        await transport.on("GET /devices", body: oneDeviceJSON)

        let model = AppModel()
        model.stageTransportForTests(transport)
        model.nodes.watched = 1

        await model.nodes.pollWatched(model)
        XCTAssertEqual(model.nodes.nodes.map(\.id), ["n-1"])
        XCTAssertEqual(model.devices.map(\.id), ["d-in"])
        XCTAssertNil(model.errorMessage)

        // When inbound devices change remotely (e.g. unpaired from the other side), the next poll updates devices.
        await transport.on("GET /devices", body: #"{"devices":[]}"#)
        await model.nodes.pollWatched(model, now: Date().addingTimeInterval(NodesStore.watchedEvery + 1))
        XCTAssertTrue(model.devices.isEmpty)
        XCTAssertNil(model.errorMessage)

        // A transient poll failure on GET /devices stays quiet and does not clobber errorMessage.
        await transport.on("GET /devices", status: 500, body: #"{"error":"temporary"}"#)
        await model.nodes.pollWatched(model, now: Date().addingTimeInterval(NodesStore.watchedEvery * 2 + 2))
        XCTAssertNil(model.errorMessage)
    }

    func testStopUsingTreats404IdempotentlyAndCleansUpPairedInboundDevice() async throws {
        let transport = NodesStoreTestTransport()
        await transport.on("DELETE /nodes/n-1?both=1", status: 404, body: #"{"error":"not found"}"#)
        await transport.on("DELETE /devices/d-in", status: 200, body: #"{"ok":true}"#)
        await transport.on("GET /nodes", body: emptyNodesJSON)
        await transport.on("GET /devices", body: #"{"devices":[]}"#)

        let model = AppModel()
        model.stageTransportForTests(transport)
        let node = NodeStatus(id: "n-1", name: "iPhoneXR", state: .online, deviceId: "d-there", inbound: "d-in")
        let device = Device(id: "d-in", name: "iPhoneXR", platform: "ios", createdAt: Date(timeIntervalSince1970: 100), lastSeenAt: nil, revokedAt: nil, online: true)

        await model.nodes.stopUsing(node, both: true, inbound: device, model)

        XCTAssertNil(model.errorMessage, "404 on DELETE /nodes/:id must be treated idempotently without surfacing an error")
        XCTAssertTrue(model.nodes.nodes.isEmpty)
        XCTAssertTrue(model.devices.isEmpty)
        let calls = await transport.calls
        XCTAssertTrue(calls.contains("DELETE /nodes/n-1?both=1"))
        XCTAssertTrue(calls.contains("DELETE /devices/d-in"), "when outbound node was already 404 on both=true, still revoke paired inbound device")
        XCTAssertTrue(calls.contains("GET /nodes"))
        XCTAssertTrue(calls.contains("GET /devices"))
    }

    func testRevokeTreats404IdempotentlyAndSurfaces500() async throws {
        let transport = NodesStoreTestTransport()
        await transport.on("DELETE /devices/d-gone", status: 404, body: #"{"error":"not found"}"#)
        await transport.on("GET /nodes", body: emptyNodesJSON)
        await transport.on("GET /devices", body: #"{"devices":[]}"#)

        let model = AppModel()
        model.stageTransportForTests(transport)
        let gone = Device(id: "d-gone", name: "iPhoneXR", platform: "ios", createdAt: Date(timeIntervalSince1970: 100), lastSeenAt: nil, revokedAt: nil, online: false)

        await model.nodes.revoke(gone, model)
        XCTAssertNil(model.errorMessage, "404 on DELETE /devices/:id must not surface an error")
        let calls = await transport.calls
        XCTAssertTrue(calls.contains("DELETE /devices/d-gone"))
        XCTAssertTrue(calls.contains("GET /devices"))
        XCTAssertTrue(calls.contains("GET /nodes"))

        // Non-404 errors (e.g. 500) still surface to the user.
        await transport.on("DELETE /devices/d-fail", status: 500, body: #"{"error":"disk full"}"#)
        let broken = Device(id: "d-fail", name: "iPhoneXR", platform: "ios", createdAt: Date(timeIntervalSince1970: 100), lastSeenAt: nil, revokedAt: nil, online: false)
        await model.nodes.revoke(broken, model)
        XCTAssertNotNil(model.errorMessage)
    }

    func testStopUsingSurfacesNon404Errors() async throws {
        let transport = NodesStoreTestTransport()
        await transport.on("DELETE /nodes/n-1", status: 500, body: #"{"error":"internal error"}"#)
        await transport.on("GET /nodes", body: oneNodeJSON)
        await transport.on("GET /devices", body: #"{"devices":[]}"#)

        let model = AppModel()
        model.stageTransportForTests(transport)
        let node = NodeStatus(id: "n-1", name: "iPhoneXR", state: .online)

        await model.nodes.stopUsing(node, both: false, model)
        XCTAssertNotNil(model.errorMessage)
    }
}
