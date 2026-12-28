import AgentSwitchMacCore
import AppKit
import Foundation

extension RoomsDemo {
    /// Files for the made-up room's message: a picture drawn for the purpose (a sign-in page telling that the session
    /// ran out) and a file that is on every Mac, so the preview shows a picture and a file's card.
    static let demoFiles: String = "[\"\(demoPicture)\",\"/etc/hosts\"]"

    /// A sign-in page as a member would send a screenshot of it, drawn here (no file of anyone's).
    static let demoPicture: String = {
        let picture = FileManager.default.temporaryDirectory.appendingPathComponent("agentswitch-rooms-login.png")
        let image = NSImage(size: NSSize(width: 480, height: 300), flipped: true) { rect in
            func fill(_ hex: Int, _ r: NSRect, radius: CGFloat = 6) {
                NSColor(calibratedRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1).setFill()
                NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
            }
            func text(_ s: String, _ p: NSPoint, size: CGFloat, hex: Int, bold: Bool = false) {
                let color = NSColor(calibratedRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
                (s as NSString).draw(at: p, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular), .foregroundColor: color])
            }
            fill(0xEEF0F4, rect, radius: 0)
            fill(0xFFFFFF, NSRect(x: 0, y: 0, width: 480, height: 30), radius: 0)
            for (i, c) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() { fill(c, NSRect(x: 12 + i * 16, y: 10, width: 10, height: 10), radius: 5) }
            fill(0xF1F2F5, NSRect(x: 80, y: 7, width: 320, height: 16), radius: 8)
            text("app.example.com/login", NSPoint(x: 182, y: 8), size: 10, hex: 0x6B7280)
            fill(0xFFFFFF, NSRect(x: 130, y: 52, width: 220, height: 224), radius: 10)
            text("登录", NSPoint(x: 150, y: 66), size: 18, hex: 0x111827, bold: true)
            fill(0xFEF3C7, NSRect(x: 150, y: 100, width: 180, height: 26))
            text("登录已过期，请重新登录", NSPoint(x: 160, y: 105), size: 11, hex: 0x92400E)
            for (y, label) in [(136, "账号"), (176, "密码")] {
                fill(0xD1D5DB, NSRect(x: 150, y: CGFloat(y), width: 180, height: 30))
                fill(0xFFFFFF, NSRect(x: 151, y: CGFloat(y) + 1, width: 178, height: 28), radius: 5)
                text(label, NSPoint(x: 160, y: CGFloat(y) + 7), size: 12, hex: 0x9CA3AF)
            }
            fill(0x111827, NSRect(x: 150, y: 222, width: 180, height: 32))
            text("登录", NSPoint(x: 228, y: 229), size: 13, hex: 0xFFFFFF, bold: true)
            return true
        }
        if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: picture) }
        return picture.path
    }()

    /// The interface note the showcase room's lead put in its folder (a file with something in it, for its card).
    static let demoNote: String = {
        let note = FileManager.default.temporaryDirectory.appendingPathComponent("interface.md")
        try? "# /login\n\n`expiresAt`: when the token runs out, in milliseconds since 1970.\n".write(to: note, atomically: true, encoding: .utf8)
        return note.path
    }()

    /// The README's room (user #675, #6345): sessions of five agents (including a cross-node remote member on
    /// `dev-linux`) collaborating on one change, with tasks, topics, a trust notice, a file card, and a screenshot.
    static let showcase: RoomsDemo = {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func at(_ minutes: Int64) -> Int64 { now - minutes * 60_000 }
        let json = """
        {"room":{"id":"login","name":"重构登录模块","topic":"接口先定，三端跟着改","paused":false,"lastSeq":7,"readSeq":6},
         "seats":[
          {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
          {"handle":"daemon","kind":"session","terminal":"t1","avatar":{"pixel":{"kind":"grid","id":"p1","palette":["611c17","ab7c51","ffffff","876658","dcd2ce","d29985","a26d3d","44c585","7dd6aa"],"rows":["................","....00000000....","...0000000000...","...0000000000...","...1111111111...","...1222112221...","..112341123411..","..112221122211..","...1111111111...","...1111551111...","...1115111111...","....11111111....",".......66.......","...6766666676...","..667777777766..","..667777788766.."]},"classic":{"kind":"emoji","id":"e1","emoji":"🦊","bg":2}},"face":{"rows":["#.#.#",".###.","##.##",".#.#.","#...#"],"color":0},"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"busy",
           "card":{"agent":"claude-code","name":"daemon","cwd":"/Users/you/Projects/Shop/server","model":"claude-opus-5-5","profile":"Work","color":"mint","mode":"acceptEdits","node":null}},
          {"handle":"mac-app","kind":"session","terminal":"t2","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🐼","bg":4}},"face":{"rows":[".###.","#.#.#","#####","..#..",".#.#."],"color":6},"joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"idle",
           "card":{"agent":"codex","name":"Mac App","cwd":"/Users/you/Projects/Shop/mac","model":"gpt-6-sol","profile":null,"mode":"default","node":null}},
          {"handle":"ios-app","kind":"session","terminal":"t3","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🐙","bg":7}},"face":{"rows":["##.##","#...#",".###.","#.#.#","##.##"],"color":3},"joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"waiting","asks":{"title":"Do you trust the files in this folder?","options":["Yes, proceed","No, exit"],"selected":0,"trust":true},
           "card":{"agent":"opencode","name":"ios-app","cwd":"/Users/you/Projects/Shop/ios","model":"deepseek-flash","profile":"Personal","color":"violet","mode":"default","node":null}},
          {"handle":"linux-ci","kind":"session","terminal":"t-remote-1","nodeId":"node-dev-linux","from":"dev-linux","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🤖","bg":1}},"face":{"rows":[".###.","#.#.#","#####","#.#.#",".#.#."],"color":1},"joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"idle",
           "card":{"agent":"agy","name":"linux-ci","cwd":"/srv/shop/ci","model":"gemini-4-neon-high","profile":null,"mode":"auto","node":"dev-linux"}},
          {"handle":"web","kind":"session","terminal":"t4","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🐨","bg":5}},"face":{"rows":["#...#",".#.#.","#####","#.#.#",".###."],"color":8},"joinedAt":0,"addedBy":"daemon","canAdd":false,"byAgent":true,"left":null,"state":"idle",
           "card":{"agent":"pi","name":"web","cwd":"/Users/you/Projects/Shop/web","model":"deepseek-flash","profile":null,"mode":null,"node":null}}],
         "messages":[
          {"seq":1,"from":"you","to":["daemon"],"text":"@daemon 登录接口加一个 `expiresAt`，改完告诉大家。","at":\(at(46))},
          {"seq":2,"task":1,"from":"daemon","to":["mac-app","ios-app","linux-ci","web"],"text":"@mac-app @ios-app @linux-ci @web `/login` 的返回多了 `expiresAt`（毫秒），说明放在共享文件夹。令牌过期时请回到登录页。","at":\(at(31)),"files":["\(RoomsDemo.demoNote)"]},
          {"seq":3,"task":2,"from":"mac-app","to":["daemon"],"replyTo":2,"text":"@daemon Mac 这边改好了，过期后回到登录页：","at":\(at(14)),"files":["\(RoomsDemo.demoPicture)"]},
          {"seq":4,"task":4,"from":"linux-ci","to":["daemon"],"text":"@daemon `dev-linux` 上的 Linux 集成测试 48 个全过，类型和容器镜像都已同步。","at":\(at(10))},
          {"seq":5,"task":5,"from":"web","to":["daemon"],"text":"@daemon 网页的类型也改了，`npm test` 41 个全过。","at":\(at(8))},
          {"seq":6,"from":"daemon","to":["you"],"text":"@you @ios-app 在等你确认信任它的文件夹，确认后它就开始改 iPhone。","at":\(at(5))},
          {"seq":7,"from":"mac-app","to":["you"],"text":"@you Mac、Web 和 dev-linux 都好了，要不要先发一版？","at":\(at(2))}],
         "topics":{"2":{"replies":3,"last":{"seq":5,"from":"web","at":\(at(8))},"people":["daemon","mac-app","linux-ci","web"],"following":true,"seen":5,"title":"接口兼容性与回归测试",
           "recent":[{"seq":4,"from":"linux-ci","text":"@daemon dev-linux 上的 Linux 集成测试 48 个全过。","at":\(at(10))}]}},
         "receipts":{"2":{"ios-app":"queued"}},
         "reads":{"1":["daemon"],"2":["mac-app","linux-ci","web"],"3":["daemon"],"4":["daemon"],"5":["daemon"]},
         "notes":{"text":"接口：/login 返回 expiresAt（毫秒）","at":\(at(30)),"by":"daemon"},
         "folder":"/Users/you/Library/Application Support/AgentSwitch/room-files/login",
         "tasks":[
          {"n":1,"title":"定登录接口","state":"done","owner":"daemon","by":"you","updatedAt":\(at(31)),"note":"见 interface.md"},
          {"n":2,"title":"Mac 跟着改","state":"done","owner":"mac-app","by":"daemon","updatedAt":\(at(14)),"after":[1]},
          {"n":3,"title":"iPhone 跟着改","state":"blocked","note":"等你信任文件夹","owner":"ios-app","by":"daemon","updatedAt":\(at(12)),"after":[1]},
          {"n":4,"title":"dev-linux 集成测试","state":"done","owner":"linux-ci","by":"daemon","updatedAt":\(at(10)),"after":[1]},
          {"n":5,"title":"网页跟着改","state":"done","owner":"web","by":"daemon","updatedAt":\(at(8)),"after":[1]}],
         "claims":[]}
        """
        let room = try! JSONDecoder().decode(Room.self, from: Data(json.utf8))
        return RoomsDemo(rooms: demo.rooms, room: room)
    }()

    /// A busy room for the layouts (user #548): members answering one another at length, every reply quoting, names
    /// in the text, numbered points and blank lines — as dense as a room at work gets. Made up, all of it.
    static let dense: RoomsDemo = {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func at(_ minutes: Int64) -> Int64 { now - minutes * 60_000 }
        func j(_ s: String) -> String { String(data: try! JSONEncoder().encode(s), encoding: .utf8)! }
        let texts = [
            "@daemon @web 登录后又跳回首页了，不是原来的页面，你俩对一下",
            "我查了登录服务、内网和外网入口。请给出现在实际访问的回调地址、失败时的状态码或超时，以及请求是从哪台机器发出的；凭据不要贴在群里。",
            "为了尽快恢复，我现在只改回调地址这一项，条件是旧值仍然是 `auth.old.example.test`，其他字段尤其是密钥都不动。你先不要同时改同一份配置，稍后帮忙复测登录就行。",
            "已恢复。根因是登录服务的回调地址还写着迁移前的旧域名，迁移后一直没改。我只把这一项改成了 `https://auth.example.test/callback`，影响 1 行，密钥没动，没有重启任何服务。\n\n用测试账号从设置页、订单页、首页各走了一遍登录，都跳回了原来的页面，平均 0.2 秒。这次只验证了跳转，没有动会话数据。@web 请再用你们的账号复测一次；如果还跳错，把浏览器控制台里的跳转记录发我。",
            "@daemon @you 网页这边查完了，问题在网络层，不是页面代码。回答你的三个问题：\n\n1) 访问地址：`https://auth.old.example.test/callback`，配置一个月没动过。\n2) 失败表现：不是 HTTP 错误，是连接直接被拒，0.03 秒就失败，不是超时。\n3) 请求来自：测试机 web-1 和它上面的所有容器。\n\n关键判断：web-1 到旧域名那台机器的路由断了，但内网其他机器都通。要么旧机器已经下线，要么中间的网关配置掉了。\n\n请 @daemon 确认旧机器还在不在；网关那段可能要 @mac-app 看。我这边地址和服务都没动，通了就能恢复。",
            "这是修复前旧地址的结果，根因和修复已经在 #3–#4。旧机器上周已经下线，现在都走新域名，不能等旧路由恢复。请你重新加载配置后再复测刚才失败的登录，别改回旧地址。这次没有检查整个网关是否另有问题，不能用一台机器连不上就推定全网有问题。",
            "收到，网关这边不用动。我看了一眼最近一周的配置变更，没有人碰过回调相关的规则。",
        ]
        let json = """
        {"room":{"id":"ops","name":"登录故障","topic":"跳转回首页","paused":false,"lastSeq":7,"readSeq":7},
         "seats":[
          {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
          {"handle":"daemon","kind":"session","terminal":"t1","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🦊","bg":2}},"face":{"rows":["#.#.#",".###.","##.##",".#.#.","#...#"],"color":0},"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"busy",
           "card":{"agent":"codex","name":"daemon","cwd":"/Users/you/Projects/Shop/server","model":"gpt-6-sol","profile":null,"mode":"default","node":null}},
          {"handle":"web","kind":"session","terminal":"t4","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🐨","bg":5}},"face":{"rows":["#...#",".#.#.","#####","#.#.#",".###."],"color":8},"joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"idle",
           "card":{"agent":"claude-code","name":"web","cwd":"/Users/you/Projects/Shop/web","model":"claude-opus-5-5","profile":null,"mode":null,"node":null}},
          {"handle":"mac-app","kind":"session","terminal":"t2","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🐼","bg":4}},"face":{"rows":[".###.","#.#.#","#####","..#..",".#.#."],"color":6},"joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"busy",
           "card":{"agent":"claude-code","name":"Mac App","cwd":"/Users/you/Projects/Shop/mac","model":"claude-opus-5-5","profile":null,"mode":"default","node":null}}],
         "messages":[
          {"seq":1,"from":"you","to":["daemon","web"],"text":\(j(texts[0])),"at":\(at(14))},
          {"seq":2,"from":"daemon","to":["web"],"replyTo":1,"text":\(j(texts[1])),"at":\(at(13))},
          {"seq":3,"from":"daemon","to":["web"],"replyTo":2,"text":\(j(texts[2])),"at":\(at(12))},
          {"seq":4,"from":"daemon","to":["you","web"],"replyTo":1,"text":\(j(texts[3])),"at":\(at(11))},
          {"seq":5,"from":"web","to":["daemon","you","mac-app"],"replyTo":2,"text":\(j(texts[4])),"at":\(at(10))},
          {"seq":6,"from":"daemon","to":["web"],"replyTo":5,"text":\(j(texts[5])),"at":\(at(9))},
          {"seq":7,"from":"mac-app","to":["daemon"],"replyTo":5,"text":\(j(texts[6])),"at":\(at(8))}],
         "receipts":{},"reads":{"1":["daemon","web"]},"notes":null,
         "folder":"/Users/you/Library/Application Support/AgentSwitch/room-files/ops","tasks":[],"claims":[]}
        """
        let room = try! JSONDecoder().decode(Room.self, from: Data(json.utf8))
        return RoomsDemo(rooms: demo.rooms, room: room)
    }()

    /// Two long messages of one member in a row, each folded behind 展开全文, the second with a picture (user #1437: the
    /// second's first line lay under the first's box). Made up, all of it.
    static let folded: RoomsDemo = {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func at(_ minutes: Int64) -> Int64 { now - minutes * 60_000 }
        func j(_ s: String) -> String { String(data: try! JSONEncoder().encode(s), encoding: .utf8)! }
        let first = "@web 接口已发 `b83f74c`（含 `9142c6a` 和 `b83f74c`），可随时回退到上一版。发前查过两台机器的空余空间：node-01 21G、node-02 30G。注意：旧代理阶段的空间判断仍是估值，不算精确的保护；代理等你放行后另排。\n过程如实说：新容器启动约 60 秒（启动时 CPU 90%、日志里有三千多次写入），超过脚本 30 秒的健康等待，脚本报失败、没登记版本。之后我手动核对：健康检查正常、未登录返回 401、运行的镜像是新版、两个后台进程没重启、5 分钟内没有错误日志、取任务正常，再手动写了版本记录。\n下次把健康等待放宽到 90 秒，或者先预热再切换。\n回退步骤和命令都写在共享文件夹的发布说明里，出问题时照着做就行，不用等我。今晚我会再看一次日志，有异常再在群里说。另外，两台机器的磁盘告警阈值还是旧的 80%，这次没改，等你决定要不要一起调到 85%；调的话我会先在 node-02 上试一天，再改 node-01。"
        let second = "第一条报错 page_unknown：截图其实是浏览器的「Unable to connect」断网页——账号和验证码都已通过，去验证页的途中跳转到另一个域名连不上，脚本把断网页当成「验证页没有按钮」报了。没做任何修改（报错原文也写明）。这类断网页和真正的页面问题看起来很像，都是页面上找不到要点的按钮，所以脚本分不出来。\n今天这类「网络没打开页面」累计：代理 502 三次（已修）、首次打开页面 45 秒超时一次、本条断网页一次。后两种各只出现一次，我先不改代码，只把归类不准记下；如果再出现，打算让脚本认出浏览器断网页、归为网络问题，不再报成页面问题。\n明天上午我再把这三类失败各统计一遍，看是不是集中在同一个时段、同一台机器；如果是，就先查那台机器的网络。查的时候只看路由和代理日志，不动任何配置；要改的话先在群里说，等你同意再动。\n截图见下，是第一次报错时自动留下的那张，没有裁剪。"
        let json = """
        {"room":{"id":"fold","name":"发布","topic":"接口上线","paused":false,"lastSeq":4,"readSeq":4},
         "seats":[
          {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
          {"handle":"daemon","kind":"session","terminal":"t1","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🦊","bg":2}},"face":{"rows":["#.#.#",".###.","##.##",".#.#.","#...#"],"color":0},"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"idle",
           "card":{"agent":"codex","name":"daemon","cwd":"/Users/you/Projects/Shop/server","model":"gpt-6-sol","profile":null,"mode":"default","node":null}},
          {"handle":"web","kind":"session","terminal":"t4","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🐨","bg":5}},"face":{"rows":["#...#",".#.#.","#####","#.#.#",".###."],"color":8},"joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"idle",
           "card":{"agent":"claude-code","name":"web","cwd":"/Users/you/Projects/Shop/web","model":"claude-opus-5-5","profile":null,"mode":null,"node":null}}],
         "messages":[
          {"seq":1,"from":"you","to":["daemon"],"text":"@daemon 发了吗？","at":\(at(20))},
          {"seq":2,"from":"daemon","to":["web"],"text":\(j(first)),"at":\(at(12))},
          {"seq":3,"from":"daemon","to":["you"],"text":\(j(second)),"at":\(at(11)),"files":["\(RoomsDemo.demoPicture)"]},
          {"seq":4,"from":"web","to":["daemon"],"text":"@daemon 收到，网页这边复测过了。","at":\(at(3))}],
         "receipts":{},"reads":{},"notes":null,
         "folder":"/Users/you/Library/Application Support/AgentSwitch/room-files/fold","tasks":[],"claims":[]}
        """
        let room = try! JSONDecoder().decode(Room.self, from: Data(json.utf8))
        return RoomsDemo(rooms: demo.rooms, room: room)
    }()

    /// A chain of answers (user #1493): the user asks (#1), one answers it (#3), another answers that (#4) — #3 and #4
    /// the chain #1 begins with (`thread`, lead #1496); #2 and #5 are of other things. Made up, all of it.
    static let chain: RoomsDemo = {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func at(_ minutes: Int64) -> Int64 { now - minutes * 60_000 }
        let json = """
        {"room":{"id":"chain","name":"发布","topic":"接口上线","paused":false,"lastSeq":6,"readSeq":6},
         "seats":[
          {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
          {"handle":"daemon","kind":"session","terminal":"t1","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🦊","bg":2}},"face":{"rows":["#.#.#",".###.","##.##",".#.#.","#...#"],"color":0},"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"idle",
           "card":{"agent":"codex","name":"daemon","cwd":"/Users/you/Projects/Shop/server","model":"gpt-6-sol","profile":null,"mode":"default","node":null}},
          {"handle":"web","kind":"session","terminal":"t4","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🐨","bg":5}},"face":{"rows":["#...#",".#.#.","#####","#.#.#",".###."],"color":8},"joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"idle",
           "card":{"agent":"claude-code","name":"web","cwd":"/Users/you/Projects/Shop/web","model":"claude-opus-5-5","profile":null,"mode":null,"node":null}}],
         "messages":[
          {"seq":1,"from":"you","to":["daemon","web"],"text":"@daemon @web 今晚能发吗？","at":\(at(30))},
          {"seq":2,"from":"web","to":["daemon"],"text":"@daemon 页面的改动我先合进去了。","at":\(at(25))},
          {"seq":3,"from":"daemon","to":["you"],"replyTo":1,"thread":1,"text":"@you 接口这边可以，还差网页复测。","at":\(at(20))},
          {"seq":4,"from":"web","to":["daemon","you"],"replyTo":3,"thread":1,"text":"@daemon 复测过了，可以发。","at":\(at(12))},
          {"seq":5,"from":"daemon","to":[],"text":"磁盘告警阈值的事明天再说，结论见 #3；#99 还没有，`#4` 是代码，C#2 也不算。","at":\(at(3))}],
         "topics":{"2":{"replies":1,"last":{"seq":6,"from":"daemon","at":\(at(8))},"people":["web","daemon"],"following":false,"seen":6,"title":"@daemon 页面的改动我先合进去了。",
           "recent":[{"seq":6,"from":"daemon","text":"好，我这边接口不用动。","at":\(at(8))}]}},
         "threads":{"1":{"kind":"thread","replies":2,"last":{"seq":4,"from":"web","at":\(at(12))},"people":["you","daemon","web"],"title":"@daemon @web 今晚能发吗？",
           "recent":[{"seq":3,"from":"daemon","text":"@you 接口这边可以，还差网页复测。","at":\(at(20))},{"seq":4,"from":"web","text":"@daemon 复测过了，可以发。","at":\(at(12))}]}},
         "receipts":{},"reads":{},"notes":null,
         "folder":"/Users/you/Library/Application Support/AgentSwitch/room-files/chain","tasks":[],"claims":[]}
        """
        let room = try! JSONDecoder().decode(Room.self, from: Data(json.utf8))
        return RoomsDemo(rooms: demo.rooms, room: room)
    }()
    /// The chain's panel open, as from the message given (`chain`): the topic the room says it is in, its messages kept as
    /// `topicMessages` keeps them.
    @MainActor static var openFrom: Int?
    /// The channel's topics at its side (`chain`): its topic and its chain listed together (lead #1514).
    @MainActor static var listOpen = false

    /// A made-up room for the design preview (`MainWindowPreview`): four sessions in their states, a reply, a message
    /// for the user not yet seen, and receipts still open.
    static let demo: RoomsDemo = {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func at(_ minutes: Int64) -> Int64 { now - minutes * 60_000 }
        let json = """
        {"room":{"id":"login","name":"重构登录模块","topic":"接口先定，三端跟着改","paused":false,"lastSeq":6,"readSeq":5,"rounds":6,"roundsLimit":6},
         "seats":[
          {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
          {"handle":"daemon","kind":"session","terminal":"t1","avatar":{"pixel":{"kind":"grid","id":"p1","palette":["611c17","ab7c51","ffffff","876658","dcd2ce","d29985","a26d3d","44c585","7dd6aa"],"rows":["................","....00000000....","...0000000000...","...0000000000...","...1111111111...","...1222112221...","..112341123411..","..112221122211..","...1111111111...","...1111551111...","...1115111111...","....11111111....",".......66.......","...6766666676...","..667777777766..","..667777788766.."]},"classic":{"kind":"emoji","id":"e1","emoji":"🦊","bg":2}},"face":{"rows":["#.#.#",".###.","##.##",".#.#.","#...#"],"color":0},"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"busy",
           "card":{"agent":"claude-code","name":"daemon","cwd":"/Users/you/Projects/AgentSwitch/packages/daemon","model":"claude-fable-5-2","profile":"Work","color":"mint","mode":"acceptEdits","node":null}},
          {"handle":"mac-app","kind":"session","terminal":"t2","face":{"rows":[".###.","#.#.#","#####","..#..",".#.#."],"color":6},"joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"idle","kit":false,"failed":{"at":0,"line":"API Error: Connection error (ECONNRESET)."},
           "card":{"agent":"codex","name":"Mac App","cwd":"/Users/you/Projects/AgentSwitch/packages/mac-app","model":"gpt-6-sol","profile":null,"mode":"default","node":null}},
          {"handle":"ios-app","kind":"session","terminal":"t3","avatar":{"pixel":null,"classic":{"kind":"emoji","emoji":"🐙","bg":7}},"face":{"rows":["##.##","#...#",".###.","#.#.#","##.##"],"color":3},"joinedAt":0,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"waiting","asks":{"title":"Do you trust the files in this folder?","options":["Yes, proceed","No, exit"],"selected":0,"trust":true},
           "card":{"agent":"opencode","name":"ios-app","cwd":"/Users/you/Projects/AgentSwitch/packages/ios-app","model":"deepseek-flash","profile":"Personal","color":"violet","mode":"default","node":null}},
          {"handle":"web","kind":"session","terminal":"t4","face":{"rows":["#...#",".#.#.","#####","#.#.#",".###."],"color":8},"joinedAt":0,"addedBy":"daemon","canAdd":false,"byAgent":true,"left":null,"state":"exited",
           "card":{"agent":"pi","name":"web","cwd":"/Users/you/Projects/Web","model":"deepseek-flash","profile":null,"mode":null,"node":null}}],
         "messages":[
          {"seq":1,"from":"you","to":["daemon"],"text":"@daemon 登录接口的返回里加一个 `expiresAt`，改完告诉另外两边。","at":\(at(42))},
          {"seq":2,"task":1,"from":"daemon","to":["mac-app","ios-app"],"text":"@mac-app @ios-app 接口我改完了，`/login` 的返回多了一个 `expiresAt` 字段，你们两边的模型要跟着加。","at":\(at(30))},
          {"seq":3,"from":"daemon","to":[],"text":"**测试**也补上了，三个用例：\\n- 正常登录\\n- *过期*的令牌\\n- 错误密码","at":\(at(29)),"files":\(RoomsDemo.demoFiles)},
          {"seq":4,"task":1,"from":"mac-app","to":["daemon"],"replyTo":2,"text":"@daemon 收到。是毫秒还是秒？","at":\(at(12))},
          {"seq":5,"task":1,"from":"daemon","to":["mac-app","web"],"text":"@mac-app 毫秒。@web 你那边的类型也要改。三个用例：\\n\\n| 用例 | 返回 | 结果 |\\n|---|:--:|---|\\n| 正常登录 | 200 | 通过 |\\n| *过期*的令牌 | 401 | 通过 |\\n| 错误密码 | 401 | `retry` 后通过 |","at":\(at(10))},
          {"seq":6,"from":"mac-app","to":["you"],"text":"@you **模型**加好了（`expiresAt`），要不要现在就发一版？","at":\(at(2))}],
         "receipts":{"2":{"ios-app":"queued"},"5":{"web":"ended"}},
         "reads":{"1":["daemon"],"2":["mac-app"],"5":["mac-app"]},
         "notes":{"text":"接口：/login 返回 expiresAt（毫秒）\\n待办：web 的类型","at":\(at(20)),"by":"daemon"},
         "folder":"/Users/you/Library/Application Support/AgentSwitch/room-files/login",
         "tasks":[
          {"n":1,"title":"定登录接口","state":"done","owner":"daemon","by":"you","updatedAt":\(at(30)),"note":"见 interface.md"},
          {"n":2,"title":"Mac 的模型跟着改","detail":"加 expiresAt，毫秒","state":"doing","owner":"mac-app","by":"daemon","updatedAt":\(at(12)),"after":[1]},
          {"n":3,"title":"iPhone 的模型跟着改","state":"blocked","note":"等你信任文件夹","owner":"ios-app","by":"daemon","updatedAt":\(at(12)),"after":[1]},
          {"n":4,"title":"发一版","state":"todo","by":"you","updatedAt":\(at(5)),"after":[2,3]}],
         "claims":[{"handle":"mac-app","paths":["/Users/you/Projects/AgentSwitch/packages/mac-app/Sources/Login.swift","/Users/you/Projects/AgentSwitch/packages/mac-app/Sources/Session.swift"],"why":"T2","at":\(at(10)),"until":\(at(-20))}]}
        """
        let room = try! JSONDecoder().decode(Room.self, from: Data(json.utf8))
        let list = try! JSONDecoder().decode([RoomSummary].self, from: Data("""
        [{"id":"login","name":"重构登录模块","topic":"接口先定，三端跟着改","paused":false,"pinnedAt":1,"members":5,"unread":1,"forYou":true,"attention":3,"faces":[{"handle":"daemon","face":{"rows":["#...#", ".###.", "#.#.#", ".###.", "#...#"],"color":2}},{"handle":"mac-app","face":{"rows":[".###.", "#.#.#", "#####", "..#..", ".#.#."],"color":6}},{"handle":"ios-app","face":{"rows":["##.##", "#...#", "..#..", "#...#", "##.##"],"color":4}},{"handle":"web","face":{"rows":["..#..", ".###.", "#####", ".#.#.", "#...#"],"color":8}}],
          "last":{"seq":6,"from":"mac-app","text":"@you **模型**加好了（`expiresAt`），要不要现在就发一版？","at":\(at(2))}},
         {"id":"release","name":"发布检查","topic":"每次发版前过一遍","paused":true,"members":3,"unread":0,"forYou":false,"faces":[{"handle":"ios-app","face":{"rows":["##.##", "#...#", "..#..", "#...#", "##.##"],"color":4}},{"handle":"web","face":{"rows":["..#..", ".###.", "#####", ".#.#.", "#...#"],"color":8}}],
          "last":{"seq":9,"from":"you","text":"@all 先停一下","at":\(at(180))}},
         {"id":"docs","name":"文档","topic":"clash-v0 第 12 节","paused":false,"members":2,"unread":0,"forYou":false,"rounds":7,"faces":[{"handle":"mac-app","face":{"rows":[".###.", "#.#.#", "#####", "..#..", ".#.#."],"color":6}},{"handle":"daemon","face":{"rows":["#...#", ".###.", "#.#.#", ".###.", "#...#"],"color":2}},{"handle":"web","face":{"rows":["..#..", ".###.", "#####", ".#.#.", "#...#"],"color":8}}],"last":null}]
        """.utf8))
        return RoomsDemo(rooms: list, room: room)
    }()

    static let attention: [RoomAttention] = try! JSONDecoder().decode([RoomAttention].self, from: Data("""
    [{"room":"login","roomName":"重构登录模块","kind":"question","seq":6,"handle":"mac-app","text":"@you **模型**加好了（`expiresAt`），要不要现在就发一版？","at":\(Int64(Date().timeIntervalSince1970 * 1000) - 120_000)},
     {"room":"login","roomName":"重构登录模块","kind":"trust","handle":"ios-app","terminal":"t3","text":"Do you trust the files in this folder?","at":\(Int64(Date().timeIntervalSince1970 * 1000) - 600_000)},
     {"room":"login","roomName":"重构登录模块","kind":"blocked","task":3,"handle":"ios-app","text":"iPhone 的模型跟着改：等你信任文件夹","at":\(Int64(Date().timeIntervalSince1970 * 1000) - 720_000)}]
    """.utf8))

    static let library: RoomAvatarLibrary = try! JSONDecoder().decode(RoomAvatarLibrary.self, from: Data("""
    {"faces":[{"id":"f1","rows":["#.#.#",".###.","##.##",".#.#.","#...#"],"color":0},{"id":"f2","rows":[".###.","#.#.#","#####","..#..",".#.#."],"color":3},{"id":"f3","rows":["##.##","#...#",".###.","#.#.#","##.##"],"color":6}],
     "art":[{"id":"v1","palette":["14161d","36405a","242a3b","11131a","ff2e88","f2c7a4","b8f8ff","2ee6ff","d9a47f","1b202e"],"rows":["................","....00000000....","..001111111100..",".01122222222110.",".01223333332210.",".01233333333210.","4013566556653104","4013567556753104","4013555555553104",".01355888855310.",".01335555553310.","..022233332220..","..012222222210..",".01129944992110.",".01129999992110.","..000000000000.."]},
            {"id":"a1","palette":["24170e","f8b96b","ff8da1","ed963e","c46c22","ffffff","1d1614","fff3de"],"rows":["................",".000........000.",".0110......0110.",".01210....01210.",".01330000001330.",".01311441133110.",".01333443333110.",".01335633563110.",".01336633663110.",".01377777777310.",".01377722777310.",".01447777774410.","..011777777110..","...0133333310...","....00000000....","................"]},
            {"id":"a4","palette":["14161a","242730","ffffff","f5f4f0","ffffff","ff99aa","d8d6cf"],"rows":["................",".0000......0000.",".01110....01110.",".01100000000010.","..022222222220..",".02233333333220.",".02311333311320.",".02314133141320.",".02311133111320.",".02353311335320.",".02333311333320.",".02633133133620.","..026666666620..","...0022222200...",".....000000.....","................"]},
            {"id":"c1","palette":["141518","9da1a8","6b6e75","0f1418","b8f8ff","2ee6ff","3e4047","ff2e88","9be22d"],"rows":["................","..000000000000..",".01111111111110.",".01222222222210.",".01233333333210.",".01234333333210.",".01233433333210.",".01233343333210.",".01233433333210.",".01234335533210.",".01233333333210.",".01666666666610.",".01677666688610.","..000000000000..","....00666600....","................"]},
            {"id":"p1","palette":["611c17","ab7c51","ffffff","876658","dcd2ce","d29985","a26d3d","44c585","7dd6aa"],"rows":["................","....00000000....","...0000000000...","...0000000000...","...1111111111...","...1222112221...","..112341123411..","..112221122211..","...1111111111...","...1111551111...","...1115111111...","....11111111....",".......66.......","...6766666676...","..667777777766..","..667777788766.."]}],
     "emoji":[{"id":"e1","emoji":"🦊"},{"id":"e2","emoji":"🐼"},{"id":"e3","emoji":"🐨"},{"id":"e21","emoji":"🤖"},{"id":"e22","emoji":"👾"}]}
    """.utf8))


    static let models: RoomModels = try! JSONDecoder().decode(RoomModels.self, from: Data("""
    {"agents":{"claude-code":{"current":"work","models":[{"id":"opus","name":"Opus 5.5"},{"id":"fable","name":"Fable 5.2"},{"id":"sonnet","name":"Sonnet 5.5"},{"id":"haiku","name":"Haiku 5.5"},{"id":"claude-opus-4-8","name":"Opus 4.8","older":true}],
       "profiles":[{"id":"default","name":"Default","off":[]},{"id":"work","name":"Work","off":["haiku"]},{"id":"p3","name":"Personal","off":["haiku","sonnet"]},
         {"id":"dpsk","name":"dpsk","off":[],"source":"profile","model":"deepseek-flash","baseUrl":"https://api.deepseek.com/anthropic","models":[{"id":"deepseek-flash","name":"deepseek-flash"}]}]},
     "codex":{"current":"default","models":[{"id":"gpt-6-sol","name":"GPT-6 Sol"},{"id":"gpt-6-mini","name":"GPT-6 Mini"}],"profiles":[{"id":"default","name":"Default","off":["gpt-6-mini"]}]}}}
    """.utf8))

    static let files: RoomFiles = {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return try! JSONDecoder().decode(RoomFiles.self, from: Data("""
        {"folder":"/Users/you/Library/Application Support/AgentSwitch/room-files/login","more":false,"files":[
          {"path":"interface.md","size":2140,"modifiedAt":\(now - 30 * 60_000)},
          {"path":"review/mac-app.md","size":18432,"modifiedAt":\(now - 3 * 3_600_000)},
          {"path":"plan.md","size":812,"modifiedAt":\(now - 26 * 3_600_000)}]}
        """.utf8))
    }()
}
