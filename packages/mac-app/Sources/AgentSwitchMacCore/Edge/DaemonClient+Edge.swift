import Foundation

/// Local-only Edge Capability Layer admin routes (`packages/daemon/src/api/edge.ts` §1).
/// Strictly refuses remote node-proxied clients (`isRemote == true`) so local admin approval and grant
/// controls can NEVER be routed over `/nodes/:id`.
extension DaemonClient {
    private func requireLocalEdgeAdmin() throws {
        if isRemote {
            throw DaemonError.http(status: 403, message: "edge_forbidden")
        }
    }

    /// `GET /edge/settings` — local PC Edge Tools settings (`localAutoApprove`, `remotePhoneApprovals`).
    public func getEdgeSettings() async throws -> EdgeSettings {
        try requireLocalEdgeAdmin()
        return try decode(EdgeSettingsResponse.self, try await dispatchCall("GET", "/edge/settings")).settings
    }

    /// `PATCH /edge/settings` (`{ localAutoApprove: Bool }`) — sends ONLY `localAutoApprove` (`#7393`).
    public func setEdgeSettings(localAutoApprove: Bool) async throws -> EdgeSettings {
        try requireLocalEdgeAdmin()
        struct Body: Encodable { let localAutoApprove: Bool }
        let data = try await dispatchCall("PATCH", "/edge/settings", json: Body(localAutoApprove: localAutoApprove))
        return try decode(EdgeSettingsResponse.self, data).settings
    }

    /// `PATCH /edge/settings` (`{ remotePhoneApprovals: Bool }`) — sends ONLY `remotePhoneApprovals` (`v1.8.2` compat).
    public func setEdgeSettings(remotePhoneApprovals: Bool) async throws -> EdgeSettings {
        try requireLocalEdgeAdmin()
        struct Body: Encodable { let remotePhoneApprovals: Bool }
        let data = try await dispatchCall("PATCH", "/edge/settings", json: Body(remotePhoneApprovals: remotePhoneApprovals))
        return try decode(EdgeSettingsResponse.self, data).settings
    }

    /// `GET /edge/providers` — local PC provider (`pc.system.info`, `pc.net.diag`, `pc.net.http`) and paired mobile providers.
    public func edgeProviders() async throws -> EdgeProvidersResponse {
        try requireLocalEdgeAdmin()
        return try decode(EdgeProvidersResponse.self, try await dispatchCall("GET", "/edge/providers"))
    }

    /// `GET /edge/devices` — paired devices (`role == "phone"`, `role == "node"`, or legacy `nil`) and their Edge settings.
    public func edgeDevices() async throws -> [EdgeDeviceSetting] {
        try requireLocalEdgeAdmin()
        return try decode(EdgeDevicesResponse.self, try await dispatchCall("GET", "/edge/devices")).devices
    }

    /// `PATCH /edge/devices/:id` (`{ edgeEnabled: Bool }`) — toggles Edge access for a paired phone (`role == "phone"`) or peer node (`role == "node"`).
    public func setEdgeDeviceEnabled(id: String, enabled: Bool) async throws -> EdgeDeviceSettingPatchResult {
        try requireLocalEdgeAdmin()
        struct Body: Encodable { let edgeEnabled: Bool }
        let data = try await dispatchCall("PATCH", "/edge/devices/\(Self.segment(id))", json: Body(edgeEnabled: enabled))
        return try decode(EdgeDevicePatchResponse.self, data).setting
    }

    /// `GET /edge/grants` — active (or all, when `includeRevoked == true`) Edge capability grants.
    public func edgeGrants(includeRevoked: Bool = false) async throws -> [EdgeGrant] {
        try requireLocalEdgeAdmin()
        let path = includeRevoked ? "/edge/grants?includeRevoked=1" : "/edge/grants"
        return try decode(EdgeGrantsResponse.self, try await dispatchCall("GET", path)).grants
    }

    /// `DELETE /edge/grants/:id` — immediately revokes a grant.
    public func revokeEdgeGrant(id: String) async throws {
        try requireLocalEdgeAdmin()
        _ = try await dispatchCall("DELETE", "/edge/grants/\(Self.segment(id))")
    }

    /// `GET /edge/admin/pending` — sanitized local PC approval requests awaiting foreground owner confirmation.
    public func edgeAdminPending() async throws -> [EdgePendingApproval] {
        try requireLocalEdgeAdmin()
        return try decode(EdgePendingResponse.self, try await dispatchCall("GET", "/edge/admin/pending")).pending
    }

    /// `POST /edge/admin/jobs/:id/decision` — submits explicit local owner approve/deny decision.
    public func decideEdgeAdminJob(id: String, decision: EdgeDecisionRequest) async throws -> EdgeDecisionResponse {
        try requireLocalEdgeAdmin()
        let data = try await dispatchCall(
            "POST",
            "/edge/admin/jobs/\(Self.segment(id))/decision",
            json: decision,
            timeout: 20
        )
        return try decode(EdgeDecisionResponse.self, data)
    }
}
