import XCTest
@testable import AgentSwitchMacCore

/// Results and answers as Markdown blocks, sealed text with locks, search snippets and what a voice reads (ported from
/// the Kit's MarkdownTests, FeedTests, AttentionTests and AttachmentTests).
final class DispatchMarkdownTests: XCTestCase {
    func testBlocks() {
        let text = """
        # 结果
        已完成原任务：**登录** x.com。
        第二行紧跟着

        - 第一条
          续行
        - 第二条
          - 嵌套
        1. 一
        2) 二

        > 引用一
        > 引用二

        ```json
        {"a": 1}
        ```
        ---
        """
        XCTAssertEqual(DispatchMarkdown.blocks(text), [
            .heading(level: 1, text: "结果"),
            .paragraph("已完成原任务：**登录** x.com。\n第二行紧跟着"),
            .listItem(depth: 0, ordinal: nil, text: "第一条\n续行"),
            .listItem(depth: 0, ordinal: nil, text: "第二条"),
            .listItem(depth: 1, ordinal: nil, text: "嵌套"),
            .listItem(depth: 0, ordinal: 1, text: "一"),
            .listItem(depth: 0, ordinal: 2, text: "二"),
            .quote("引用一\n引用二"),
            .code(language: "json", text: "{\"a\": 1}"),
            .rule,
        ])
    }

    func testTablesAndUnterminatedFences() {
        let table = """
        | 模型 | 结果 |
        |---|:---:|
        | sonnet | ok |
        | opus | **flagged** |
        after
        """
        XCTAssertEqual(DispatchMarkdown.blocks(table), [
            .table(header: ["模型", "结果"], rows: [["sonnet", "ok"], ["opus", "**flagged**"]]),
            .paragraph("after"),
        ])
        XCTAssertEqual(DispatchMarkdown.blocks("```\nSSL: CERTIFICATE_VERIFY_FAILED\n"), [.code(language: nil, text: "SSL: CERTIFICATE_VERIFY_FAILED")])
        XCTAssertEqual(DispatchMarkdown.blocks("a | b without a separator"), [.paragraph("a | b without a separator")])
        XCTAssertEqual(DispatchMarkdown.blocks(""), [])
    }

    func testInlineKeepsTextDropsMarkersAndOnlyWebLinks() {
        let inline = DispatchMarkdown.inline("**原始报错** 在 `x.com` 上，见 [说明](https://example.com)")
        XCTAssertEqual(String(inline.characters), "原始报错 在 x.com 上，见 说明")
        XCTAssertEqual(inline.runs.first { $0.link != nil }?.link, URL(string: "https://example.com"))
        XCTAssertEqual(String(DispatchMarkdown.inline("![logo](https://tracker.example/p.png) text").characters), "logo text", "an image is only its alt text")
        XCTAssertEqual(String(DispatchMarkdown.inline("unbalanced **bold").characters), "unbalanced **bold")
        let schemes = DispatchMarkdown.inline("[重连](agentswitch://pair?p=x) [看](http://a.test) [js](javascript:alert(1))")
        XCTAssertEqual(schemes.runs.compactMap(\.link).map(\.absoluteString), ["http://a.test"], "only web links stay clickable")
    }

    func testFlattenedPreviewAndLocks() {
        let token = "enc:v1:" + String(repeating: "a_b", count: 10)
        let flat = String(DispatchMarkdown.flattened("## 摘要\n- 一 \(token)\n- 二\n\n```\ncode\n```\n| a | b |\n|---|---|\n| 1 | 2 |").characters)
        XCTAssertEqual(flat, "摘要\n• 一 🔒密文\n• 二\ncode\na · b\n1 · 2")
    }

    func testBoldBesideChinesePunctuation() {
        for (source, bold) in [("**未解决阻塞。**本次只读查询", "未解决阻塞。"), ("结论是**「正常」**。", "「正常」"),
                               // Code at the bold's end, then punctuation or a letter (user #3826).
                               ("编号 **`pbw-a8875ce8`**；下一步", "pbw-a8875ce8"), ("**都已识别为 `none`**：读出", "都已识别为 none"),
                               ("维护 **1 个 `config.yaml`**(放进", "1 个 config.yaml"), ("**`x`**中文", "x"),
                               ("见**`x`**即可", "x"), ("**`x`**后", "x"), ("前**`x`**", "x"), ("**`a`**，**`b`**。", "ab")] {
            let out = DispatchMarkdown.inline(source)
            let text = String(out.characters)
            XCTAssertFalse(text.contains("*"), text)
            XCTAssertFalse(text.contains("\u{200B}"), text)
            let strong = out.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
                .map { String(out[$0.range].characters) }.joined()
            XCTAssertEqual(strong, bold)
        }
    }

