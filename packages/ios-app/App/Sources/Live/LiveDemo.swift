#if DEBUG
import AgentSwitchLive
import Foundation

/// A sample summary for looking at the Live Activity without a Mac (`-liveDemo YES`, debug builds only).
enum LiveDemo {
    static let state = LiveState(rows: [
        .init(id: "demo1", title: "finance-login", step: "短信验证码是多少？", model: "Claude Code",
              startedAt: Date().addingTimeInterval(-95), needsYou: true, doing: "Answer"),
        .init(id: "demo2", title: "api-refactor", step: "运行 npm test", model: "Codex",
              startedAt: Date().addingTimeInterval(-640), needsYou: false, doing: "Run"),
        .init(id: "a1b2c3d4", title: "fix-login", step: "Bash: npm test", model: "Claude Code",
              startedAt: Date().addingTimeInterval(-20), needsYou: true, doing: "Allow?"),
    ], running: 1, waiting: 2)

    /// With the rooms (user #418): `-liveDemo YES -liveDemoChat YES`; `-liveDemoChat message` shows a message by itself.
    static func chat(message: Bool) -> LiveState {
        func face(_ handle: String, _ bits: Int, _ color: Int) -> LiveState.Avatar { .init(handle: handle, bits: bits, color: color) }
        let api = face("api", 0b01110_10101_11111_01010_10001, 2), web = face("web", 0b10001_01110_11011_01110_00100, 6)
        let docs = face("docs", 0b00100_01110_11111_10101_01010, 0)
        let launch = LiveState.Room(id: "r-launch", name: "接口联调", unread: 3, forYou: true, working: 2,
                                    last: .init(from: "api", text: "登录接口改好了，@你 看一下返回的字段名要不要改成驼峰？", at: Date().addingTimeInterval(-40), face: api),
                                    faces: [api, web, docs])
        let docsRoom = LiveState.Room(id: "r-docs", name: "文档整理", unread: 1, questions: 1,
                                      last: .init(from: "docs", text: "目录分三级还是两级？", at: Date().addingTimeInterval(-300), face: docs), faces: [docs])
        return LiveState(rows: [
            .init(id: "demo2", title: "api-refactor", step: "运行 npm test", model: "Codex", startedAt: Date().addingTimeInterval(-640), needsYou: false,
                  doing: "Run", seat: .init(room: "r-launch", roomName: "接口联调", face: api)),
            .init(id: "demo3", title: "web-login", step: "编辑 src/login.tsx", model: "Claude Code", startedAt: Date().addingTimeInterval(-90), needsYou: false,
                  doing: "Edit", seat: .init(room: "r-launch", roomName: "接口联调", face: web)),
        ], running: 2, waiting: 0, rooms: [launch, docsRoom], message: message ? launch : nil)
    }
}
#endif
