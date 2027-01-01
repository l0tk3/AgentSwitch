import XCTest
@testable import AgentSwitchKit

/// A session's record on the phone (docs/simple-view-v0.md §2, §4, §5): what the Mac sends decoded, the words the
/// simple view puts on it, and the same record from a Mac that only has the session's messages.
final class RecordTests: XCTestCase {
    private let session = #"{"harness":"claude-code","id":"c1","cwd":"/Users/u/code/site","title":"删除按钮标红","lastText":"改好了","updatedAt":1791342000000.5,"startedAt":1791341000000,"active":true}"#

    private func record(_ rest: String) throws -> SessionRecord {
        try JSONDecoder().decode(SessionRecord.self, from: Data(#"{"session":\#(session),\#(rest)}"#.utf8))
    }

    func testDecodesTheRecordAsTheMacSendsIt() throws {
        let r = try record(#"""
        "items":[
          {"type":"user","id":"120","ts":1791341000000,"text":"delete 应该标红才对","images":1},
          {"type":"work","id":"455","ts":1791341002000,"secs":70,"steps":[
            {"kind":"think","text":"The delete button uses the system style."},
            {"kind":"read","text":"Sources/AgentsView.swift"},
            {"kind":"run","text":"swift build -c release","out":"Build complete!"},
            {"kind":"edit","text":"Sources/AgentsView.swift","added":2,"removed":1},
            {"kind":"tool","tool":"browser · navigate","text":"http://127.0.0.1:8765/","failed":true,"out":"Error: page crashed"},
            {"kind":"teleport","text":"somewhere"}]},
          {"type":"answer","id":"9000","ts":1791341072000.25,"text":"改好了。","clipped":true},
          {"type":"hologram","id":"9100","ts":1},
          {"type":"user","id":"9200.1","ts":1791341080000,"text":"顺便改版本号","queued":true},
          {"type":"note","id":"9300","ts":1791341090000,"text":"Interrupted"}],
        "more":true,"cursor":120,"rev":"abc-1","plan":[{"text":"找出用到的地方","state":"done"},{"text":"标红","state":"doing"},{"text":"重新构建","state":"todo"},{"text":"以后","state":"someday"}],
        "usage":{"model":"claude-opus-5-5","used":124012},"mode":"acceptEdits"
        """#)
        // An item of a kind a newer Mac added is left out; the rest stands.
        XCTAssertEqual(r.items.map(\.kind), [.user, .work, .answer, .user, .note])
        XCTAssertEqual(r.items[0].images, 1)
        XCTAssertEqual(r.items[1].seconds, 70)
        XCTAssertEqual(r.items[1].steps.map(\.kind), [.think, .read, .run, .edit, .tool, .tool])
        XCTAssertEqual(r.items[1].steps[4], RecordStep(kind: .tool, text: "http://127.0.0.1:8765/", tool: "browser · navigate", out: "Error: page crashed", failed: true))
        // A step of a kind this app does not know is a tool by that name.
        XCTAssertEqual(r.items[1].steps[5].tool, "teleport")
        XCTAssertTrue(r.items[2].clipped)
        XCTAssertEqual(r.items[2].at, 1_791_341_072_000)
        XCTAssertTrue(r.items[3].queued)
        XCTAssertEqual(r.items[3].offset, 9200)
        XCTAssertTrue(r.more)
        XCTAssertEqual(r.cursor, 120)
        XCTAssertEqual(r.plan.map(\.state), [.done, .doing, .todo, .todo])
        XCTAssertEqual(r.usage, RecordUsage(model: "claude-opus-5-5", used: 124_012))
        XCTAssertEqual(r.mode, "acceptEdits")
        XCTAssertEqual(r.session.sessionId, "c1")
    }

    /// A record as a running Mac gave it (`AGENTSWITCH_RECORD_JSON=<file>`: the body of `GET /sessions/…/record`):
    /// every item decodes, each under its own id. Skipped without the file.
    func testDecodesARecordFromARunningMac() throws {
        guard let path = ProcessInfo.processInfo.environment["AGENTSWITCH_RECORD_JSON"], !path.isEmpty else {
            throw XCTSkip("set AGENTSWITCH_RECORD_JSON to a record's JSON")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let r = try JSONDecoder().decode(SessionRecord.self, from: data)
        XCTAssertEqual(r.items.count, (raw["items"] as? [Any])?.count)
        XCTAssertFalse(r.items.isEmpty)
        XCTAssertEqual(Set(r.items.map(\.id)).count, r.items.count)
        XCTAssertTrue(r.items.allSatisfy { $0.at > 0 })
        XCTAssertFalse(r.rev.isEmpty)
        for item in r.items where item.kind == .work { XCTAssertFalse(RecordDisplay.summary(item).isEmpty) }
    }

    func testARunOfWorkOnOneLine() {
        let work = RecordItem(id: "1", kind: .work, seconds: 72, steps: [
            RecordStep(kind: .think, text: "…"), RecordStep(kind: .read, text: "a.swift"), RecordStep(kind: .search, text: "Delete"),
            RecordStep(kind: .run, text: "swift build"), RecordStep(kind: .todo, text: "标红"), RecordStep(kind: .run, text: "swift test"),
            RecordStep(kind: .edit, text: "a.swift", added: 12, removed: 1), RecordStep(kind: .write, text: "b.swift", added: 2, removed: 0),
            RecordStep(kind: .tool, text: "x", tool: "browser · navigate"), RecordStep(kind: .tool, text: "y", tool: "Artifact"), RecordStep(kind: .agent, text: "找出所有用到的地方"),
        ])
        XCTAssertEqual(RecordDisplay.summary(work), "Worked 1m 12s · Read 1 · Searched 1 · Ran 2 · Edited 2 · Tools 2 · Agent 1")
        XCTAssertEqual(RecordDisplay.summary(work, running: true), "Working 1m 12s · Read 1 · Searched 1 · Ran 2 · Edited 2 · Tools 2 · Agent 1")
        XCTAssertEqual(RecordDisplay.summary(RecordItem(id: "2", kind: .work, steps: [RecordStep(kind: .list, text: "src")])), "Worked · Listed 1")
        // What it offers as the next message comes and goes with the terminal's stream.
        XCTAssertEqual(TerminalEvent.parse(event: "suggestion", data: #"{"type":"suggestion","text":"add both"}"#), .suggestion("add both"))
        XCTAssertEqual(TerminalEvent.parse(event: "suggestion", data: #"{"type":"suggestion","text":null}"#), .suggestion(nil))
        // A step that brought pictures back says how many; one that says nothing has none (an older Mac).
        let steps = try? JSONDecoder().decode([RecordStep].self, from: Data(#"[{"kind":"read","text":"shot.png","images":2},{"kind":"read","text":"a.ts"}]"#.utf8))
        XCTAssertEqual(steps?.map(\.images), [2, 0])
        XCTAssertEqual(RecordDisplay.summary(RecordItem(id: "3", kind: .work, steps: [RecordStep(kind: .think, text: "…")])), "Worked")
        let stat = RecordDisplay.stat(work.steps)
        XCTAssertEqual(stat?.added, 14)
        XCTAssertEqual(stat?.removed, 1)
        XCTAssertNil(RecordDisplay.stat([RecordStep(kind: .run, text: "ls")]))
        // Opened: its thinking only in the verbose transcript.
        XCTAssertEqual(RecordDisplay.shown(work.steps, verbose: false).count, 10)
        XCTAssertEqual(RecordDisplay.shown(work.steps, verbose: true).count, 11)
        XCTAssertEqual(work.steps.map(RecordDisplay.label), ["Thought", "Read", "Search", "Run", "Tasks", "Run", "Edit", "Write", "browser · navigate", "Artifact", "Agent"])
    }

    func testTimesContextModeAndTheTaskList() {
        XCTAssertEqual([0, 8, 59, 60, 72, 3599, 3600, 3725].map(RecordDisplay.duration), ["0s", "8s", "59s", "1m 00s", "1m 12s", "59m 59s", "1h 00m", "1h 02m"])
        XCTAssertEqual([0, 41, 725, 3745].map(RecordDisplay.clock), ["0:00", "0:41", "12:05", "1:02:25"])
        XCTAssertEqual(RecordDisplay.context(RecordUsage(used: 51_000, window: 272_000)), "19%")
        XCTAssertEqual(RecordDisplay.context(RecordUsage(used: 300_000, window: 272_000)), "100%")
        XCTAssertEqual(RecordDisplay.context(RecordUsage(used: 124_012)), "124k")
        XCTAssertEqual(RecordDisplay.context(RecordUsage(used: 1_240_000)), "1.2M")
        XCTAssertNil(RecordDisplay.context(RecordUsage(model: "x")))
        XCTAssertNil(RecordDisplay.context(nil))
        XCTAssertEqual(["default", "acceptEdits", "plan", "auto", "bypassPermissions", "on-request", "never", "untrusted"].map(RecordDisplay.mode),
                       ["Ask", "Edits", "Plan", "Auto", "Bypass", "On Request", "Never Ask", "Ask"])
        XCTAssertNil(RecordDisplay.mode("something-new"))
        XCTAssertNil(RecordDisplay.mode(nil))
        let plan = RecordDisplay.plan([PlanEntry(text: "找", state: .done), PlanEntry(text: "标红", state: .doing), PlanEntry(text: "构建", state: .todo)])
        XCTAssertEqual(plan?.done, 1)
        XCTAssertEqual(plan?.total, 3)
        XCTAssertEqual(plan?.now, "标红")
        XCTAssertEqual(RecordDisplay.plan([PlanEntry(text: "a", state: .done), PlanEntry(text: "b", state: .todo)])?.now, "b")
        XCTAssertEqual(RecordDisplay.plan([PlanEntry(text: "a", state: .done)])?.now, "")
        XCTAssertNil(RecordDisplay.plan([]))
    }

    func testParsesCompleteTruncatedWrappedAndTodoWriteTasksJSON() throws {
        // 1) Complete agy update_steps JSON
        let raw = #"steps: [{"status":"done","title":"Inspect Mach-O GOT"},{"status":"done","title":"Implement HTTP hook"},{"status":"in_progress","title":"Implement UDP ASSOCIATE"},{"status":"pending","title":"Run regression suite"}]"#
        let summary = try XCTUnwrap(RecordDisplay.parseTasks(raw))
        XCTAssertFalse(summary.truncated)
        XCTAssertEqual(summary.doneCount, 2)
        XCTAssertEqual(summary.totalCount, 4)
        XCTAssertEqual(summary.activeTitle, "Implement UDP ASSOCIATE")
        XCTAssertEqual(summary.headline, "2/4 done · Implement UDP ASSOCIATE")
        XCTAssertEqual(summary.items.map(\.status), [.done, .done, .inProgress, .pending])

        // 2) Truncated agy steps JSON with trailing in_progress
        let truncated = #"steps: [{"status":"done","title":"Inspect Mach-O GOT and build toolchain"},{"status":"done","title":"Implement config, HTTP hook, and model override"},{"status":"in_progress",..."#
        let rec = try XCTUnwrap(RecordDisplay.parseTasks(truncated))
        XCTAssertTrue(rec.truncated)
        XCTAssertTrue(rec.trailingInProgress)
        XCTAssertEqual(rec.doneCount, 2)
        XCTAssertEqual(rec.totalCount, 2)
        XCTAssertEqual(rec.headline, "2/2+ done · in progress…")
        XCTAssertEqual(rec.items[0].title, "Inspect Mach-O GOT and build toolchain")
        XCTAssertEqual(rec.items[1].title, "Implement config, HTTP hook, and model override")

        // 3) TodoWrite todos: JSON and plain human text rejection
        let todoWrite = #"todos: [{"status":"completed","content":"Fix parser"},{"status":"failed","content":"Verify CI"},{"status":"skipped","content":"Legacy path"}]"#
        let todoSummary = try XCTUnwrap(RecordDisplay.parseTasks(todoWrite))
        XCTAssertFalse(todoSummary.truncated)
        XCTAssertEqual(todoSummary.doneCount, 1)
        XCTAssertEqual(todoSummary.totalCount, 3)
        XCTAssertEqual(todoSummary.headline, "1/3 done")
        XCTAssertEqual(todoSummary.items.map(\.status), [.done, .failed, .skipped])
        XCTAssertNil(RecordDisplay.parseTasks("3/5 tasks completed"))
        XCTAssertNil(RecordDisplay.parseTasks(""))

        // 4) Wrapper object & escaped braces in truncated JSON
        let wrapped = #"{"steps":[{"status":"done","title":"Fix {foo} and \"bar\""},{"status":"in_progress","title":"Ship patch"}]}"#
        let complete = try XCTUnwrap(RecordDisplay.parseTasks(wrapped))
        XCTAssertFalse(complete.truncated)
        XCTAssertEqual(complete.items.count, 2)
        XCTAssertEqual(complete.items[0].title, #"Fix {foo} and "bar""#)
        XCTAssertEqual(complete.headline, "1/2 done · Ship patch")

        let truncatedWrapped = #"{"tasks":[{"status":"done","title":"Handle {a} and \"b\""},{"status":"pending","title":"Next""#
        let partial = try XCTUnwrap(RecordDisplay.parseTasks(truncatedWrapped))
        XCTAssertTrue(partial.truncated)
        XCTAssertFalse(partial.trailingInProgress)
        XCTAssertEqual(partial.items.count, 1)
        XCTAssertEqual(partial.items[0].title, #"Handle {a} and "b""#)
        XCTAssertEqual(partial.headline, "1/1+ done…")
    }

    func testAMacWithOnlyTheMessagesStillGivesARecord() throws {
        let summary = try JSONDecoder().decode(SessionSummary.self, from: Data(session.utf8))
        let detail = SessionDetail(session: summary, messages: [
            SessionMessage(role: .user, text: "跑测试", ts: 1000),
            SessionMessage(role: .tool, text: "npm test\n--watch=false", ts: 2000, tool: "Bash"),
            SessionMessage(role: .tool, text: "src/a.ts", ts: 3000, tool: "Read"),
            SessionMessage(role: .tool, text: "click", ts: 4000, tool: "mcp__browser__browser_click"),
            SessionMessage(role: .assistant, text: "通过了。", ts: 5000),
            SessionMessage(role: .tool, text: "src/a.ts", ts: 6000, tool: "Edit"),
        ])
        let r = SessionRecord(coarse: detail)
        XCTAssertEqual(r.items.map(\.kind), [.user, .work, .answer, .work])
        XCTAssertEqual(r.items[1].steps.map(\.kind), [.run, .read, .tool])
        XCTAssertEqual(r.items[1].steps[0].text, "npm test")
        XCTAssertEqual(r.items[1].at, 2000)
        XCTAssertEqual(Set(r.items.map(\.id)).count, 4)
        XCTAssertNil(r.items[0].offset)
        XCTAssertFalse(r.more)
    }

    func testALongAnswerFoldsWhereAParagraphEnds() {
        XCTAssertNil(RecordDisplay.preview(String(repeating: "字", count: 2000)))
        let paragraphs = (0..<40).map { "第 \($0) 段，" + String(repeating: "话", count: 90) }.joined(separator: "\n\n")
        let head = RecordDisplay.preview(paragraphs)!
        XCTAssertLessThanOrEqual(head.count, RecordDisplay.previewChars)
        XCTAssertTrue(paragraphs.hasPrefix(head))
        XCTAssertTrue(head.hasSuffix("话"))
        XCTAssertFalse(head.hasSuffix("\n"))
        // Cut inside a block of code: the block is closed, so what follows on the screen is not drawn as code.
        let code = "说明：\n\n```swift\n" + (0..<200).map { "let x\($0) = \($0)" }.joined(separator: "\n") + "\n```\n\n完。"
        let cut = RecordDisplay.preview(code)!
        XCTAssertTrue(cut.hasSuffix("\n```"))
        XCTAssertEqual(cut.components(separatedBy: "```").count - 1, 2)
    }

    func testChangingTheModel() throws {
        XCTAssertEqual(RecordDisplay.modelCommand("opus"), "/model opus")
        XCTAssertEqual(RecordDisplay.modelCommand("claude-opus-5-5[1m]"), "/model claude-opus-5-5[1m]")
        // Nothing that would read as a second line or a flag's value.
        XCTAssertEqual(RecordDisplay.modelCommand("sonnet\nrm -rf ~"), "/model sonnetrm-rf")
        XCTAssertEqual(RecordDisplay.modelPicker("codex"), "/model")
        XCTAssertEqual(RecordDisplay.modelPicker("opencode"), "/models")
        XCTAssertEqual(RecordDisplay.model(now: "claude-sonnet-5-5", record: "claude-opus-5-5", started: "opus"), "claude-sonnet-5-5")
        XCTAssertEqual(RecordDisplay.model(now: nil, record: "claude-opus-5-5", started: "opus"), "claude-opus-5-5")
        XCTAssertEqual(RecordDisplay.model(now: nil, record: nil, started: "opus"), "opus")
        let opus = TerminalModelOption(id: "opus", name: "Opus 5.5"), sonnet = TerminalModelOption(id: "sonnet", name: "Sonnet 5.5")
        XCTAssertTrue(RecordDisplay.isCurrent(opus, model: "opus"))
        XCTAssertTrue(RecordDisplay.isCurrent(opus, model: "claude-opus-5-5"))
        XCTAssertFalse(RecordDisplay.isCurrent(sonnet, model: "claude-opus-5-5"))
        XCTAssertFalse(RecordDisplay.isCurrent(opus, model: nil))
        XCTAssertEqual(TerminalEvent.parse(event: "model", data: #"{"type":"model","model":"claude-sonnet-5-5"}"#), .model("claude-sonnet-5-5"))
        let info = try JSONDecoder().decode(TerminalInfo.self, from: Data(#"{"id":"t1","harness":"claude-code","model":"opus","modelNow":"claude-sonnet-5-5","status":"idle"}"#.utf8))
        XCTAssertEqual(info.modelNow, "claude-sonnet-5-5")
        XCTAssertNil(try JSONDecoder().decode(TerminalInfo.self, from: Data(#"{"id":"t1","harness":"codex"}"#.utf8)).modelNow)
    }

    func testThinkingLevelsByAgentAndModel() throws {
        let list = try JSONDecoder().decode(TerminalList.self, from: Data(#"""
        {"terminals":[{"id":"t1","harness":"claude-code","model":"opus","effort":"xhigh","status":"idle"}],
         "agents":["claude-code","codex","opencode","pi"],
         "models":{"claude-code":[{"id":"opus","name":"Opus 5.5","efforts":["low","medium","high","xhigh","max"]},{"id":"haiku","name":"Haiku 4.5","efforts":[]},
                                  {"id":"claude-opus-4-6","name":"Opus 4.6","older":true,"efforts":["low","medium","high","max"]}],
                   "codex":[{"id":"gpt-6-luna","name":"GPT-6-Luna","efforts":["low","medium","high","xhigh","max"],"defaultEffort":"medium"}],
                   "opencode":[{"id":"deepseek/deepseek-flash","name":"DeepSeek Flash","efforts":["none","low","high","max"]},{"id":"openai/gpt-6","name":"GPT-6"}],
                   "pi":[]},
         "defaults":{"claude-code":"Opus 5.5"},
         "efforts":{"claude-code":["low","medium","high","xhigh","max"],"codex":["low","medium","high","xhigh","max","ultra"],"pi":["off","minimal","low","medium","high","xhigh","max"]},
         "effortDefaults":{"codex":"low"}}
        """#.utf8))
        XCTAssertEqual(list.terminals[0].effort, "xhigh")
        // A new terminal: the chosen model's levels; none chosen, the agent's default model's.
        XCTAssertEqual(EffortDisplay.levels(list, harness: "claude-code", model: nil), ["low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(EffortDisplay.levels(list, harness: "claude-code", model: "claude-opus-4-6"), ["low", "medium", "high", "max"])
        XCTAssertEqual(EffortDisplay.levels(list, harness: "claude-code", model: "haiku"), [])
        XCTAssertEqual(EffortDisplay.levels(list, harness: "codex", model: ""), ["low", "medium", "high", "xhigh", "max", "ultra"])
        XCTAssertEqual(EffortDisplay.levels(list, harness: "pi", model: nil).count, 7)
        // OpenCode's variants belong to a model: nothing without one, nothing for a model whose variants are not listed.
        XCTAssertEqual(EffortDisplay.levels(list, harness: "opencode", model: nil), [])
        XCTAssertEqual(EffortDisplay.levels(list, harness: "opencode", model: "deepseek/deepseek-flash"), ["none", "low", "high", "max"])
        XCTAssertEqual(EffortDisplay.levels(list, harness: "opencode", model: "openai/gpt-6"), [])
        XCTAssertEqual(EffortDisplay.levels(nil, harness: "claude-code", model: nil), [])
        XCTAssertEqual(EffortDisplay.defaultLevel(list, harness: "codex", model: nil), "low")
        XCTAssertEqual(EffortDisplay.defaultLevel(list, harness: "codex", model: "gpt-6-luna"), "medium")
        XCTAssertNil(EffortDisplay.defaultLevel(list, harness: "claude-code", model: "opus"))
        // A running terminal: the levels of the model it is on, found by the id it reports as by the alias listed.
        XCTAssertEqual(EffortDisplay.levels(list, harness: "claude-code", current: "claude-opus-4-6"), ["low", "medium", "high", "max"])
        XCTAssertEqual(EffortDisplay.levels(list, harness: "claude-code", current: "claude-opus-5-5"), ["low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(EffortDisplay.levels(list, harness: "claude-code", current: "claude-haiku-4-5-20251001"), [])
        XCTAssertEqual(EffortDisplay.levels(list, harness: "claude-code", current: nil), ["low", "medium", "high", "xhigh", "max"])
        // The model changes: a level it does not take goes back to its default.
        XCTAssertEqual(EffortDisplay.kept("xhigh", in: ["low", "medium", "high", "max"]), "")
        XCTAssertEqual(EffortDisplay.kept("max", in: ["low", "medium", "high", "max"]), "max")
        XCTAssertEqual(["low", "xhigh", "max", "minimal", "none", "off", "ultra"].map(EffortDisplay.name), ["Low", "XHigh", "Max", "Minimal", "None", "Off", "Ultra"])
        XCTAssertEqual(["claude-code", "codex", "opencode", "pi"].map(EffortDisplay.word), ["Effort", "Reasoning", "Variant", "Thinking"])
        XCTAssertEqual(EffortDisplay.level(asked: nil, record: "medium", started: "xhigh"), "medium")
        XCTAssertEqual(EffortDisplay.level(asked: "high", record: "medium", started: nil), "high")
        XCTAssertEqual(EffortDisplay.command("xhigh"), "/effort xhigh")
        XCTAssertEqual(EffortDisplay.command("high\n/clear"), "/effort highclear")
        XCTAssertEqual(EffortDisplay.picker("opencode"), "/variants")
        XCTAssertNil(EffortDisplay.picker("codex"))
        let usage = try JSONDecoder().decode(RecordUsage.self, from: Data(#"{"model":"claude-opus-5-5","used":1000,"effort":"xhigh"}"#.utf8))
        XCTAssertEqual(usage.effort, "xhigh")
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(NewTerminalRequest(harness: "codex", cwd: "~/p", model: "gpt-6-luna", effort: "high"))) as? [String: Any]
        XCTAssertEqual(body?["effort"] as? String, "high")
        XCTAssertNil((try JSONSerialization.jsonObject(with: JSONEncoder().encode(NewTerminalRequest(harness: "codex", cwd: "~/p"))) as? [String: Any])?["effort"])
    }

    /// A picture sent with a message (2026-10-07): asked of the Mac by the item it came with and its place among
    /// that item's pictures; what it is, by its first bytes.
    func testAMessagesPictureIsAskedByItsItemAndPlace() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
        let transport = FakeTransport { req, _ in
            req.url?.path.hasSuffix("/images/1024.2/1") == true ? (png, httpResponse(req.url, contentType: "image/png"))
                : (json(["error": "no such picture"]), httpResponse(req.url, status: 404))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)), transport: transport, token: "tok")
        let data = try await api.sessionImage(harness: "claude-code", id: "c7", item: "1024.2", n: 1)
        XCTAssertEqual(data, png)
        XCTAssertEqual(transport.paths, ["/sessions/claude-code/c7/images/1024.2/1"])
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        // An older Mac, or a picture no longer there: an HTTP error, not a picture.
        do {
            _ = try await api.sessionImage(harness: "codex", id: "x1", item: "0", n: 0)
            XCTFail("a picture that is not there")
        } catch APIError.http(let status, _) {
            XCTAssertEqual(status, 404)
        }

        XCTAssertEqual(RecordDisplay.pictureExtension(png), "png")
        XCTAssertEqual(RecordDisplay.pictureExtension(Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10])), "jpg")
        XCTAssertEqual(RecordDisplay.pictureExtension(Data("GIF89a....".utf8)), "gif")
        XCTAssertEqual(RecordDisplay.pictureExtension(Data("RIFF\u{24}\u{0}\u{0}\u{0}WEBPVP8 ".utf8)), "webp")
        XCTAssertEqual(RecordDisplay.pictureExtension(Data([0, 0, 0, 0x18] + Array("ftypheic".utf8))), "heic")
        XCTAssertEqual(RecordDisplay.pictureExtension(Data()), "png")
        XCTAssertEqual(RecordDisplay.pictureExtension(Data("RIFF....WAVE".utf8)), "png")
    }

    /// 2026-10-07, user: 怎么少了思考细节呢 / 官方的代码执行块里看没有省略而且有高亮显示.
    func testThoughtsNotesAndAStepWhole() async throws {
        let page = #"[{"type":"answer","id":"5","ts":1,"text":"先看列表的底色。","thinking":true},{"type":"work","id":"9","ts":2,"secs":3,"steps":[{"kind":"run","text":"git status","note":"Check the tree"},{"kind":"run","text":"ls","note":""}]},{"type":"answer","id":"20","ts":6,"text":"好了"}]"#
        let items = try JSONDecoder().decode([RecordItem].self, from: Data(page.utf8))
        XCTAssertEqual(items.map(\.thinking), [true, false, false])
        XCTAssertEqual(items[1].steps.map(\.note), ["Check the tree", nil])
        let busy = try JSONDecoder().decode(TerminalActivity.self, from: Data(#"{"tool":"Bash","target":"cat > x","note":"Write the patch"}"#.utf8))
        XCTAssertEqual(busy, TerminalActivity(tool: "Bash", target: "cat > x", note: "Write the patch"))
        XCTAssertNil(try JSONDecoder().decode(TerminalActivity.self, from: Data(#"{"tool":"Bash","target":"ls"}"#.utf8)).note)

        let transport = FakeTransport { req, _ in
            req.url?.path == "/sessions/claude-code/c7/steps/1024/2"
                ? (Data(#"{"kind":"run","text":"a\nb","note":"Two lines","out":"x","clipped":true}"#.utf8), httpResponse(req.url))
                : (json(["error": "no such step"]), httpResponse(req.url, status: 404))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)), transport: transport, token: "tok")
        let step = try await api.sessionStep(harness: "claude-code", id: "c7", work: "1024", n: 2)
        XCTAssertEqual(step, RecordStepDetail(text: "a\nb", note: "Two lines", out: "x", clipped: true))
        // An older Mac: no such route, the record's own line stays.
        let none = try await api.sessionStep(harness: "claude-code", id: "c7", work: "1024", n: 9)
        XCTAssertNil(none)

        // One small picture for each kind of step, no two alike.
        let kinds: [RecordStep.Kind] = [.read, .search, .list, .run, .edit, .write, .web, .agent, .todo, .think, .tool]
        XCTAssertEqual(Set(kinds.map(RecordDisplay.symbol)).count, kinds.count)
        XCTAssertEqual(RecordDisplay.symbol(.run), "terminal")
        XCTAssertEqual(RecordDisplay.symbol(.web), "globe")
        // What it is doing now has the picture of the step it will be; thinking, the thinking one.
        XCTAssertEqual(RecordDisplay.toolSymbol("Bash"), "terminal")
        XCTAssertEqual(RecordDisplay.toolSymbol("MultiEdit"), "pencil")
        XCTAssertEqual(RecordDisplay.toolSymbol("WebSearch"), "globe")
        XCTAssertEqual(RecordDisplay.toolSymbol("Agent"), RecordDisplay.symbol(.agent))
        XCTAssertEqual(RecordDisplay.toolSymbol("TodoWrite"), RecordDisplay.symbol(.todo))
        // The browser's tools read as the web here (ToolDisplay's word for them); any other tool is a tool.
        XCTAssertEqual(RecordDisplay.toolSymbol("mcp__browser__browser_click"), "globe")
        XCTAssertEqual(RecordDisplay.toolSymbol("mcp__github__create_issue"), RecordDisplay.symbol(.tool))
        XCTAssertNil(RecordDisplay.toolSymbol(nil))   // at work with no tool: no picture
        // Compacting its context is no tool: a word and a picture of its own, like no step's.
        XCTAssertEqual(ToolDisplay.word("Compact"), "Compact")
        XCTAssertEqual(ToolDisplay.label("Compact"), "压缩上下文")
        XCTAssertEqual(RecordDisplay.toolSymbol("Compact"), RecordDisplay.compactSymbol)
        XCTAssertFalse(kinds.map(RecordDisplay.symbol).contains(RecordDisplay.compactSymbol))

        typealias R = ShellHighlight.Run
        XCTAssertEqual(ShellHighlight.runs("cd /a && git commit -F - <<'EOF'\nfix: it\nEOF\ngit log 2>&1 | head -1 # last"),
                       [R("cd", .command), R(" /a && ", .plain), R("git", .command), R(" commit -F - <<", .plain), R("'EOF'", .string), R("\n", .plain), R("fix: it\nEOF", .string), R("\n", .plain),
                        R("git", .command), R(" log 2>&1 | ", .plain), R("head", .command), R(" -1 ", .plain), R("# last", .comment)])
        for source in ["echo \"never closed", "cat <<EOF\nno end", "", "FOO=1 make 'a b'"] {
            XCTAssertEqual(ShellHighlight.runs(source).map(\.text).joined(), source)
        }
    }

    /// The effort slider (2026-10-07, user: 思考强度改成滑块调节): the levels are stops on a line.
    func testEffortAsAPlaceOnALine() {
        let levels = ["low", "medium", "high", "xhigh", "max"]
        XCTAssertEqual(EffortScale.index(of: "high", in: levels), 2)
        XCTAssertNil(EffortScale.index(of: nil, in: levels))
        // The nearest stop to where the finger is, never off the line's ends.
        XCTAssertEqual([-40, 0, 24, 26, 100, 149, 151, 200, 900].map { EffortScale.stop(at: $0, width: 200, count: 5) }, [0, 0, 0, 1, 2, 3, 3, 4, 4])
        XCTAssertEqual(EffortScale.stop(at: 50, width: 200, count: 1), 0)
        XCTAssertEqual((0..<5).map { EffortScale.place(of: $0, width: 200, count: 5) }, [0, 50, 100, 150, 200])
        XCTAssertEqual((0..<5).map { EffortScale.heat($0, count: 5) }, [0, 0.25, 0.5, 0.75, 1])
        // VoiceOver's step: one stop either way, stopping at the ends; from none chosen, the default.
        XCTAssertEqual(EffortScale.step(from: 4, by: 1, start: nil, count: 5), 4)
        XCTAssertEqual(EffortScale.step(from: nil, by: 1, start: 1, count: 5), 1)
        XCTAssertNil(EffortScale.step(from: nil, by: 1, start: nil, count: 0))
    }

    func testChangesDecode() throws {
        let list = try JSONDecoder().decode(FileDiffList.self, from: Data(#"""
        {"files":[{"path":"src/retry.ts","added":1,"removed":1,"hunks":[{"header":"@@ -3,1 +3,1 @@","lines":["-const RETRIES = 5;","+const RETRIES = 3;"]}]},
                  {"path":"big.txt","added":420,"removed":0,"hunks":[{"header":"","lines":["+l0"]}],"clipped":true}]}
        """#.utf8))
        XCTAssertEqual(list.files.map(\.path), ["src/retry.ts", "big.txt"])
        XCTAssertEqual(list.files[0].hunks[0].lines.count, 2)
        XCTAssertTrue(list.files[1].clipped)
    }

    func testTheRecordStreamsOwnEvents() {
        XCTAssertEqual(TerminalEvent.parse(event: "record", data: #"{"type":"record","rev":"k3-x9"}"#), .record(rev: "k3-x9", session: nil))
        XCTAssertEqual(TerminalEvent.parse(event: "record", data: #"{"type":"record","rev":"","session":"b2"}"#), .record(rev: "", session: "b2"))
        XCTAssertEqual(TerminalEvent.parse(event: "activity", data: #"{"type":"activity","activity":null,"subagents":[]}"#), .activity(nil, []))
        let busy = TerminalEvent.parse(event: "activity", data: #"{"type":"activity","activity":{"tool":"Bash","target":"npm test"},"subagents":[{"id":"a1","type":"Explore","name":"找出所有用到的地方","activity":{"tool":"Grep","target":"Delete"},"since":1,"doing":"搜索 Delete"}]}"#)
        guard case .activity(let activity, let subagents)? = busy else { return XCTFail("not an activity") }
        XCTAssertEqual(activity, TerminalActivity(tool: "Bash", target: "npm test"))
        XCTAssertEqual(subagents.map(\.name), ["找出所有用到的地方"])
        XCTAssertEqual(subagents.first?.doing, "搜索 Delete")
    }

    /// Codex's Daybreak switch (docs/simple-view-v0.md §5.8): the models offered as it stands, the line when the one
    /// it is on cannot run, and what the service says of it.
    func testCodexDaybreakSwitchAndItsModels() throws {
        let never = TerminalModelOption(id: "gpt-6.1-sol", name: "GPT-6.1-Sol", daybreak: "never")
        let also = TerminalModelOption(id: "gpt-6-sol", name: "GPT-6-Sol", daybreak: "also")
        let only = TerminalModelOption(id: "gpt-daybreak-blue-latest", name: "Daybreak Blue", daybreak: "only")
        let unsaid = TerminalModelOption(id: "gpt-x", name: "GPT-X")
        let all = [never, also, only, unsaid]
        // No switch: every model. On: not the ones with the standard program alone. Off: not the Daybreak-only ones.
        XCTAssertEqual(TerminalDaybreak.offered(all, on: nil), all)
        XCTAssertEqual(TerminalDaybreak.offered(all, on: true), [also, only, unsaid])
        XCTAssertEqual(TerminalDaybreak.offered(all, on: false), [never, also, unsaid])
        // The model it is on cannot run as the switch stands: said, named as the control names it.
        XCTAssertEqual(TerminalDaybreak.clash(model: never, on: true), "Codex 的模型列表里 GPT-6.1-Sol 不支持 Daybreak，开着时它的下一轮会被 Codex 拒绝。换一个模型，或关掉 Daybreak。")
        XCTAssertEqual(TerminalDaybreak.clash(model: only, on: false, name: "Blue"), "Codex 的模型列表里 Blue 只在 Daybreak 开着时可用，下一轮会被 Codex 拒绝。换一个模型，或打开 Daybreak。")
        for (model, on) in [(also, true), (also, false), (never, false), (only, true), (unsaid, true)] as [(TerminalModelOption, Bool)] {
            XCTAssertNil(TerminalDaybreak.clash(model: model, on: on))
        }
        XCTAssertNil(TerminalDaybreak.clash(model: nil, on: true))
        XCTAssertNil(TerminalDaybreak.clash(model: never, on: nil))
        XCTAssertEqual([TerminalDaybreak.word(true), TerminalDaybreak.word(false)], ["Daybreak On", "Daybreak Off"])
        // As the service sends it: a terminal's switch (none said: no switch), each model's place, how new sessions start.
        let list = try JSONDecoder().decode(TerminalList.self, from: Data(#"""
        {"terminals":[{"id":"t1","harness":"codex","cwd":"/w","name":"a","status":"idle","createdAt":1,"daybreak":true},
                      {"id":"t2","harness":"codex","cwd":"/w","name":"b","status":"idle","createdAt":2,"daybreak":null},
                      {"id":"t3","harness":"claude-code","cwd":"/w","name":"c","status":"idle","createdAt":3}],
         "agents":["codex"],"models":{"codex":[{"id":"gpt-6.1-sol","name":"GPT-6.1-Sol","daybreak":"never"},{"id":"gpt-x","name":"GPT-X"}]},
         "daybreak":{"codex":false}}
        """#.utf8))
        XCTAssertEqual(list.terminals.map(\.daybreak), [true, nil, nil])
        XCTAssertEqual(list.models["codex"]?.map(\.daybreak), ["never", nil])
        XCTAssertEqual(list.daybreak, ["codex": false])
        XCTAssertEqual(try JSONDecoder().decode(TerminalList.self, from: Data(#"{"terminals":[],"agents":[]}"#.utf8)).daybreak, [:])
        XCTAssertEqual(TerminalEvent.parse(event: "daybreak", data: #"{"type":"daybreak","on":false}"#), .daybreak(false))
        XCTAssertNil(TerminalEvent.parse(event: "daybreak", data: #"{"type":"daybreak"}"#))
    }

    /// What the model control opens on the phone (2026-10-07, user, of a Codex terminal: 手机上怎么还是不能选模型): the
    /// agent's models wherever the Mac can set one, not for Claude Code alone.
    func testTheModelControlListsModelsWhereverTheMacCanSetOne() throws {
        let never = TerminalModelOption(id: "gpt-6.1-sol", name: "GPT-6.1-Sol", daybreak: "never")
        let also = TerminalModelOption(id: "gpt-6-sol", name: "GPT-6-Sol", daybreak: "also")
        let only = TerminalModelOption(id: "gpt-daybreak-blue-latest", name: "Daybreak Blue", daybreak: "only")
        let codex = [never, also, only]
        func offer(_ harness: String, sets: Bool?, exited: Bool = false, resting: Bool = true, _ options: [TerminalModelOption], daybreak: Bool? = nil) -> TerminalModelMenu {
            TerminalModelMenu.offer(harness: harness, sets: sets, exited: exited, resting: resting, options: options, daybreak: daybreak)
        }
        // A Codex terminal the Mac can set a model for (it runs behind its own server): its models, as its Daybreak
        // switch stands; not while it works or waits; its own picker where the Mac cannot (started on its own).
        XCTAssertEqual(offer("codex", sets: true, codex), .models(codex))
        XCTAssertEqual(offer("codex", sets: true, codex, daybreak: true), .models([also, only]))
        XCTAssertEqual(offer("codex", sets: true, codex, daybreak: false), .models([never, also]))
        XCTAssertEqual(offer("codex", sets: true, resting: false, codex), .busy)
        XCTAssertEqual(offer("codex", sets: false, codex), .picker)
        XCTAssertEqual(offer("codex", sets: true, []), .picker)   // its list was not read: nothing to choose from here
        XCTAssertEqual(offer("codex", sets: true, exited: true, codex), .ended)
        // A Mac that does not say (`sets == nil`): aligns with Mac `setsDirectly` across all direct-setting agents, and falls back to picker for unknown ones.
        XCTAssertEqual(offer("claude-code", sets: nil, [also]), .models([also]))
        XCTAssertEqual(offer("codex", sets: nil, codex), .models(codex))
        XCTAssertEqual(offer("agy", sets: nil, [also]), .models([also]))
        XCTAssertEqual(offer("unknown-agent", sets: nil, [also]), .picker)
        XCTAssertEqual(offer("opencode", sets: true, [also]), .models([also]))
        // The level: from here for the same agents; while it works only Claude Code.
        XCTAssertEqual(TerminalModelMenu.levelTakenWhileWorking(harness: "claude-code", sets: nil), true)
        XCTAssertEqual(TerminalModelMenu.levelTakenWhileWorking(harness: "codex", sets: true), false)
        XCTAssertEqual(TerminalModelMenu.levelTakenWhileWorking(harness: "codex", sets: nil), false)
        XCTAssertEqual(TerminalModelMenu.levelTakenWhileWorking(harness: "agy", sets: nil), false)
        XCTAssertNil(TerminalModelMenu.levelTakenWhileWorking(harness: "unknown-agent", sets: nil))
        XCTAssertNil(TerminalModelMenu.levelTakenWhileWorking(harness: "codex", sets: false))
        // Forkability when a session is open elsewhere (audit #5): agy & opencode cannot fork.
        XCTAssertTrue(TerminalModelMenu.canFork("claude-code"))
        XCTAssertTrue(TerminalModelMenu.canFork("codex"))
        XCTAssertTrue(TerminalModelMenu.canFork("pi"))
        XCTAssertTrue(TerminalModelMenu.canFork("grok"))
        XCTAssertFalse(TerminalModelMenu.canFork("agy"))
        XCTAssertFalse(TerminalModelMenu.canFork("opencode"))
        // Continue As support (#8203): claude-code, codex, agy, grok allowed; opencode, pi, unknown excluded.
        XCTAssertTrue(TerminalModelMenu.canContinueAs("claude-code"))
        XCTAssertTrue(TerminalModelMenu.canContinueAs("codex"))
        XCTAssertTrue(TerminalModelMenu.canContinueAs("agy"))
        XCTAssertTrue(TerminalModelMenu.canContinueAs("grok"))
        XCTAssertFalse(TerminalModelMenu.canContinueAs("opencode"))
        XCTAssertFalse(TerminalModelMenu.canContinueAs("pi"))
        XCTAssertFalse(TerminalModelMenu.canContinueAs("unknown-agent"))
        // File-change diff support (#8221): claude-code, codex, grok allowed; agy, opencode, pi, unknown excluded.
        XCTAssertTrue(TerminalModelMenu.canShowChanges("claude-code"))
        XCTAssertTrue(TerminalModelMenu.canShowChanges("codex"))
        XCTAssertTrue(TerminalModelMenu.canShowChanges("grok"))
        XCTAssertFalse(TerminalModelMenu.canShowChanges("agy"))
        XCTAssertFalse(TerminalModelMenu.canShowChanges("opencode"))
        XCTAssertFalse(TerminalModelMenu.canShowChanges("pi"))
        XCTAssertFalse(TerminalModelMenu.canShowChanges("unknown-agent"))
        // Grok Continue As request payload preserves switchFrom/profile/allowContextTransfer.
        let grokContinue = ResumeTerminalRequest(
            harness: "grok",
            cwd: "/w/project",
            agentSessionId: "grok-sess-1",
            title: "Grok work",
            mode: "auto",
            profile: "alt-grok",
            switchFrom: "term-grok-1",
            allowContextTransfer: true
        )
        let encoded = try JSONEncoder().encode(grokContinue)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["harness"] as? String, "grok")
        XCTAssertEqual(obj["agentSessionId"] as? String, "grok-sess-1")
        XCTAssertEqual(obj["profile"] as? String, "alt-grok")
        XCTAssertEqual(obj["switchFrom"] as? String, "term-grok-1")
        XCTAssertEqual(obj["allowContextTransfer"] as? Bool, true)
        XCTAssertEqual(grokContinue.continuing(in: "/w/moved").switchFrom, "term-grok-1")
        let info = try JSONDecoder().decode(TerminalInfo.self, from: Data(#"{"id":"t1","harness":"codex","cwd":"/w","name":"a","status":"idle","createdAt":1,"sets":true}"#.utf8))
        XCTAssertEqual(info.sets, true)
        XCTAssertNil(try JSONDecoder().decode(TerminalInfo.self, from: Data(#"{"id":"t1","harness":"codex","cwd":"/w","name":"a","status":"idle","createdAt":1}"#.utf8)).sets)
    }

    func testAgyProfileModelsOptionKeyToolsAndEffortNote() throws {
        // profileModels decoded for both Default (with API key) and named keyed profiles.
        let json = #"""
        {"terminals":[],"agents":["agy"],"models":{"agy":[{"id":"google-login-model","name":"Google Login"}]},
         "defaults":{"agy":"Google Login"},
         "profileModels":{"agy":{
           "default":{"models":[{"id":"gemini-4-neon-high","name":"gemini-4-neon-high"}],"default":"gemini-4-neon-high"},
           "k1":{"models":[{"id":"gemini-4-carbon-high","name":"gemini-4-carbon-high"}]}
         }}}
        """#
        let list = try JSONDecoder().decode(TerminalList.self, from: Data(json.utf8))
        XCTAssertEqual(list.offeredModels(for: "agy").map(\.id), ["gemini-4-neon-high"])
        XCTAssertEqual(list.offeredDefault(for: "agy"), "gemini-4-neon-high")
        XCTAssertEqual(list.offeredModels(for: "agy", profile: "k1").map(\.id), ["gemini-4-carbon-high"])
        XCTAssertNil(list.offeredDefault(for: "agy", profile: "k1"))
        XCTAssertEqual(list.offeredModels(for: "agy", profile: "sub").map(\.id), ["google-login-model"])
        XCTAssertEqual(list.offeredDefault(for: "agy", profile: "sub"), "Google Login")

        // Option.key decoded for agy bottom rating skip ("0").
        let choices = try JSONDecoder().decode(ScreenChoices.self, from: Data(#"{"title":"Rate","options":[{"label":"跳过","key":"0"}],"selected":0}"#.utf8))
        XCTAssertEqual(choices.options.first?.key, "0")

        // Agy tool name normalization in both RecordDisplay.coarseKind and ToolDisplay.
        XCTAssertEqual(RecordDisplay.coarseKind("run_command"), .run)
        XCTAssertEqual(RecordDisplay.coarseKind("view_file"), .read)
        XCTAssertEqual(RecordDisplay.coarseKind("write_to_file"), .write)
        XCTAssertEqual(RecordDisplay.coarseKind("replace_file_content"), .edit)
        XCTAssertEqual(RecordDisplay.coarseKind("grep_search"), .search)
        XCTAssertEqual(RecordDisplay.coarseKind("find_by_name"), .search)
        XCTAssertEqual(RecordDisplay.coarseKind("list_dir"), .list)
        XCTAssertEqual(RecordDisplay.coarseKind("search_web"), .web)
        XCTAssertEqual(RecordDisplay.coarseKind("read_url_content"), .web)
        XCTAssertEqual(ToolDisplay.label("run_command"), "运行")
        XCTAssertEqual(ToolDisplay.word("run_command"), "Run")
        XCTAssertEqual(ToolDisplay.label("view_file"), "读取")
        XCTAssertEqual(ToolDisplay.label("write_to_file"), "写入")
        XCTAssertEqual(ToolDisplay.label("replace_file_content"), "修改")
        XCTAssertEqual(ToolDisplay.label("grep_search"), "搜索")
        XCTAssertEqual(ToolDisplay.label("find_by_name"), "查找文件")
        XCTAssertEqual(ToolDisplay.label("list_dir"), "列出目录")
        XCTAssertEqual(ToolDisplay.label("search_web"), "网页搜索")
        XCTAssertEqual(ToolDisplay.label("read_url_content"), "打开网页")

        // Effort persistence wording aligned with Mac.
        XCTAssertEqual(EffortDisplay.persistenceNote("agy"), "Antigravity 会把它记成新会话的默认。")
        XCTAssertEqual(EffortDisplay.persistenceNote("grok"), "Grok 会把它记成新会话的默认。")
        XCTAssertEqual(EffortDisplay.persistenceNote("claude-code"), "会记成这个模型的默认；Max 只用于这一次。")
        XCTAssertNil(EffortDisplay.persistenceNote("codex"))
    }

    // MARK: the profile a terminal runs under, and its colour (docs/profiles-v0.md §3.2)

    func testATerminalCarriesItsProfileAndItsColour() throws {
        // The names are the Mac's (`PROFILE_COLORS` in the daemon's profiles/store.ts), in its order.
        XCTAssertEqual(ProfileColor.allCases.map(\.rawValue), ["violet", "sand", "mint", "orchid", "olive", "slate"])
        XCTAssertEqual(Set(ProfileColor.allCases.map(\.dark)).count, ProfileColor.allCases.count)
        XCTAssertEqual(Set(ProfileColor.allCases.map(\.light)).count, ProfileColor.allCases.count)
        let terminal = { (profile: String) throws -> TerminalInfo in
            try JSONDecoder().decode(TerminalInfo.self, from: Data(#"{"id":"t1","harness":"claude-code","cwd":"/w","name":"a","status":"idle","createdAt":1,"profile":\#(profile)}"#.utf8))
        }
        XCTAssertEqual(try terminal(#"{"id":"abc123def0","name":"cwork1","exit":{"ip":"203.0.113.9","place":"Tokyo"},"color":"violet"}"#).profile, TerminalProfile(name: "cwork1", color: .violet, id: "abc123def0"))
        // No colour, or one this app does not know yet: the profile all the same, without a dot.
        XCTAssertEqual(try terminal(#"{"id":"abc123def0","name":"cwork1"}"#).profile, TerminalProfile(name: "cwork1", id: "abc123def0"))
        XCTAssertEqual(try terminal(#"{"id":"abc123def0","name":"cwork1","color":"plaid"}"#).profile, TerminalProfile(name: "cwork1", id: "abc123def0"))
        // The Mac's own, and a Mac that does not say.
        XCTAssertNil(try terminal("null").profile)
        XCTAssertNil(try JSONDecoder().decode(TerminalInfo.self, from: Data(#"{"id":"t1","harness":"codex"}"#.utf8)).profile)
    }

    // MARK: the profile is chosen where a terminal is made (docs/profiles-v0.md §3.3)

    func testTheProfileGoesWithTheRequestThatStartsOrContinuesATerminal() throws {
        func sent(_ body: some Encodable) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any]) }
        XCTAssertEqual(try sent(NewTerminalRequest(harness: "claude-code", cwd: "~/p", profile: "abc123def0"))["profile"] as? String, "abc123def0")
        XCTAssertNil(try sent(NewTerminalRequest(harness: "codex", cwd: "~/p"))["profile"])
        XCTAssertNil(try sent(ResumeTerminalRequest(harness: "claude-code", cwd: "/w", agentSessionId: "s1"))["profile"])
        let named = ResumeTerminalRequest(harness: "claude-code", cwd: "/w", agentSessionId: "s1", profile: "default")
        XCTAssertEqual(try sent(named)["profile"] as? String, "default")
        XCTAssertEqual(named.continuing(in: "/elsewhere").profile, "default")

        // The list says which profile a conversation last ran under, when it is not the Mac's own.
        let listed = try JSONDecoder().decode([SessionSummary].self, from: Data(#"[{"harness":"claude-code","id":"s1","cwd":"/w","profile":"abc123def0"},{"harness":"claude-code","id":"s2","cwd":"/w"}]"#.utf8))
        XCTAssertEqual(listed.map(\.profile), ["abc123def0", nil])

        // The profiles as the Mac lists them (`GET /profiles`): what is needed to choose between them, the rest left.
        struct Reply: Decodable { let agents: [String: ProfileChoices] }
        let agents = try JSONDecoder().decode(Reply.self, from: Data(#"""
        {"agents":{"claude-code":{"current":"abc123def0","creatable":true,"profiles":[
            {"id":"default","name":"Default","kind":"subscription","createdAt":0,"account":"me@example.com"},
            {"id":"abc123def0","name":"cwork1","kind":"subscription","createdAt":1,"color":"violet","proxy":{"server":"http://proxy.example:8080","sealed":true},"exit":{"ip":"203.0.113.9","place":"Tokyo"}},
            {"id":"abc123def1","name":"later","kind":"subscription","createdAt":2,"color":"a-colour-of-a-newer-mac"}]},
          "codex":{"current":"default","creatable":false,"profiles":[{"id":"default","name":"Default","kind":"subscription","createdAt":0}]}}}
        """#.utf8)).agents
        let claude = try XCTUnwrap(agents["claude-code"])
        XCTAssertTrue(claude.several)
        XCTAssertEqual(claude.offered, ProfileChoice(id: "abc123def0", name: "cwork1", color: .violet, proxy: ProxySetting(server: "http://proxy.example:8080", sealed: true), exit: ProxyExit(ip: "203.0.113.9", place: "Tokyo")))
        XCTAssertEqual(claude.profiles.map(\.who), ["me@example.com", "Not Signed In", "Not Signed In"])
        XCTAssertNil(claude.profiles[2].color)
        XCTAssertEqual(agents["codex"]?.several, false)
        XCTAssertEqual(agents["codex"]?.profiles.first?.who, "This Mac’s own")
        XCTAssertEqual(ProfileChoices(current: "gone000000", profiles: claude.profiles).offered?.id, "default")
    }

    // MARK: how far a turn has come, and what was sent (2026-10-08)

    func testTurnProgressAndSentRepliesParse() {
        XCTAssertEqual(TerminalEvent.parse(event: "progress", data: #"{"type":"progress","progress":{"tokens":1300,"way":"down"}}"#), .progress(TurnProgress(tokens: 1300)))
        XCTAssertEqual(TerminalEvent.parse(event: "progress", data: #"{"type":"progress","progress":null}"#), .progress(nil))
        XCTAssertEqual(TerminalEvent.parse(event: "sent", data: #"{"type":"sent","replies":[{"id":"r1","text":"你好","at":1700000000000,"files":1}]}"#),
                       .sent([SentReply(id: "r1", text: "你好", at: 1_700_000_000_000, files: 1)]))
        XCTAssertEqual(TerminalEvent.parse(event: "sent", data: #"{"type":"sent","replies":[]}"#), .sent([]))
    }

    /// What the agent waits for before it tries again, on the working row with its countdown (docs/simple-view-v0.md §5.26).
    func testWhatItWaitsForBeforeItTriesAgain() throws {
        XCTAssertEqual(TerminalEvent.parse(event: "retry", data: #"{"type":"retry","retry":{"text":"Waiting for API","retryAt":1700000127000,"attempt":null}}"#),
                       .retry(TerminalRetry(text: "Waiting for API", retryAt: 1_700_000_127_000)))
        XCTAssertEqual(TerminalEvent.parse(event: "retry", data: #"{"type":"retry","retry":null}"#), .retry(nil))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(TerminalRetry(text: "Waiting for API", retryAt: 1_700_000_127_000).line(at: now), "Waiting for API · retry in 2:07")
        XCTAssertEqual(TerminalRetry(text: "Rate Limited", retryAt: 1_700_000_008_400, attempt: "3/10").line(at: now), "Rate Limited · retry in 0:09 · 3/10")
        XCTAssertEqual(TerminalRetry(text: "API Error", retryAt: 1_699_999_999_000, attempt: "4/10").line(at: now), "API Error · retrying · 4/10")
        XCTAssertEqual(TerminalRetry(text: "Reconnecting", attempt: "2/5").line(at: now), "Reconnecting · 2/5")
        let info = try JSONDecoder().decode(TerminalInfo.self, from: Data(#"{"id":"t1","status":"working","retry":{"text":"No Response","retryAt":null,"attempt":"2/10"}}"#.utf8))
        XCTAssertEqual(info.retry, TerminalRetry(text: "No Response", attempt: "2/10"))
    }

    /// A list on the agent's own screen with all it says above its rows (docs/simple-view-v0.md §5.17).
    func testAListOffTheAgentsScreenParsesWithWhatItAsks() {
        let folder = #"{"type":"choices","choices":{"title":"Trust this folder? Codex can read, edit, and run files here.","options":[{"label":"Trust and continue"},{"label":"Quit"}],"selected":0,"text":"Folder access\n/tmp/w\nTrust this folder? Codex can read, edit, and run files here."}}"#
        let asked = ScreenChoices(title: "Trust this folder? Codex can read, edit, and run files here.", options: [.init(label: "Trust and continue"), .init(label: "Quit")], selected: 0,
                                  text: "Folder access\n/tmp/w\nTrust this folder? Codex can read, edit, and run files here.")
        XCTAssertEqual(TerminalEvent.parse(event: "choices", data: folder), .choices(asked))
        // The card's lines: the screen's own, the question marked among them.
        XCTAssertEqual(asked.said.map(\.text), ["Folder access", "/tmp/w", "Trust this folder? Codex can read, edit, and run files here."])
        XCTAssertEqual(asked.said.map(\.asks), [false, false, true])
        // A list with a title alone (a service that says no more, Codex's `/model`): the title is the card's one line.
        let model = #"{"type":"choices","choices":{"title":"Select Model and Effort","options":[{"label":"gpt-6-sol","detail":"Frontier model"}],"selected":0}}"#
        XCTAssertEqual(TerminalEvent.parse(event: "choices", data: model), .choices(ScreenChoices(title: "Select Model and Effort", options: [.init(label: "gpt-6-sol", detail: "Frontier model")], selected: 0)))
        XCTAssertEqual(ScreenChoices.said(title: "Select Model and Effort", text: nil), [.init(id: 0, text: "Select Model and Effort", asks: true)])
        XCTAssertEqual(ScreenChoices.said(title: "", text: nil), [])
        // Lines that do not hold the title as one of them (it was cut short): the first stands for it; blank ones go.
        XCTAssertEqual(ScreenChoices.said(title: "A long question that was cu", text: "A long question that was cut\n\n  and what it means ").map(\.asks), [true, false])
        XCTAssertEqual(TerminalEvent.parse(event: "choices", data: #"{"type":"choices","choices":null}"#), .choices(nil))
    }

    func testTurnTokensReadAsTheAgentsOwnLine() {
        XCTAssertNil(RecordDisplay.turnTokens(nil))
        XCTAssertNil(RecordDisplay.turnTokens(TurnProgress(tokens: 0)))
        XCTAssertEqual(RecordDisplay.turnTokens(TurnProgress(tokens: 1)), "↓ 1 token")
        XCTAssertEqual(RecordDisplay.turnTokens(TurnProgress(tokens: 250)), "↓ 250 tokens")
        XCTAssertEqual(RecordDisplay.turnTokens(TurnProgress(tokens: 1300)), "↓ 1.3k tokens")
        XCTAssertEqual(RecordDisplay.turnTokens(TurnProgress(tokens: 2000)), "↓ 2k tokens")
        XCTAssertEqual(RecordDisplay.turnTokens(TurnProgress(tokens: 12_500, way: "up")), "↑ 12.5k tokens")
        XCTAssertEqual(RecordDisplay.turnTokens(TurnProgress(tokens: 123_456)), "↓ 123k tokens")
        XCTAssertEqual(RecordDisplay.turnTokens(TurnProgress(tokens: 1_200_000)), "↓ 1.2M tokens")
    }

    func testSentRepliesStandAtTheRecordsEndUntilItHoldsThem() {
        let said = RecordItem(id: "10", kind: .user, at: 1_000, text: "把重试次数改成 3")
        let answer = RecordItem(id: "20", kind: .answer, at: 2_000, text: "改好了。")
        let reply = SentReply(id: "r1", text: "顺便把测试也跑一遍", at: 10_000)
        let waiting = SentReply.appended(to: [said, answer], sent: [reply], working: true)
        XCTAssertEqual(waiting.map(\.id), ["10", "20", "sent-r1"])
        XCTAssertEqual(waiting.last.map { [$0.kind == .user, $0.queued, $0.text == reply.text, $0.at == 10_000] }, [true, true, true, true])
        XCTAssertEqual(SentReply.appended(to: [said, answer], sent: [reply], working: false).last?.queued, false)
        // The record holds it (its page came before the service's word that it does): shown once.
        let held = RecordItem(id: "30", kind: .user, at: 10_400, text: "顺便把测试也跑一遍")
        XCTAssertEqual(SentReply.appended(to: [said, answer, held], sent: [reply], working: true).map(\.id), ["10", "20", "30"])
        // The same words said before it was sent are another message; an answer with those words is not yours.
        let before = RecordItem(id: "5", kind: .user, at: 1_000, text: "顺便把测试也跑一遍")
        XCTAssertEqual(SentReply.appended(to: [before, answer], sent: [reply], working: false).map(\.id), ["5", "20", "sent-r1"])
        XCTAssertEqual(SentReply.appended(to: [RecordItem(id: "40", kind: .answer, at: 10_400, text: reply.text)], sent: [reply], working: false).count, 2)
        // One that went with files reads otherwise in the record: the time decides.
        let withFile = SentReply(id: "r2", text: "看这张 /tmp/a.png", at: 20_000, files: 1)
        XCTAssertEqual(SentReply.appended(to: [RecordItem(id: "50", kind: .user, at: 20_300, text: "看这张 [Image #1]", images: 1)], sent: [withFile], working: false).map(\.id), ["50"])
        XCTAssertEqual(SentReply.appended(to: [said], sent: [], working: true), [said])
    }

    func testANoticeGoesWhereItsTimePutsItFirstWhenOlderThanAll() {
        let items = [RecordItem(id: "u", kind: .user, at: 2_000, text: "自托管 chromium 吧"), RecordItem(id: "a", kind: .answer, at: 3_000)]
        let notice = { (at: Int64) in ScreenNotice(id: "n\(at)", text: "Set model", at: at) }
        XCTAssertEqual(ScreenNotice.placed(in: items, notices: [notice(2_500)]).map(\.id), ["u", "notice-n2500", "a"])
        XCTAssertEqual(ScreenNotice.placed(in: items, notices: [notice(1_000)]).map(\.id), ["notice-n1000", "u", "a"])
        XCTAssertEqual(ScreenNotice.placed(in: items, notices: [notice(9_000)]).map(\.id), ["u", "a", "notice-n9000"])
        XCTAssertEqual(ScreenNotice.placed(in: [], notices: [notice(1_000)]).map(\.id), ["notice-n1000"])
    }

    /// 2026-11-08, user's picture of `:codex-file-citation{…}` shown as is on the phone: the service takes a citation
    /// out of the text and names the file; the screen shows it as a file to open.
    func testAnAnswersFiles() throws {
        let page = #"[{"type":"answer","id":"5","ts":1,"text":"做好了。","files":[{"path":"/Users/you/out/cyber_alive_oauth_65.xlsx","kind":"workbook"},{"path":"/Users/you/notes.md"}]},{"type":"answer","id":"9","ts":2,"text":"没有文件。"}]"#
        let items = try JSONDecoder().decode([RecordItem].self, from: Data(page.utf8))
        XCTAssertEqual(items[0].files.map(\.name), ["cyber_alive_oauth_65.xlsx", "notes.md"])
        XCTAssertEqual(items[0].files.map(\.folder), ["/Users/you/out", "/Users/you"])
        XCTAssertEqual(items[0].files.map(\.kindWord), ["Workbook", nil])
        XCTAssertEqual(RecordFile(path: "/a/b.py", kind: "source_code").kindWord, "Source Code")
        XCTAssertEqual(RecordFile(path: "/a/b.py", kind: "").kindWord, nil)
        XCTAssertEqual(items[1].files, [])
    }

    /// #5258: representative variant IDs (e.g. `agy`'s `gemini-4-neon-high`) prefer the matching offer's `.name`
    /// (`Gemini 4 Neon`) so the bottom bar doesn't show `Gemini 4 Neon High · XHigh`, falling back to `ModelName.display`.
    func testModelLabelPrefersMatchingOfferName() {
        let options = [
            TerminalModelOption(id: "gemini-4-neon-high", name: "Gemini 4 Neon", efforts: ["low", "medium", "high", "xhigh"]),
            TerminalModelOption(id: "claude-opus-5-5", name: "Opus 5.5"),
        ]
        XCTAssertEqual(RecordDisplay.modelLabel("gemini-4-neon-high", in: options), "Gemini 4 Neon")
        XCTAssertEqual(RecordDisplay.modelLabel("claude-opus-5-5", in: options), "Opus 5.5")
        XCTAssertEqual(RecordDisplay.modelLabel("claude-sonnet-4-6", in: options), "Sonnet 4.6")
        XCTAssertNil(RecordDisplay.modelLabel(nil, in: options))
    }

    /// #5887: subagent models, RecordStep.subagentId, SubagentResolver matching/merging/nesting, and API routes.
    func testSubagentModelsResolverAndRoutes() async throws {
        // 1) RecordStep.subagentId decoding (present, empty, omitted)
        let stepsJson = #"[{"kind":"agent","text":"API Auditor","subagentId":"sub-1"},{"kind":"agent","text":"Other","subagentId":""},{"kind":"read","text":"a.swift"}]"#
        let steps = try JSONDecoder().decode([RecordStep].self, from: Data(stepsJson.utf8))
        XCTAssertEqual(steps.map(\.subagentId), ["sub-1", nil, nil])

        // 2) SubagentSummary & SubagentRecord decoding (including live-only record without `session` and unknown status)
        let recordJson = """
        {
          "subagent": {
            "id": "sub-1",
            "parentId": "root-sess",
            "name": "API Auditor",
            "type": "Explore",
            "status": "running",
            "startedAt": 10000,
            "updatedAt": 22000,
            "steps": 3,
            "summary": "Grep auth.ts",
            "model": "claude-sonnet-4-6",
            "activity": {"tool": "Grep", "target": "src/auth.ts"}
          },
          "items": [
            {"type": "user", "id": "1", "ts": 10000, "text": "Audit routes"},
            {"type": "work", "id": "2", "ts": 12000, "secs": 5, "steps": [{"kind": "search", "text": "auth"}]}
          ],
          "more": false,
          "cursor": 0,
          "rev": "live-1",
          "plan": [],
          "usage": null,
          "mode": null
        }
        """
        let decoded = try JSONDecoder().decode(SubagentRecord.self, from: Data(recordJson.utf8))
        XCTAssertEqual(decoded.subagent.id, "sub-1")
        XCTAssertEqual(decoded.subagent.status, .running)
        XCTAssertEqual(decoded.subagent.durationSeconds(nowMs: 34_000), 24)
        XCTAssertEqual(decoded.subagent.activityLine, "Search src/auth.ts")
        XCTAssertEqual(decoded.items.count, 2)

        let unknownStatus = try JSONDecoder().decode(SubagentSummary.self, from: Data(#"{"id":"s2","parentId":"root","name":"","type":"worker","status":"future_state","startedAt":1000,"updatedAt":5000}"#.utf8))
        XCTAssertEqual(unknownStatus.status, .done)
        XCTAssertEqual(unknownStatus.name, "worker")
        XCTAssertEqual(unknownStatus.durationSeconds(nowMs: 99_000), 4)

        // 3) SubagentResolver matching, merging, siblings, nested breadcrumbs (+ cycle safety), and running banner
        let rootSub1 = decoded.subagent
        let rootSub2 = SubagentSummary(id: "sub-2", parentId: "root-sess", name: "UI Reviewer", type: "reviewer", status: .done, startedAt: 11_000, updatedAt: 19_000, steps: 2)
        let grandChild = SubagentSummary(id: "sub-1a", parentId: "sub-1", name: "Token Checker", type: "Explore", status: .running, startedAt: 15_000, updatedAt: 16_000)
        let all = [rootSub1, rootSub2, grandChild]

        XCTAssertEqual(SubagentResolver.match(step: RecordStep(kind: .agent, text: "anything", subagentId: "sub-2"), in: all)?.id, "sub-2")
        XCTAssertEqual(SubagentResolver.match(step: RecordStep(kind: .agent, text: "ui reviewer"), in: all)?.id, "sub-2")
        XCTAssertNil(SubagentResolver.match(step: RecordStep(kind: .read, text: "UI Reviewer"), in: all))

        let merged = SubagentResolver.merged(
            disk: [rootSub2],
            live: [TerminalSubagent(id: "sub-2", type: "reviewer", name: "UI Reviewer", doing: "Read View.swift"),
                   TerminalSubagent(id: "sub-3", type: "Explore", name: "Fresh Agent", doing: "Grep foo")],
            parentSessionId: "root-sess",
            nowMs: 30_000
        )
        XCTAssertEqual(merged.map(\.id), ["sub-2", "sub-3"])
        XCTAssertEqual(merged[0].status, .running)
        XCTAssertEqual(merged[0].summary, "Read View.swift")
        XCTAssertEqual(merged[1].parentId, "root-sess")

        XCTAssertEqual(SubagentResolver.siblings(of: "sub-1", in: all, rootSessionId: "root-sess").map(\.id), ["sub-1", "sub-2"])
        XCTAssertEqual(SubagentResolver.siblings(of: "sub-1a", in: all, rootSessionId: "root-sess").map(\.id), ["sub-1a"])
        XCTAssertEqual(SubagentResolver.breadcrumbs(for: "sub-1a", in: all, rootSessionId: "root-sess").map(\.id), ["sub-1", "sub-1a"])
        XCTAssertEqual(SubagentResolver.breadcrumbs(for: "sub-1", in: all, rootSessionId: "root-sess").map(\.id), ["sub-1"])

        // Cycle protection in breadcrumbs
        let cycA = SubagentSummary(id: "a", parentId: "b", name: "A")
        let cycB = SubagentSummary(id: "b", parentId: "a", name: "B")
        XCTAssertEqual(SubagentResolver.breadcrumbs(for: "a", in: [cycA, cycB], rootSessionId: "root").count, 2)

        let banner = SubagentResolver.runningBanner(
            live: [TerminalSubagent(id: "sub-live", type: "Explore", name: "Extra")],
            all: all
        )
        XCTAssertEqual(banner?.count, 3)
        XCTAssertEqual(banner?.title, "3 subagents running")
        XCTAssertEqual(banner?.namesText, "API Auditor, Token Checker +1")
        XCTAssertNil(SubagentResolver.runningBanner(live: [], all: [rootSub2]))

        // 4) API routes + 404 compatibility for older daemons
        let transport = FakeTransport { req, _ in
            switch req.url?.path {
            case "/sessions/claude-code/root-sess/subagents":
                return (Data(#"{"subagents":[{"id":"sub-1","parentId":"root-sess","name":"API Auditor","type":"Explore","status":"done","startedAt":1000,"updatedAt":2000}]}"#.utf8), httpResponse(req.url))
            case "/sessions/claude-code/root-sess/subagents/sub-1/record":
                return (Data(recordJson.utf8), httpResponse(req.url))
            case "/sessions/claude-code/root-sess/subagents/sub-1/steps/2/0":
                return (Data(#"{"text":"rg auth","out":"match"}"#.utf8), httpResponse(req.url))
            case "/sessions/claude-code/root-sess/subagents/sub-1/changes":
                return (Data(#"{"files":[{"path":"a.ts","added":2,"removed":1,"hunks":[]}]}"#.utf8), httpResponse(req.url))
            default:
                return (json(["error": "not found"]), httpResponse(req.url, status: 404))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)), transport: transport, token: "tok")
        let listed = try await api.sessionSubagents(harness: "claude-code", id: "root-sess")
        XCTAssertEqual(listed.map(\.id), ["sub-1"])
        let rec = try await api.subagentRecord(harness: "claude-code", id: "root-sess", subId: "sub-1", limit: 40, before: 999)
        XCTAssertEqual(rec.subagent.id, "sub-1")
        let stepDetail = try await api.subagentStep(harness: "claude-code", id: "root-sess", subId: "sub-1", work: "2", n: 0)
        XCTAssertEqual(stepDetail?.text, "rg auth")
        let diffs = try await api.subagentChanges(harness: "claude-code", id: "root-sess", subId: "sub-1", work: "2")
        XCTAssertEqual(diffs.map(\.path), ["a.ts"])
        // Older daemon 404 fallbacks
        let oldList = try await api.sessionSubagents(harness: "claude-code", id: "missing")
        XCTAssertTrue(oldList.isEmpty)
        let oldStep = try await api.subagentStep(harness: "claude-code", id: "missing", subId: "sub-1", work: "2", n: 0)
        XCTAssertNil(oldStep)
        let oldDiffs = try await api.subagentChanges(harness: "claude-code", id: "missing", subId: "sub-1")
        XCTAssertTrue(oldDiffs.isEmpty)
    }

    /// #5940: switching sibling tabs or sessions while an earlier request is in-flight must admit the new target's
    /// refresh immediately without being blocked or having `again` swallowed when the stale request cancels/returns.
    func testSubagentRefreshGateAdmitsNewTargetWhileOldInFlight() {
        var gate = SubagentRefreshGate()

        // 1) Target A begins fetching (gen 1)
        let genA = gate.advance()
        XCTAssertEqual(gate.begin(), genA)
        XCTAssertTrue(gate.isCurrent(genA))

        // Concurrent refresh for same target A coalesces via `again`
        XCTAssertNil(gate.begin())
        XCTAssertTrue(gate.takeAgain(for: genA))
        XCTAssertFalse(gate.takeAgain(for: genA))

        // 2) Switch to Target B while Target A is STILL in-flight (gen 2)
        let genB = gate.advance()
        XCTAssertNotEqual(genA, genB)
        XCTAssertFalse(gate.isCurrent(genA))
        XCTAssertTrue(gate.isCurrent(genB))
        // Target B MUST be admitted immediately (not blocked by Target A!)
        XCTAssertEqual(gate.begin(), genB)

        // 3) Stale Target A finishes / cancels — must NOT clear Target B's in-flight ownership
        XCTAssertFalse(gate.takeAgain(for: genA))
        gate.end(genA)
        // Target B is still in-flight, so a concurrent refresh for B still coalesces
        XCTAssertNil(gate.begin())
        XCTAssertTrue(gate.takeAgain(for: genB))

        // 4) Target B finishes cleanly and releases ownership
        gate.end(genB)
        XCTAssertEqual(gate.begin(), genB)
        gate.end(genB)

        // 5) Returning back to Target A gets a fresh monotonic generation (never collides with stale genA)
        let genA2 = gate.advance()
        XCTAssertNotEqual(genA2, genA)
        XCTAssertEqual(gate.begin(), genA2)
        gate.end(genA2)
    }

    /// #5984: `batchId` decoding + `running`/`turn` modal header scope narrowing + nested drill-down preservation.
    func testSubagentBatchIdAndScopedSiblings() throws {
        // 1) batchId decoding (present, whitespace-only -> nil, omitted -> nil) and preservation across live merge
        let withBatch = try JSONDecoder().decode(SubagentSummary.self, from: Data(#"{"id":"s1","parentId":"root","name":"A","type":"Explore","status":"done","startedAt":1000,"updatedAt":2000,"batchId":"turn-42"}"#.utf8))
        XCTAssertEqual(withBatch.batchId, "turn-42")
        let emptyBatch = try JSONDecoder().decode(SubagentSummary.self, from: Data(#"{"id":"s2","parentId":"root","name":"B","type":"Explore","status":"done","startedAt":1000,"updatedAt":2000,"batchId":"   "}"#.utf8))
        XCTAssertNil(emptyBatch.batchId)
        let noBatch = try JSONDecoder().decode(SubagentSummary.self, from: Data(#"{"id":"s3","parentId":"root","name":"C","type":"Explore","status":"done","startedAt":1000,"updatedAt":2000}"#.utf8))
        XCTAssertNil(noBatch.batchId)

        let merged = SubagentResolver.merged(
            disk: [withBatch],
            live: [TerminalSubagent(id: "s1", type: "Explore", name: "A", doing: "Grep foo")],
            parentSessionId: "root",
            nowMs: 3000
        )
        XCTAssertEqual(merged.first?.batchId, "turn-42")

        // 2) Running scope: locks initial running IDs even after one finishes, merges newly running, excludes old history
        let oldDone = SubagentSummary(id: "old-1", parentId: "root", name: "Old Done", status: .done, startedAt: 100, updatedAt: 200, batchId: "b-old")
        let runAFinished = SubagentSummary(id: "run-a", parentId: "root", name: "Run A", status: .done, startedAt: 1000, updatedAt: 1500, batchId: "b-now")
        let runBStill = SubagentSummary(id: "run-b", parentId: "root", name: "Run B", status: .running, startedAt: 1001, updatedAt: 1600, batchId: "b-now")
        let runCNew = SubagentSummary(id: "run-c", parentId: "root", name: "Run C", status: .running, startedAt: 1700, updatedAt: 1700, batchId: "b-now")
        let nestedChild = SubagentSummary(id: "child-1", parentId: "run-a", name: "Child 1", status: .done, startedAt: 1200, updatedAt: 1300)
        let nestedChild2 = SubagentSummary(id: "child-2", parentId: "run-a", name: "Child 2", status: .running, startedAt: 1250, updatedAt: 1400)
        let all = [oldDone, runAFinished, runBStill, runCNew, nestedChild, nestedChild2]

        let banner = SubagentResolver.runningBanner(live: [], all: [oldDone, runBStill, runCNew])
        XCTAssertEqual(banner?.ids, ["run-b", "run-c"])

        let runningScope = SubagentScope.running(initialIds: ["run-a", "run-b"])
        XCTAssertEqual(
            SubagentResolver.scopedSiblings(of: "run-a", scope: runningScope, in: all, rootSessionId: "root").map(\.id),
            ["run-a", "run-b", "run-c"],
            "retains finished run-a, dynamically includes newly running run-c, excludes old-1"
        )

        // 3) Turn scope: same RecordItem peers + same non-empty batchId, never pulls unrelated old subagents
        let soloNilBatch = SubagentSummary(id: "solo", parentId: "root", name: "Solo", status: .done, startedAt: 500, updatedAt: 600, batchId: nil)
        let otherNilBatch = SubagentSummary(id: "other-nil", parentId: "root", name: "Other", status: .done, startedAt: 400, updatedAt: 450, batchId: nil)
        let turnPool = [oldDone, otherNilBatch, soloNilBatch, runAFinished, runBStill, runCNew]

        XCTAssertEqual(
            SubagentResolver.scopedSiblings(of: "solo", scope: .turn(peerIds: ["solo"]), in: turnPool, rootSessionId: "root").map(\.id),
            ["solo"],
            "single timeline subagent without shared batchId shows only itself"
        )
        XCTAssertEqual(
            SubagentResolver.scopedSiblings(of: "run-a", scope: .turn(peerIds: ["run-a", "run-b"]), in: turnPool, rootSessionId: "root").map(\.id),
            ["run-a", "run-b", "run-c"],
            "same-RecordItem peers plus same non-empty batchId sibling, excluding oldDone and otherNilBatch"
        )

        // 4) Nested drill-down shows parent's direct children + breadcrumbs regardless of top-level scope
        XCTAssertEqual(
            SubagentResolver.scopedSiblings(of: "child-1", scope: runningScope, in: all, rootSessionId: "root").map(\.id),
            ["child-1", "child-2"]
        )
        XCTAssertEqual(
            SubagentResolver.breadcrumbs(for: "child-1", in: all, rootSessionId: "root").map(\.id),
            ["run-a", "child-1"]
        )
    }

    func testRecordPageStateDropsLateEarlierAfterRewindAndAllowsNormalOrderAndOverlap() throws {
        func makeItems(_ range: Range<Int>) -> [RecordItem] {
            range.map { idx in
                RecordItem(id: "\(idx)", kind: .user, at: Int64(1_000 + idx), text: "item-\(idx)")
            }
        }

        let oldTail = makeItems(140..<200)
        let oldEarlier = makeItems(60..<140)
        let rewoundTail = makeItems(0..<20)

        // 1) Late `earlier()` race (#8141/#8147): 200 -> old tail 140..199 -> earlier(before: 140) in flight ->
        //    /rewind shrinks to 20 items 0..19 arrives FIRST -> stale earlier(60..139) arrives LATE -> discarded!
        var lateState = RecordPageState()
        XCTAssertTrue(lateState.takeTail(items: oldTail, cursor: 140, more: true))
        let epochAfterInitial = lateState.pageEpoch
        let staleTicket = try XCTUnwrap(lateState.beginEarlier())
        XCTAssertEqual(staleTicket.pageEpoch, epochAfterInitial)
        XCTAssertEqual(staleTicket.before, 140)
        XCTAssertTrue(lateState.loadingEarlier)

        // Rewind shrinks to 20 items (full replacement increments pageEpoch, resets loadingEarlier, sets more=false)
        XCTAssertTrue(lateState.takeTail(items: rewoundTail, cursor: 0, more: false))
        XCTAssertGreaterThan(lateState.pageEpoch, epochAfterInitial)
        XCTAssertFalse(lateState.loadingEarlier)
        XCTAssertEqual(lateState.items.count, 20)
        XCTAssertEqual(lateState.items.first?.text, "item-0")
        XCTAssertFalse(lateState.more)
        XCTAssertEqual(lateState.cursor, 0)

        // Late earlier(60..139) arrives after rewind -> MUST be discarded; no resurrected items, more stays false, no error
        XCTAssertFalse(lateState.applyEarlier(items: oldEarlier, cursor: 60, more: true, ticket: staleTicket))
        XCTAssertFalse(lateState.shouldReportEarlierError(for: staleTicket))
        lateState.finishEarlier(staleTicket)
        XCTAssertFalse(lateState.loadingEarlier)
        XCTAssertEqual(lateState.items.count, 20)
        XCTAssertEqual(lateState.items.first?.text, "item-0")
        XCTAssertEqual(lateState.items.last?.text, "item-19")
        XCTAssertFalse(lateState.more)
        XCTAssertEqual(lateState.cursor, 0)
        XCTAssertNil(lateState.beginEarlier())

        // 2) Reverse / normal order control: earlier(60..139) arrives BEFORE /rewind tail 0..19
        var normalState = RecordPageState()
        XCTAssertTrue(normalState.takeTail(items: oldTail, cursor: 140, more: true))
        let normalTicket = try XCTUnwrap(normalState.beginEarlier())
        XCTAssertTrue(normalState.applyEarlier(items: oldEarlier, cursor: 60, more: true, ticket: normalTicket))
        normalState.finishEarlier(normalTicket)
        XCTAssertFalse(normalState.loadingEarlier)
        XCTAssertEqual(normalState.items.count, 140)
        XCTAssertEqual(normalState.items.first?.text, "item-60")
        XCTAssertEqual(normalState.cursor, 60)
        XCTAssertTrue(normalState.more)

        XCTAssertTrue(normalState.takeTail(items: rewoundTail, cursor: 0, more: false))
        XCTAssertEqual(normalState.items.count, 20)
        XCTAssertEqual(normalState.items.first?.text, "item-0")
        XCTAssertEqual(normalState.cursor, 0)
        XCTAssertFalse(normalState.more)

        // 3) Overlapping live tail growth while `earlier()` is in flight MUST preserve pageEpoch & allow earlier merge (#8154)
        var overlapState = RecordPageState()
        XCTAssertTrue(overlapState.takeTail(items: oldTail, cursor: 140, more: true))
        let t1 = try XCTUnwrap(overlapState.beginEarlier())
        XCTAssertTrue(overlapState.applyEarlier(items: oldEarlier, cursor: 60, more: true, ticket: t1))
        overlapState.finishEarlier(t1)
        let epochBeforeOverlap = overlapState.pageEpoch
        let t2 = try XCTUnwrap(overlapState.beginEarlier())
        XCTAssertEqual(t2.before, 60)
        XCTAssertTrue(overlapState.loadingEarlier)

        let grownTail = makeItems(145..<206)
        XCTAssertFalse(overlapState.takeTail(items: grownTail, cursor: 145, more: true), "Overlapping tail must merge, not replace")
        XCTAssertEqual(overlapState.pageEpoch, epochBeforeOverlap)
        XCTAssertTrue(overlapState.loadingEarlier)
        XCTAssertEqual(overlapState.cursor, 60)
        XCTAssertTrue(overlapState.applyEarlier(items: makeItems(0..<60), cursor: 0, more: false, ticket: t2))
        overlapState.finishEarlier(t2)
        XCTAssertFalse(overlapState.loadingEarlier)
        XCTAssertEqual(overlapState.items.count, 206)
        XCTAssertEqual(overlapState.items.first?.text, "item-0")
        XCTAssertEqual(overlapState.items.last?.text, "item-205")
        XCTAssertFalse(overlapState.more)
        XCTAssertEqual(overlapState.cursor, 0)

        // 3b) First-page in-place live update while initial `earlier(140)` is in flight (#8168):
        //     same anchor (first == earliest == 140, same id & at, same cursor & more) MUST update items in place
        //     without bumping pageEpoch or clearing loadingEarlier, so in-flight earlier(140) still merges cleanly!
        var liveFirstPage = RecordPageState()
        XCTAssertTrue(liveFirstPage.takeTail(items: oldTail, cursor: 140, more: true))
        let liveEpoch = liveFirstPage.pageEpoch
        let liveTicket = try XCTUnwrap(liveFirstPage.beginEarlier())
        XCTAssertTrue(liveFirstPage.loadingEarlier)

        var updatedTail = oldTail
        updatedTail[updatedTail.count - 1] = RecordItem(id: "199", kind: .answer, at: 1_199, text: "item-199-streamed")
        XCTAssertFalse(liveFirstPage.takeTail(items: updatedTail, cursor: 140, more: true), "Same-anchor live tail update must not trigger full replacement")
        XCTAssertEqual(liveFirstPage.pageEpoch, liveEpoch)
        XCTAssertTrue(liveFirstPage.loadingEarlier)
        XCTAssertEqual(liveFirstPage.items.last?.text, "item-199-streamed")
        XCTAssertTrue(liveFirstPage.applyEarlier(items: oldEarlier, cursor: 60, more: true, ticket: liveTicket))
        liveFirstPage.finishEarlier(liveTicket)
        XCTAssertFalse(liveFirstPage.loadingEarlier)
        XCTAssertEqual(liveFirstPage.items.count, 140)
        XCTAssertEqual(liveFirstPage.items.first?.text, "item-60")
        XCTAssertEqual(liveFirstPage.items.last?.text, "item-199-streamed")
        XCTAssertEqual(liveFirstPage.cursor, 60)

        // Control: same offset/cursor/more but DIFFERENT anchor timestamp (in-place rewrite) MUST still replace & bump epoch!
        let rewrittenAnchorTail = (140..<200).map { idx in
            RecordItem(id: "\(idx)", kind: .user, at: Int64(9_999 + idx), text: "rewritten-\(idx)")
        }
        var rewriteCheck = RecordPageState()
        XCTAssertTrue(rewriteCheck.takeTail(items: oldTail, cursor: 140, more: true))
        let rewriteTicket = try XCTUnwrap(rewriteCheck.beginEarlier())
        XCTAssertTrue(rewriteCheck.takeTail(items: rewrittenAnchorTail, cursor: 140, more: true))
        XCTAssertFalse(rewriteCheck.loadingEarlier)
        XCTAssertFalse(rewriteCheck.applyEarlier(items: oldEarlier, cursor: 60, more: true, ticket: rewriteTicket))

        // 4) Same-cursor return control (#8156): old earlier(C=140) in flight -> rewind to 20 -> regrow back to cursor C=140 ->
        //    new earlier(C=140) in flight -> stale old earlier(140) succeeds OR fails MUST NOT touch items/more/cursor/error
        //    and MUST NOT clear new earlier's loadingEarlier; new earlier(140) merges strictly ONCE!
        var sameCursor = RecordPageState()
        XCTAssertTrue(sameCursor.takeTail(items: oldTail, cursor: 140, more: true))
        let oldTicketC = try XCTUnwrap(sameCursor.beginEarlier())
        XCTAssertTrue(sameCursor.loadingEarlier)

        // Rewind to 20 items -> full replacement resets loadingEarlier
        XCTAssertTrue(sameCursor.takeTail(items: rewoundTail, cursor: 0, more: false))
        XCTAssertFalse(sameCursor.loadingEarlier)

        // Regrow back to tail starting at same cursor C=140 (different rewritten items)
        let regrownTail = (140..<200).map { idx in
            RecordItem(id: "\(idx)", kind: .user, at: Int64(9_000 + idx), text: "new-item-\(idx)")
        }
        let regrownEarlier = (60..<140).map { idx in
            RecordItem(id: "\(idx)", kind: .user, at: Int64(9_000 + idx), text: "new-item-\(idx)")
        }
        XCTAssertTrue(sameCursor.takeTail(items: regrownTail, cursor: 140, more: true))
        let newTicketC = try XCTUnwrap(sameCursor.beginEarlier())
        XCTAssertEqual(newTicketC.before, 140)
        XCTAssertNotEqual(newTicketC.pageEpoch, oldTicketC.pageEpoch)
        XCTAssertNotEqual(newTicketC.requestToken, oldTicketC.requestToken)
        XCTAssertTrue(sameCursor.loadingEarlier)

        // Stale old earlier(140) finishes (either success OR error) while new earlier(140) is still in flight
        XCTAssertFalse(sameCursor.applyEarlier(items: oldEarlier, cursor: 60, more: true, ticket: oldTicketC))
        XCTAssertFalse(sameCursor.shouldReportEarlierError(for: oldTicketC))
        sameCursor.finishEarlier(oldTicketC)
        XCTAssertTrue(sameCursor.loadingEarlier, "Stale old earlier(C) MUST NOT prematurely clear new earlier(C)'s loadingEarlier")
        XCTAssertEqual(sameCursor.items.count, 60)
        XCTAssertEqual(sameCursor.items.first?.text, "new-item-140")
        XCTAssertEqual(sameCursor.cursor, 140)
        XCTAssertTrue(sameCursor.more)

        // New earlier(140) returns -> merges strictly ONCE and restores loadingEarlier = false
        XCTAssertTrue(sameCursor.applyEarlier(items: regrownEarlier, cursor: 60, more: true, ticket: newTicketC))
        XCTAssertTrue(sameCursor.shouldReportEarlierError(for: newTicketC) == false) // cursor moved from 140 -> 60
        sameCursor.finishEarlier(newTicketC)
        XCTAssertFalse(sameCursor.loadingEarlier)
        XCTAssertEqual(sameCursor.items.count, 140)
        XCTAssertEqual(sameCursor.items.first?.text, "new-item-60")
        XCTAssertEqual(sameCursor.cursor, 60)
        XCTAssertTrue(sameCursor.more)

        // 5) Session switch / reset() AND cursor mismatch both reject stale earlier tickets & errors
        var resetState = RecordPageState()
        XCTAssertTrue(resetState.takeTail(items: oldTail, cursor: 140, more: true))
        let beforeResetTicket = try XCTUnwrap(resetState.beginEarlier())
        let wrongCursorTicket = RecordPageState.EarlierTicket(
            pageEpoch: beforeResetTicket.pageEpoch,
            before: 999,
            requestToken: beforeResetTicket.requestToken
        )
        XCTAssertFalse(resetState.applyEarlier(items: oldEarlier, cursor: 60, more: true, ticket: wrongCursorTicket))
        XCTAssertFalse(resetState.shouldReportEarlierError(for: wrongCursorTicket))
        resetState.reset()
        XCTAssertFalse(resetState.loadingEarlier)
        XCTAssertFalse(resetState.applyEarlier(items: oldEarlier, cursor: 60, more: true, ticket: beforeResetTicket))
        XCTAssertFalse(resetState.shouldReportEarlierError(for: beforeResetTicket))
        resetState.finishEarlier(beforeResetTicket)
        XCTAssertTrue(resetState.items.isEmpty)
        XCTAssertFalse(resetState.more)
    }

    func testPaginatedRecordReadsBypassReadCoalescerForSameCursor() async throws {
        // #8156/#8172: With ReadCoalescer enabled (as in AppModel), concurrent `before != nil` reads with the same
        // cursor `C` (e.g. stale pre-rewind `earlier(C)` still in flight when post-rewind `earlier(C)` fires) MUST
        // issue independent HTTP requests and NEVER coalesce onto the stale flight for both session & subagent records,
        // while `before == nil` tail reads remain eligible for coalescing.
        actor StagedRecordTransport: HTTPTransport {
            var calls = 0
            var paused: [Int: CheckedContinuation<Void, Never>] = [:]
            let holdSecond: Bool
            let firstData: Data
            let secondData: Data
            let failFirst: Bool

            init(firstData: Data, secondData: Data, failFirst: Bool, holdSecond: Bool) {
                self.firstData = firstData
                self.secondData = secondData
                self.failFirst = failFirst
                self.holdSecond = holdSecond
            }

            func waitForCalls(_ target: Int) async {
                for _ in 0..<400 where calls < target {
                    try? await Task.sleep(for: .milliseconds(2))
                }
            }

            func release(_ index: Int) {
                paused.removeValue(forKey: index)?.resume()
            }

            func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
                fatalError("unused")
            }

            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                calls += 1
                let idx = calls
                if idx == 1 {
                    await withCheckedContinuation { paused[1] = $0 }
                    let status = failFirst ? 400 : 200
                    let body = failFirst ? Data(#"{"error":"stale-failure"}"#.utf8) : firstData
                    return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
                if idx == 2, holdSecond {
                    await withCheckedContinuation { paused[2] = $0 }
                }
                return (secondData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }

        let oldSessionJSON = Data(#"{"session":\#(session),"items":[{"type":"user","id":"60","ts":1000,"text":"stale-60"}],"more":true,"cursor":60,"rev":"old"}"#.utf8)
        let freshSessionJSON = Data(#"{"session":\#(session),"items":[{"type":"user","id":"60","ts":9000,"text":"fresh-60"}],"more":true,"cursor":60,"rev":"new"}"#.utf8)
        let subMeta = #"{"id":"sub-1","parentId":"c1","name":"Sub","type":"subagent","status":"done","startedAt":1000,"updatedAt":2000}"#
        let oldSubJSON = Data(#"{"subagent":\#(subMeta),"items":[{"type":"user","id":"60","ts":1000,"text":"stale-sub-60"}],"more":true,"cursor":60,"rev":"old"}"#.utf8)
        let freshSubJSON = Data(#"{"subagent":\#(subMeta),"items":[{"type":"user","id":"60","ts":9000,"text":"fresh-sub-60"}],"more":true,"cursor":60,"rev":"new"}"#.utf8)

        for isSubagent in [false, true] {
            for failFirst in [false, true] {
                for firstFinishesFirst in [false, true] {
                    let transport = StagedRecordTransport(
                        firstData: isSubagent ? oldSubJSON : oldSessionJSON,
                        secondData: isSubagent ? freshSubJSON : freshSessionJSON,
                        failFirst: failFirst,
                        holdSecond: firstFinishesFirst
                    )
                    let joinedBox = LockedBox(0)
                    let coalescer = ReadCoalescer(joined: { _ in joinedBox.withLock { $0 += 1 } })
                    var api = AgentSwitchAPI(
                        endpoints: FixedEndpoint(.init(host: "example.invalid", port: 443, kind: .lan)),
                        transport: transport,
                        token: nil
                    )
                    api.coalescer = coalescer
                    let sharedAPI = api

                    let firstTask = Task<String, Error> {
                        if isSubagent {
                            return try await sharedAPI.subagentRecord(harness: "agy", id: "c1", subId: "sub-1", limit: 80, before: 140).items.first?.text ?? ""
                        } else {
                            return try await sharedAPI.sessionRecord(harness: "agy", id: "c1", limit: 80, before: 140).items.first?.text ?? ""
                        }
                    }
                    await transport.waitForCalls(1)

                    let secondTask = Task<String, Error> {
                        if isSubagent {
                            return try await sharedAPI.subagentRecord(harness: "agy", id: "c1", subId: "sub-1", limit: 80, before: 140).items.first?.text ?? ""
                        } else {
                            return try await sharedAPI.sessionRecord(harness: "agy", id: "c1", limit: 80, before: 140).items.first?.text ?? ""
                        }
                    }
                    await transport.waitForCalls(2)

                    XCTAssertEqual(joinedBox.withLock { $0 }, 0, "before != nil reads must NOT coalesce (sub=\(isSubagent), failFirst=\(failFirst), firstFirst=\(firstFinishesFirst))")
                    let totalCalls = await transport.calls
                    XCTAssertEqual(totalCalls, 2)

                    if firstFinishesFirst {
                        // Stale first flight completes first (200 stale or 400 error); second flight must still succeed with fresh data.
                        await transport.release(1)
                        if failFirst {
                            do {
                                _ = try await firstTask.value
                                XCTFail("Expected stale first call to fail")
                            } catch {
                                // expected
                            }
                        } else {
                            let firstText = try await firstTask.value
                            XCTAssertEqual(firstText, isSubagent ? "stale-sub-60" : "stale-60")
                        }
                        await transport.release(2)
                        let secondText = try await secondTask.value
                        XCTAssertEqual(secondText, isSubagent ? "fresh-sub-60" : "fresh-60")
                    } else {
                        // Second flight completes independently while first flight is still suspended on the network.
                        let secondText = try await secondTask.value
                        XCTAssertEqual(secondText, isSubagent ? "fresh-sub-60" : "fresh-60")
                        await transport.release(1)
                        _ = try? await firstTask.value
                    }
                }
            }

            // Control: `before == nil` tail reads still share ReadCoalescer as before.
            let tailTransport = StagedRecordTransport(
                firstData: isSubagent ? freshSubJSON : freshSessionJSON,
                secondData: isSubagent ? oldSubJSON : oldSessionJSON,
                failFirst: false,
                holdSecond: false
            )
            let tailJoined = LockedBox(0)
            let tailCoalescer = ReadCoalescer(joined: { _ in tailJoined.withLock { $0 += 1 } })
            var tailAPI = AgentSwitchAPI(
                endpoints: FixedEndpoint(.init(host: "example.invalid", port: 443, kind: .lan)),
                transport: tailTransport,
                token: nil
            )
            tailAPI.coalescer = tailCoalescer
            let sharedTailAPI = tailAPI

            let t1 = Task<String, Error> {
                if isSubagent {
                    return try await sharedTailAPI.subagentRecord(harness: "agy", id: "c1", subId: "sub-1", limit: 60).items.first?.text ?? ""
                } else {
                    return try await sharedTailAPI.sessionRecord(harness: "agy", id: "c1", limit: 60).items.first?.text ?? ""
                }
            }
            await tailTransport.waitForCalls(1)
            let t2 = Task<String, Error> {
                if isSubagent {
                    return try await sharedTailAPI.subagentRecord(harness: "agy", id: "c1", subId: "sub-1", limit: 60).items.first?.text ?? ""
                } else {
                    return try await sharedTailAPI.sessionRecord(harness: "agy", id: "c1", limit: 60).items.first?.text ?? ""
                }
            }
            for _ in 0..<200 where tailJoined.withLock({ $0 }) == 0 {
                try? await Task.sleep(for: .milliseconds(2))
            }
            await tailTransport.release(1)
            let r1 = try await t1.value
            let r2 = try await t2.value
            XCTAssertEqual(r1, isSubagent ? "fresh-sub-60" : "fresh-60")
            XCTAssertEqual(r2, r1)
            XCTAssertEqual(tailJoined.withLock { $0 }, 1, "before == nil tail reads should still coalesce (sub=\(isSubagent))")
            let tailCalls = await tailTransport.calls
            XCTAssertEqual(tailCalls, 1)
        }
    }
}
