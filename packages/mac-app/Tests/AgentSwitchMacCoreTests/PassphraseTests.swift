import XCTest
@testable import AgentSwitchMacCore

/// The sealed book's passphrase dialog says why it asks again (user #3840: it came back empty, over and over).
final class PassphraseTests: XCTestCase {
    func testWhatIsWrongIsSaid() {
        XCTAssertEqual(Passphrase.problem("", again: ""), "请输入口令")
        XCTAssertEqual(Passphrase.problem("abc", again: "abc"), "口令至少 8 个字符，刚才输入的只有 3 个")
        XCTAssertEqual(Passphrase.problem("口令口令口令口令", again: ""), "请在第二个框里再输一遍同样的口令")
        XCTAssertEqual(Passphrase.problem("abcdefgh", again: "abcdefgx"), "两次输入的口令不一样，请重新输入")
        for problem in [Passphrase.problem("", again: nil), Passphrase.problem("abc", again: nil)] {
            XCTAssertFalse(problem?.contains("。") ?? true)
        }
    }

    func testAGoodOneWillDo() {
        XCTAssertNil(Passphrase.problem("abcdefgh", again: "abcdefgh"))
        XCTAssertNil(Passphrase.problem("口令口令口令口令", again: nil), "importing asks once")
        XCTAssertNil(Passphrase.problem("abcdefgh", again: nil))
    }
}
