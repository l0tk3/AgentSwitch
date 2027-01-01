import Foundation
import Testing
@testable import AgentSwitchMacCore

/// What Settings › Agents says of a failure is in English, whoever said it (user #4061).
struct SettingsSaidTests {
    private func text(_ raw: String) -> String { SettingsSaid(raw).text }

    @Test func aKnownMessageHasItsOwnWordsAndKeepsWhatWasSaid() {
        let said = SettingsSaid("这个地址没有模型 relay-larg，是不是 relay-large？它列出的有：relay-large、relay-small。")
        #expect(said.text == "This address has no model relay-larg. Did you mean relay-large?")
        #expect(said.original?.hasPrefix("这个地址没有模型") == true)
        #expect(text("鉴权被拒绝（HTTP 401）。") == "The address refused this API key (401)")
        #expect(text("更新超时，已停止") == "The update timed out")
        #expect(text("Claude Code 2.1.3 正在运行，请先关闭使用它的终端或任务") == "Claude Code 2.1.3 is running. Close the terminals or tasks that use it first")
    }

    @Test func aReasonInsideAMessageIsInEnglishToo() {
        #expect(text("下载失败：没有网络连接。") == "The download failed: No Internet connection")
        #expect(text("下载失败：似乎已断开与互联网的连接。") == "The download failed: No Internet connection")
        #expect(text("经这个代理连不出去（the proxy answered 502）。") == "Couldn’t connect through this proxy: the proxy answered 502")
        #expect(text("Couldn't read the profiles: 无法连接服务：请求超时。") == "Couldn't read the profiles: Couldn’t reach the AgentSwitch service: The connection timed out")
        #expect(text("下载失败：出了没见过的事") == "The download failed")
    }

    @Test func aMessageNotKnownHasItsKindsWordsOrTheGeneralOnes() {
        #expect(text("没有权限写入这个文件夹") == "Permission denied")
        #expect(text("请求超时。") == "The connection timed out")
        #expect(SettingsSaid("出了没见过的事") == SettingsSaid(text: "Something went wrong", original: "出了没见过的事"))
    }

    @Test func englishStaysAsItIsWithANameInChinese() {
        for said in ["no such profile", "there is a profile named 工作 already", ""] { #expect(SettingsSaid(said) == SettingsSaid(text: said)) }
    }

    /// Every message the service's own code for these pages can answer with has words of its own: a new one there fails
    /// here until it has.
    @Test func theServicesMessagesAreAllKnown() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../daemon/src").standardized
        let quoted = try NSRegularExpression(pattern: "\"([^\"`\\n]*\\p{Han}[^\"`\\n]*)\"|`([^`\\n]*\\p{Han}[^`\\n]*)`")
        // Never on these pages: said to a terminal or a browser being opened, or a part of another message.
        let elsewhere = ["终端没有开", "浏览器没有开", "独立浏览器", "这个服务用不了它", "agy ACP", "grok ACP", "启动 ACP", "没有启动", "配置目录", "（空）", " 等", "、"]
        var unknown: [String] = [], seen = 0
        for file in ["profiles/apiKeys.ts", "profiles/store.ts", "profiles/health.ts", "profiles/addons.ts", "profiles/claudeCopies.ts", "profileHealthProviders.ts", "api/profiles.ts", "api/agentsBoard.ts", "browser/exits.ts", "terminals/acp.ts"] {
            for line in try String(contentsOf: src.appendingPathComponent(file), encoding: .utf8).split(separator: "\n") {
                var code = line.trimmingCharacters(in: .whitespaces)
                while let inner = code.range(of: "\\$\\{[^{}]*\\}", options: .regularExpression) { code.replaceSubrange(inner, with: "7") }
                if code.hasPrefix("//") || code.hasPrefix("*") || code.hasPrefix("/*") { continue }
                for found in quoted.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                    let at = Range(found.range(at: 1), in: code) ?? Range(found.range(at: 2), in: code)!
                    let said = String(code[at])
                    if elsewhere.contains(where: { said == $0 || ($0.count > 3 && said.contains($0)) }) { continue }
                    seen += 1
                    if !SettingsSaid.messages.contains(where: { said.range(of: "^(?:\($0.0))[。.]?$", options: .regularExpression) != nil }) { unknown.append("\(file): \(said)") }
                }
            }
        }
        #expect(seen > 50)
        #expect(unknown.isEmpty, "\(unknown.joined(separator: "\n"))")
    }
}