    func testSealedMessageReadsWithoutTheLegendOrLongTokens() {
        let token = "enc:v1:" + String(repeating: "A", count: 80) + "xyz789"
        let stored = "登录 https://fin.example.test 用 \(token) 查报表\n\n[AgentSwitch sealed the credentials in this message. The following field names …]\nCandidate record layout: password\n- \(token): password → fin.example.test"
        XCTAssertEqual(DispatchMessageDisplay.readable(stored), "登录 https://fin.example.test 用 🔒密文 查报表")
        XCTAssertEqual(DispatchMessageDisplay.readable("\(token) \(token)"), "🔒密文 🔒密文")
        XCTAssertEqual(DispatchMessageDisplay.readable("enc:v1:short"), "enc:v1:short", "only real-looking tokens are shortened")
    }

    func testMultipartBody() {
        let body = DispatchMultipart.body([DispatchUploadFile(name: "shot \"1\".png", type: "image/png", data: Data([1, 2])),
                                           DispatchUploadFile(name: "a\r\nb.txt", type: "", data: Data("x".utf8))], boundary: "B")
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("--B\r\nContent-Disposition: form-data; name=\"files\"; filename=\"shot %221%22.png\"\r\nContent-Type: image/png\r\n\r\n\u{1}\u{2}\r\n"))
        XCTAssertTrue(text.contains("filename=\"ab.txt\"\r\nContent-Type: application/octet-stream\r\n\r\nx\r\n"), "no header injection, a default type")
        XCTAssertTrue(text.hasSuffix("--B--\r\n"))
    }

    func testOnlyDoubleTildesStrikeThrough() {
        // lead #1778: two paths with a `~` each are no strikethrough; `~~a~~` is.
        func struck(_ s: String) -> [String] {
            let a = DispatchMarkdown.inline(s)
            return a.runs.filter { $0.inlinePresentationIntent?.contains(.strikethrough) == true }.map { String(a[$0.range].characters) }
        }
        func text(_ s: String) -> String { String(DispatchMarkdown.inline(s).characters) }
        for s in ["~/a 和 ~/b", "服务器地址:~/agentswitch-relay/AuthKey.p8 和 ~/Downloads/x", "a~b~c", "约 ~1.5 秒，~2 秒",
                  "scp -P 5678 ~/Downloads/AuthKey.p8 user@host:~/agentswitch-relay/AuthKey.p8"] {
            XCTAssertEqual(struck(s), [], s)
            XCTAssertEqual(text(s), s, s)
        }
        XCTAssertEqual(struck("~~删掉~~ 和 ~/a"), ["删掉"])
        XCTAssertEqual(text("~~删掉~~ 和 ~/a"), "删掉 和 ~/a")
        // Code, an address and an escape stay as written.
        XCTAssertEqual(text("`~/a` ~/b `x~y`"), "~/a ~/b x~y")
        XCTAssertEqual(DispatchMarkdown.standIns("`~/a` ~~b~~ \\~ <https://b.com/~v>"), "`\u{2E2E}/a` ~~b~~ \\~ <https://b.com/~v>")
        let link = DispatchMarkdown.inline("见 https://a.com/~u/x 和 ~/b")
        XCTAssertEqual(link.runs.compactMap(\.link).map(\.absoluteString), ["https://a.com/~u/x"])
        // review #1791: addresses and links as Foundation reads them — the words, where they lead, what is struck.
        func links(_ s: String) -> [String] { DispatchMarkdown.inline(s).runs.compactMap(\.link).map(\.absoluteString) }
        for s in ["www.example.com/~foo", "HTTPS://a.org/~u", "<test~u@example.com>", "见 https://a.com/~u/x 和 a~b"] {
            let plain = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            XCTAssertEqual(text(s), plain.map { String($0.characters) }, s)
            XCTAssertFalse(links(s).contains { $0.contains("%5C") }, s)
        }
        XCTAssertEqual(struck("[链接](https://example.org/)~/a和~/b"), [])
        XCTAssertEqual(text("[链接](https://example.org/)~/a和~/b"), "链接~/a和~/b")
        XCTAssertEqual(links("[链接](https://example.org/)~/a和~/b"), ["https://example.org/"])
        // Both kinds in one text: addresses (any case, `www.`) and autolinks as written.
        let both = "~~删~~ 和 WWW.x.com/~u、<a~b@x.com> 和 a~b~c"
        XCTAssertEqual(struck(both), ["删"])
        XCTAssertEqual(text(both).contains("\\"), false)
        XCTAssertFalse(links(both).contains { $0.contains("%5C") })
        // A `<` that never closes is passed over once (review #1792).
        let many = String(repeating: "<", count: 16_000) + "~/x ~~y~~"
        let start = Date()
        _ = DispatchMarkdown.standIns(many)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testLoneTildesStayInLinksAddressesAndEmphasis() {
        // review #1805, #1806: every character, what is bold or struck, and where each link leads, in full.
        func runs(_ s: String) -> [String] {
            let a = DispatchMarkdown.inline(s)
            return a.runs.map { run in
                var mark = ""
                if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true { mark += "*" }
                if run.inlinePresentationIntent?.contains(.strikethrough) == true { mark += "-" }
                return mark + String(a[run.range].characters) + (run.link.map { " -> " + $0.absoluteString } ?? "")
            }
        }
        XCTAssertEqual(runs("[scp ~/a host:~/b](https://example.org)"), ["scp ~/a host:~/b -> https://example.org"])
        XCTAssertEqual(runs("scp ~/a ~tmp~ host:~/b"), ["scp ~/a ~tmp~ host:~/b"])
        XCTAssertEqual(runs("~a~**~b~**"), ["~a~", "*~b~"])
        XCTAssertEqual(runs("~~删~~ https://example.org/中文/~name"),
                       ["-删", " ", "https://example.org/中文/~name -> https://example.org/%E4%B8%AD%E6%96%87/~name"])
        XCTAssertEqual(runs("~~删~~ https://x.org/a(b)/~u"), ["-删", " ", "https://x.org/a(b)/~u -> https://x.org/a(b)/~u"])
        XCTAssertEqual(runs("[x](https://a.com/~u) ~~y~~"), ["x -> https://a.com/~u", " ", "-y"])
        XCTAssertEqual(runs("<https://b.com/~v> 和 ~/b"), ["https://b.com/~v -> https://b.com/~v", " 和 ~/b"])
        // An address ends before the punctuation it ends with, `~` too, as Foundation has it.
        XCTAssertEqual(runs("https://a.com/x~ 和 ~/b"), ["https://a.com/x -> https://a.com/x", "~ 和 ~/b"])
        XCTAssertEqual(runs("www.a.com/b~. ~~c~~"), ["www.a.com/b -> http://www.a.com/b", "~. ", "-c"])
        XCTAssertEqual(runs("https://a.com/x~y~ z"), ["https://a.com/x~y -> https://a.com/x~y", "~ z"])
        XCTAssertEqual(runs("<test~u@example.com> ~/b"), ["test~u@example.com ~/b"], "only web links stay links")
        // Escaped, it is a `~` as Foundation has it; three in a row are as Foundation reads them.
        XCTAssertEqual(runs("\\~a~ b"), ["~a~ b"])
        // review #1817: a link written out in full keeps its end; the address beside it ends as Foundation has it.
        XCTAssertEqual(runs("[https://example.org/a~](https://example.org/a~) https://example.org/a~ x ~/b"),
                       ["https://example.org/a~ -> https://example.org/a~", " ", "https://example.org/a -> https://example.org/a", "~ x ~/b"])
        let file = DispatchMarkdown.markdown("[a~b](docs/~u.md) ~/c", options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        XCTAssertEqual(file?.runs.compactMap(\.link).map(\.relativeString), ["docs/~u.md"])
        XCTAssertEqual(file.map { String($0.characters) }, "a~b ~/c")
        // Written out on its own, an address runs on past a `)` as Foundation has it.
        XCTAssertEqual(runs("(见 https://a.com/x)~/a和~/b"), ["(见 ", "https://a.com/x)~/a和~/b -> https://a.com/x)~/a%E5%92%8C~/b"])
        // The stand-in written already (encoded, as an entity): as written, nothing turned into `~`.
        XCTAssertEqual(runs("~/a 和 [x](https://example.org/%E2%B8%AE)"), ["~/a 和 ", "x -> https://example.org/%E2%B8%AE"])
        XCTAssertEqual(runs("~/a 和 &#x2E2E;"), ["~/a 和 \u{2E2E}"])
        // review #1848: with leading zeros too, in the words and in an address.
        XCTAssertEqual(runs("~/a 和 &#x02E2E; &#011822;"), ["~/a 和 \u{2E2E} \u{2E2E}"])
        XCTAssertEqual(runs("~/a [x](https://example.org/&#x02E2E;)"), ["~/a ", "x -> https://example.org/%E2%B8%AE"])
    }

    func testAMarkdownFileIsReadByTheFileOpened() throws {
        // review #1800: through a link, the size is the file's, not the link's; a folder is no file; past the limit,
        // the start of it.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = dir.appendingPathComponent("big.md")
        try Data(repeating: UInt8(ascii: "a"), count: 1_200_000).write(to: big)
        let link = dir.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: big)
        for url in [big, link] {
            let read = MarkdownFile.read(url)
            XCTAssertEqual(read.size, 1_200_000, url.lastPathComponent)
            XCTAssertEqual(read.text?.utf8.count, MarkdownFile.sourceLimit, url.lastPathComponent)
        }
        let small = dir.appendingPathComponent("a.md")
        try Data("# A".utf8).write(to: small)
        XCTAssertEqual(MarkdownFile.read(small), MarkdownFile.Read(text: "# A", size: 3))
        let folder = dir.appendingPathComponent("folder.md", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertNil(MarkdownFile.read(folder).text)
        XCTAssertNotNil(MarkdownFile.read(dir.appendingPathComponent("gone.md")).problem)
        // Another node's, as `/files/content` gave its start: the size the service says.
        let start = MarkdownFile.read(Data(repeating: UInt8(ascii: "b"), count: 2_000), size: 1_200_000)
        XCTAssertEqual([start.size, Int64(start.text?.count ?? 0)], [1_200_000, 2_000])
        XCTAssertEqual(MarkdownFile.read(Data("x".utf8), size: nil), MarkdownFile.Read(text: "x", size: 1))
        let ranged = HTTPURLResponse(url: URL(string: "http://127.0.0.1/files/content")!, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-1048575/1200000"])!
        XCTAssertEqual(DaemonClient.wholeSize(ranged), 1_200_000)
    }

    func testAnotherNodesMarkdownFileIsAskedForItsStartOnly() async throws {
        // review #1800, lead bede7bb0: Range up to the limit, no more read than that; the size from Content-Range.
        let big = DispatchFakeTransport.streaming { _, _ in (206, [Data(repeating: 97, count: 600), Data(repeating: 98, count: 600)], nil) }
        big.streamHeaders = ["Content-Range": "bytes 0-999/1200000"]
        let got = try await DaemonClient(port: 4711, transport: big).roomFileStart("docs/a b.md", in: "r1", limit: 1000)
        XCTAssertEqual([Int64(got.data.count), got.size], [1000, 1_200_000])
        XCTAssertEqual(big.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=0-999")
        XCTAssertEqual(big.lines, ["GET /rooms/r1/files/content?path=docs/a%20b.md"])
        // An empty file an older service refuses the range of (review #1873): empty, not a failure; another 416 is one.
        let empty = DispatchFakeTransport.streaming { _, _ in (416, [], nil) }
        empty.streamHeaders = ["Content-Range": "bytes */0"]
        let none = try await DaemonClient(port: 4711, transport: empty).fileStart(path: "/a.md", limit: 1000)
        XCTAssertEqual([Int64(none.data.count), none.size], [0, 0])
        let past = DispatchFakeTransport.streaming { _, _ in (416, [Data(#"{"error":"range"}"#.utf8)], nil) }
        past.streamHeaders = ["Content-Range": "bytes */5"]
        do { _ = try await DaemonClient(port: 4711, transport: past).fileStart(path: "/a.md", limit: 1000); XCTFail("a 416 of a file with something in it") } catch {}
    }

    func testAMarkdownFilesLinksByPlaceToOtherMarkdownFilesStay() {
        // user #1764: a link to another Markdown file beside the one shown opens it; anything else by place does not.
        let base = URL(fileURLWithPath: "/docs/guide", isDirectory: true)
        let text = DispatchMarkdown.inline("[a](notes.md) [b](../c.markdown#part) [c](pic.png) [d](https://x.com/a.md) [e](agentswitch://pair) [f](/abs/z.MD) [g](sub/../c.md) [h](sub/d.md) [i](sub/../../e.md)", base: base)
        // lead #1871: in its folder or one under it once laid out; `../` out of it is told about.
        XCTAssertEqual(text.runs.compactMap(\.link).map { $0.isFileURL ? $0.path : $0.absoluteString },
                       ["/docs/guide/notes.md", "agentswitch-refused:link", "https://x.com/a.md", "agentswitch-refused:link",
                        "/docs/guide/c.md", "/docs/guide/sub/d.md", "agentswitch-refused:link"])
        // lead #1809, review #1798: from `/`, `file://` and on a host: told about, not followed; a place read once.
        let refused = DispatchMarkdown.inline("[a](/abs/z.md) [b](file:///etc/a.md) [c](//example.invalid/docs.md) [d](a%2520b.md) [e](a%20b.md)", base: base)
        XCTAssertEqual(refused.runs.compactMap(\.link).map { $0.isFileURL ? $0.path : $0.absoluteString },
                       ["agentswitch-refused:link", "agentswitch-refused:link", "agentswitch-refused:link", "/docs/guide/a%20b.md", "/docs/guide/a b.md"])
        // The page's own marker written in a file is no link.
        XCTAssertEqual(DispatchMarkdown.inline("[x](agentswitch-refused:link)", base: base).runs.compactMap(\.link), [])
        XCTAssertEqual(DispatchMarkdown.inline("[a](notes.md)").runs.compactMap(\.link), [], "no file shown: web links only")
        XCTAssertTrue(MarkdownFile.named("README.MD") && MarkdownFile.named("a.markdown") && !MarkdownFile.named("a.mdx"))
        XCTAssertEqual(MarkdownFile.text(Data("中文".utf8).dropLast(1)), "中")
    }

    /// Single-line mention/list preview (#5186): renders bold, italic, and inline code without raw delimiters, flattens
    /// line breaks, and strips all `.link` attributes so clicking a list row never triggers an external link.
    func testPreviewRendersInlineMarkdownAndStripsLinks() {
        let out = DispatchMarkdown.preview("mac-app: **Done** — see `RoomsPage.swift` & *docs*\n[link](https://example.com) and https://example.org/x")
        let plain = String(out.characters)
        XCTAssertEqual(plain, "mac-app: Done — see RoomsPage.swift & docs link and https://example.org/x")
        XCTAssertFalse(plain.contains("**") || plain.contains("`") || plain.contains("\n"))
        XCTAssertTrue(out.runs.compactMap(\.link).isEmpty, "every link attribute must be stripped in preview rows")
        XCTAssertEqual(out.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }.map { String(out[$0.range].characters) }, ["Done"])
        XCTAssertEqual(out.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.map { String(out[$0.range].characters) }, ["RoomsPage.swift"])
        XCTAssertEqual(out.runs.filter { $0.inlinePresentationIntent?.contains(.emphasized) == true }.map { String(out[$0.range].characters) }, ["docs"])

        // CJK bold beside punctuation also parses cleanly without raw `**`.
        let cjk = DispatchMarkdown.preview("@you **模型**加好了（`expiresAt`）")
        XCTAssertEqual(String(cjk.characters), "@you 模型加好了（expiresAt）")
        XCTAssertEqual(cjk.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }.map { String(cjk[$0.range].characters) }, ["模型"])
        XCTAssertEqual(cjk.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.map { String(cjk[$0.range].characters) }, ["expiresAt"])

        // Topic titles truncated by daemon (`…`) inside inline code or bold close cleanly without raw marks (#5333).
        let cutCode = DispatchMarkdown.preview("@agy 请审 `next-1.5.35` 顶部 `20e25…")
        XCTAssertEqual(String(cutCode.characters), "@agy 请审 next-1.5.35 顶部 20e25…")
        XCTAssertEqual(cutCode.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.map { String(cutCode[$0.range].characters) }, ["next-1.5.35", "20e25…"])

        let cutBold = DispatchMarkdown.preview("修 **关键问题…")
        XCTAssertEqual(String(cutBold.characters), "修 关键问题…")
        XCTAssertEqual(cutBold.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }.map { String(cutBold[$0.range].characters) }, ["关键问题…"])

        // `**` inside an unclosed truncated code span must not spawn a bogus trailing `**`.
        let codeWithStars = DispatchMarkdown.preview("check `a ** b…")
        XCTAssertEqual(String(codeWithStars.characters), "check a ** b…")
        XCTAssertEqual(codeWithStars.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.map { String(codeWithStars[$0.range].characters) }, ["a ** b…"])
    }
}
