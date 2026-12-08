#if os(macOS)
import XCTest
@testable import AgentSwitchKit

/// The password book from the phone's own client code (phone-passwords/brief.md), against a real daemon over the
/// pinned channel, as a paired phone: the routes it is let through (remote/routes.ts). Opt-in: `AGENTSWITCH_E2E_LINK`
/// is a fresh pairing link of a throw-away daemon (its HOME and AGENTSWITCH_HOME throw-away too, its book empty).
/// Made-up entries only.
final class LivePasswordsTests: XCTestCase {
    func testTheWholeBookFromAPairedPhone() async throws {
        guard let link = ProcessInfo.processInfo.environment["AGENTSWITCH_E2E_LINK"], !link.isEmpty else {
            throw XCTSkip("set AGENTSWITCH_E2E_LINK")
        }
        let payload = try PairingLink.parse(link)
        let transport = PinnedSessionTransport(fingerprint: payload.fp)
        let outcome = try await PairingService(transport: transport, discovery: nil).pair(payload, deviceName: "e2e passwords")
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(outcome.endpoint), transport: transport, token: outcome.token)

        let first = try await api.passwords()
        XCTAssertEqual(first, [], "a throw-away book")

        // New: what the list then holds has no secret, only its length.
        var draft = PasswordDraft()
        draft.name = "Example"; draft.sites = ["example.com", ""]; draft.account = "demo@example.com"
        draft.password = "made-up-Pass-123"; draft.totp = "JBSWY3DPEHPK3PXP"; draft.note = "a made-up note"; draft.tags = "work, demo"
        let made = try await api.addPassword(draft.change)
        XCTAssertEqual(made.sites, ["example.com"])
        XCTAssertEqual(made.tags, ["work", "demo"])
        XCTAssertTrue(made.hasTotp); XCTAssertTrue(made.hasNote)
        XCTAssertEqual(made.length, 16)
        let listed = try await api.passwords()
        XCTAssertEqual(listed.map(\.id), [made.id])

        // Its secrets, asked: the password, the note, a six-digit code and its seconds.
        let secret = try await api.revealPassword(made.id)
        XCTAssertEqual(secret.password, "made-up-Pass-123")
        XCTAssertEqual(secret.note, "a made-up note")
        let code = try XCTUnwrap(secret.totp)
        XCTAssertEqual(code.code.count, 6)
        XCTAssertTrue((1...30).contains(code.left), "\(code.left)")

        // A change of the account alone leaves the password, the key and the note as they were.
        var edit = PasswordDraft(editing: listed[0])
        edit.account = "other@example.com"
        XCTAssertEqual(edit.change, { var c = PasswordChange(); c.account = "other@example.com"; return c }())
        let changed = try await api.updatePassword(made.id, edit.change)
        XCTAssertEqual(changed.account, "other@example.com")
        let kept = try await api.revealPassword(made.id)
        XCTAssertEqual(kept.password, "made-up-Pass-123")
        XCTAssertTrue(changed.hasTotp); XCTAssertTrue(changed.hasNote)
        // Shown in the form, then a new one typed: that one is sent.
        edit = PasswordDraft(editing: changed)
        edit.fill(with: try await api.revealPassword(made.id))
        edit.password = "made-up-Pass-456"
        _ = try await api.updatePassword(made.id, edit.change)
        let typed = try await api.revealPassword(made.id)
        XCTAssertEqual(typed.password, "made-up-Pass-456")

        let generated = try await api.generatePassword()
        XCTAssertEqual(generated.count, 20)

        // A CSV: one new, the same name and account again replaced, one without a password skipped.
        let csv = "name,url,username,password\nExample,https://example.com,other@example.com,made-up-Pass-789\nExample Shop,https://shop.example.com,demo,made-up-shop\nNo Password,https://none.example.com,demo,\n"
        let took = try await api.importPasswords(csv: csv)
        XCTAssertEqual(took.added + took.replaced, 2, "\(took)")
        XCTAssertEqual(took.skipped, 1)
        let after = try await api.passwords()
        XCTAssertEqual(after.count, 2)

        for e in try await api.passwords() { try await api.deletePassword(e.id) }
        let left = try await api.passwords()
        XCTAssertEqual(left, [])
        do { _ = try await api.revealPassword(made.id); XCTFail("gone") } catch let e as APIError {
            guard case .http(404, let message) = e else { return XCTFail("\(e)") }
            XCTAssertFalse(message.isEmpty, "the Mac's own words")
        }
    }
}
#endif
