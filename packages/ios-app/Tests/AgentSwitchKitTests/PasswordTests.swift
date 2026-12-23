import XCTest
@testable import AgentSwitchKit

/// The password book from the phone (phone-passwords/brief.md, user #233-#235): its calls, what a save sends, the
/// search, the minute Face ID is good for, and nothing of it kept on the phone. Made-up entries only.
final class PasswordTests: XCTestCase {
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)
    nonisolated(unsafe) private static let entry: [String: Any] = ["id": "p1", "name": "Example", "sites": ["example.com"], "account": "demo@example.com",
                                               "tags": ["work"], "updatedAt": 1_700_000_000_000, "hasTotp": true, "hasNote": false, "length": 16]

    private func body(_ req: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(req.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
    }

    func testEachCallIsTheRouteTheMacOpensToAPhone() async throws {
        let transport = FakeTransport { req, _ in
            let path = req.url?.path ?? ""
            let answer: Any
            switch (req.httpMethod ?? "", path) {
            case ("GET", "/passwords"): answer = ["entries": [Self.entry]]
            case ("POST", "/passwords"), ("PATCH", "/passwords/p1"): answer = ["entry": Self.entry]
            case ("DELETE", "/passwords/p1"): answer = ["ok": true]
            case ("POST", "/passwords/p1/reveal"): answer = ["password": "made-up-pass", "totp": ["code": "123456", "left": 17]]
            case ("GET", "/passwords/generate"): answer = ["password": "Gen-3rated!"]
            case ("POST", "/passwords/import"): answer = ["added": 2, "replaced": 1, "skipped": 3]
            default: answer = ["error": "no"]
            }
            return (json(answer), httpResponse(req.url, status: path == "/passwords" && req.httpMethod == "POST" ? 201 : 200))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let list = try await api.passwords()
        XCTAssertEqual(list.map(\.account), ["demo@example.com"])
        XCTAssertEqual(list.first?.length, 16)
        var new = PasswordDraft(); new.name = "Example"; new.sites = ["example.com", " "]; new.account = "demo@example.com"; new.password = "made-up-pass"
        _ = try await api.addPassword(new.change)
        var edit = PasswordDraft(editing: list[0]); edit.account = "other@example.com"
        _ = try await api.updatePassword("p1", edit.change)
        try await api.deletePassword("p1")
        let secret = try await api.revealPassword("p1")
        XCTAssertEqual(secret, PasswordSecret(password: "made-up-pass", note: nil, totp: .init(code: "123456", left: 17)))
        let made = try await api.generatePassword()
        XCTAssertEqual(made, "Gen-3rated!")
        let took = try await api.importPasswords(csv: "name,url,username,password\nExample,https://example.com,demo,x\n")
        XCTAssertEqual(took, PasswordImport(added: 2, replaced: 1, skipped: 3))

        let r = transport.requests
        XCTAssertEqual(r.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, [
            "GET /passwords", "POST /passwords", "PATCH /passwords/p1", "DELETE /passwords/p1",
            "POST /passwords/p1/reveal", "GET /passwords/generate", "POST /passwords/import",
        ])
        XCTAssertTrue(r.allSatisfy { $0.url?.query?.contains("room") != true }, "the phone has the book of everything only")
        XCTAssertEqual(r[5].url?.query, "length=20&symbols=1")
        let added = try body(r[1])
        XCTAssertEqual(added["sites"] as? [String], ["example.com"])
        XCTAssertEqual(added["password"] as? String, "made-up-pass")
        XCTAssertNil(added["totp"], "an empty key is not sent")
        XCTAssertEqual(try body(r[2]) as NSDictionary, ["account": "other@example.com"], "only what changed")
        XCTAssertNil(r[4].httpBody)
        XCTAssertEqual(try body(r[6])["csv"] as? String, "name,url,username,password\nExample,https://example.com,demo,x\n")
    }

    func testTheMacsOwnWordsAndAnOldMacSaidSo() async {
        for (status, answer, said) in [(503, #"{"error":"这个节点的服务没有密码本（需要更新 AgentSwitch）。"}"#, "这个节点的服务没有密码本（需要更新 AgentSwitch）。"),
                                       (404, #"{"error":"not found"}"#, AgentSwitchAPI.passwordsTooOld),
                                       (400, #"{"error":"name is required"}"#, "name is required")] {
            let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: FakeTransport { req, _ in (Data(answer.utf8), httpResponse(req.url, status: status)) }, token: "tok")
            do { _ = try await api.passwords(); XCTFail("\(status)") } catch { XCTAssertEqual(error.localizedDescription, said) }
        }
    }

    func testNothingOfTheBookIsKeptOnThePhone() {
        for path in [["passwords"], ["passwords", "generate"], ["passwords", "p1", "reveal"]] {
            XCTAssertFalse(ResponseCache.keeps(path, query: []), path.joined(separator: "/"))
        }
    }

    func testAnEditSendsOnlyWhatChanged() throws {
        let e = try JSONDecoder().decode(PasswordEntry.self, from: json(Self.entry))
        var d = PasswordDraft(editing: e)
        XCTAssertTrue(d.change.isEmpty)
        XCTAssertFalse(d.canSave, "nothing to save")
        d.tags = "work，home"
        d.sites = ["example.com", "login.example.com"]
        XCTAssertEqual(d.change.tags, ["work", "home"])
        XCTAssertEqual(d.change.sites, ["example.com", "login.example.com"])
        XCTAssertNil(d.change.password); XCTAssertNil(d.change.note); XCTAssertNil(d.change.totp)
        XCTAssertNil(d.change.name); XCTAssertNil(d.change.account)

        // Its own password shown in the form and left as it was: not sent; changed: sent. A shown note emptied: sent empty.
        d = PasswordDraft(editing: e)
        d.fill(with: PasswordSecret(password: "made-up-pass", note: "a made-up note", totp: nil))
        XCTAssertTrue(d.change.isEmpty)
        d.password = "new-made-up"
        d.note = ""
        XCTAssertEqual(d.change.password, "new-made-up")
        XCTAssertEqual(d.change.note, "")
        d.totp = "JBSWY3DPEHPK3PXP"
        XCTAssertEqual(d.change.totp, "JBSWY3DPEHPK3PXP")
    }

    func testANewOneNeedsANameAndAPassword() {
        var d = PasswordDraft()
        XCTAssertFalse(d.canSave)
        d.name = "Example"
        XCTAssertFalse(d.canSave)
        d.password = "made-up-pass"
        XCTAssertTrue(d.canSave)
        XCTAssertEqual(d.change.tags, [])
    }

    func testSearchByNameAccountSiteAndTag() throws {
        let a = try JSONDecoder().decode(PasswordEntry.self, from: json(Self.entry))
        let b = PasswordEntry(id: "p2", name: "Demo Cloud", sites: ["cloud.example.org"], account: "ops", tags: ["家里"], updatedAt: 0, hasTotp: false, hasNote: false, length: 12)
        XCTAssertEqual(PasswordSearch.filter([a, b], " ").map(\.id), ["p1", "p2"])
        XCTAssertEqual(PasswordSearch.filter([a, b], "EXAMPLE.COM").map(\.id), ["p1"])
        XCTAssertEqual(PasswordSearch.filter([a, b], "demo@").map(\.id), ["p1"])
        XCTAssertEqual(PasswordSearch.filter([a, b], "cloud").map(\.id), ["p2"])
        XCTAssertEqual(PasswordSearch.filter([a, b], "家").map(\.id), ["p2"])
        XCTAssertEqual(PasswordSearch.filter([a, b], "work").map(\.id), ["p1"])
        XCTAssertEqual(PasswordSearch.spaced("482193"), "482 193")
    }

    func testFaceIDIsGoodForAMinuteUntilForgotten() {
        var u = PasswordUnlock()
        let t = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(u.isValid(at: t))
        u.proved(at: t)
        XCTAssertTrue(u.isValid(at: t.addingTimeInterval(59)))
        XCTAssertFalse(u.isValid(at: t.addingTimeInterval(60)))
        XCTAssertFalse(u.isValid(at: t.addingTimeInterval(-5)), "a clock set back does not stretch it")
        u.forget()
        XCTAssertFalse(u.isValid(at: t.addingTimeInterval(1)))
    }

    /// #5045: room-scoped `?room=<id>`, CSV & encrypted export/import, and Passphrase rules.
    func testRoomScopedBookExportImportAndPassphrase() async throws {
        XCTAssertNotNil(Passphrase.problem("", again: nil))
        XCTAssertNotNil(Passphrase.problem("short7!", again: nil))
        XCTAssertNil(Passphrase.problem("longenough8", again: nil))
        XCTAssertNotNil(Passphrase.problem("longenough8", again: ""))
        XCTAssertNotNil(Passphrase.problem("longenough8", again: "different99"))
        XCTAssertNil(Passphrase.problem("longenough8", again: "longenough8"))

        let rawSealed = Data([0x41, 0x53, 0x50, 0x57, 0x01, 0x02])
        let rawCsv = Data("name,url,username,password\nA,https://a.test,u,p\n".utf8)
        let transport = FakeTransport { req, _ in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("GET", "/passwords"):
                return (json(["entries": [Self.entry]]), httpResponse(req.url))
            case ("POST", "/passwords"):
                return (json(["entry": Self.entry]), httpResponse(req.url, status: 201))
            case ("POST", "/passwords/export"):
                let b = try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
                if b?["format"] as? String == "sealed" {
                    return (json(["name": "AgentSwitch Passwords 2026-12-24.agentswitch-passwords", "data": rawSealed.base64EncodedString(), "count": 2]), httpResponse(req.url))
                }
                return (json(["name": "AgentSwitch Passwords 2026-12-24.csv", "data": rawCsv.base64EncodedString(), "count": 1]), httpResponse(req.url))
            case ("POST", "/passwords/import"):
                return (json(["added": 1, "replaced": 0, "skipped": 0]), httpResponse(req.url))
            default:
                return (json(["error": "unexpected"]), httpResponse(req.url, status: 404))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        _ = try await api.passwords(room: "r42")
        var d = PasswordDraft(); d.name = "RoomKey"; d.password = "secret-123"
        _ = try await api.addPassword(d.change, room: "r42")
        let csvOut = try await api.exportPasswords(sealed: false, room: "r42")
        XCTAssertEqual(csvOut, PasswordExport(name: "AgentSwitch Passwords 2026-12-24.csv", data: rawCsv, count: 1))
        let sealedOut = try await api.exportPasswords(sealed: true, passphrase: "longenough8", room: "r42")
        XCTAssertEqual(sealedOut, PasswordExport(name: "AgentSwitch Passwords 2026-12-24.agentswitch-passwords", data: rawSealed, count: 2))
        _ = try await api.importPasswords(csv: "name,url,username,password\nA,https://a.test,u,p\n", room: "r42")
        let imported = try await api.importPasswords(sealed: rawSealed, passphrase: "longenough8", room: "r42")
        XCTAssertEqual(imported, PasswordImport(added: 1, replaced: 0, skipped: 0))

        let r = transport.requests
        XCTAssertEqual(r.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")?\($0.url?.query ?? "")" }, [
            "GET /passwords?room=r42",
            "POST /passwords?room=r42",
            "POST /passwords/export?room=r42",
            "POST /passwords/export?room=r42",
            "POST /passwords/import?room=r42",
            "POST /passwords/import?room=r42",
        ])
        let csvReq = try body(r[2])
        XCTAssertEqual(csvReq["format"] as? String, "csv")
        XCTAssertNil(csvReq["passphrase"])
        let sealedReq = try body(r[3])
        XCTAssertEqual(sealedReq["format"] as? String, "sealed")
        XCTAssertEqual(sealedReq["passphrase"] as? String, "longenough8")
        let sealedImp = try body(r[5])
        XCTAssertEqual(sealedImp["sealed"] as? String, rawSealed.base64EncodedString())
        XCTAssertEqual(sealedImp["passphrase"] as? String, "longenough8")
    }
}
