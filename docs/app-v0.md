# 应用化 v0：Mac 服务端应用 + iPhone 客户端（2026-09-24）

> 实现状态（2026-09-24 同日）：daemon 远程接口、Mac 菜单栏应用及打包、iPhone 应用骨架都已实现，并用 iPhone 应用自己的客户端代码对打包后的运行时跑通端到端（§8）。未做：推送、发布签名与公证、上架。iPhone 可配对多台 Mac（2026-09-27，§5）。

目标：普通用户在 Mac 上装一个应用、在 iPhone 上装一个应用，扫一次码就能用。补充并部分替换 `design-v0.md` §2（网络）、§3（手机端）和 M3；与设计稿不一致处以本文为准。

**已定（2026-09-24 用户拍板）**
- iPhone ↔ Mac：**局域网和 Tailscale 都支持**。同一网络走局域网（Bonjour 发现），在外走 Tailscale。
- Mac 端：**自包含的菜单栏应用**，内置 Node 与 Python 运行时、daemon 和 secret-gate，双击即用、可登录自启。Claude Code / Codex / OpenCode 仍由用户自己登录，应用负责检测和指引；安装、更新与换版本自 2026-10-06 起可以在 设置 › Agents 里做（agents-v0）。
- 推送：**先不做**。App 打开时实时刷新（SSE），接口位置留好。
- 公钥：**配对时自动带到手机**。手机本地用 gate 公钥把密码加密成 `enc:v1:`，明文不离开手机。

**已定（2026-09-24 用户拍板，第二轮）**
- 手机的设计哲学：**进来只有一个输入框**，下面能看到日志；会话、线程全部自动管理（线程由路由器在路由时分配，`threads-v0.md` §6 与 §10 第 4 步），手机不让用户选线程。高级选项里可以删除会话（线程）或单条任务日志。
- 手机上可以编辑 `CONTEXT.md`；~~保存时和任务一样过 sealer，账号密码可以直接写~~（2026-11-23 起按原样保存，sealer 已删除，`router-v0.md` §9）。

## 1. 组成

```
iPhone: AgentSwitch (SwiftUI)                        Mac: AgentSwitch.app (菜单栏, SwiftUI)
  配对(扫码) · 任务 · 审批 · 造密文 · 设置               ├─ 启停并看护子进程：secret-gate proxy、agentswitchd
        │                                              ├─ Bonjour 广播 _agentswitch._tcp
        │  HTTPS(自签证书, 配对时钉住指纹) + 设备令牌       ├─ 配对二维码 · 设备 · 模型 · 密钥 · 环境检测
        ├── 局域网: <LAN IP>:4713  (Bonjour 发现)          └─ Resources/runtime/{node, daemon, python}
        └── Tailscale: 100.x.y.z / <mac>.ts.net:4713
                                                        agentswitchd
                                                          ├─ 本地 127.0.0.1:4711  HTTP  (网页 UI、CLI、Mac 应用；只认本机 Host/Origin)
                                                          └─ 远程 0.0.0.0:4713    HTTPS (只给配对设备)
```

## 2. daemon 远程接口

**开关与端口。** `AGENTSWITCH_REMOTE=1` 时启用（Mac 应用设置；开发用的 daemon 默认不开），端口 `AGENTSWITCH_REMOTE_PORT`（默认 4713）。本地 4711 的路由不变，但入口多了一层检查（`src/api/localGuard.ts`）：Host 只接受本端口的 `127.0.0.1`、`localhost`、`[::1]`；带 Origin 的请求只接受网页 UI 自己的源；有请求体的 POST/PUT/PATCH/DELETE 必须是 `application/json`（上传接口除外）。挡的是网页跨站提交任务和 DNS 重绑定读配对码。

**来源地址。** 监听 0.0.0.0/::，只接受来自以下网段的连接，其他连接立即断开：127.0.0.0/8、::1、10/8、172.16/12、192.168/16、169.254/16、100.64/10（Tailscale）、fc00::/7（含 Tailscale 的 fd7a:115c:a1e0::/48）、fe80::/10。不做端口转发，没有公网可达面。

**TLS。** 首次启动用 `/usr/bin/openssl` 生成自签证书（EC P-256，CN=AgentSwitch，10 年，带 CA:FALSE、digitalSignature、serverAuth）到 `$AGENTSWITCH_HOME/remote/{cert.pem,key.pem}`（目录 0700、私钥 0600）。指纹 = 证书 DER 的 SHA-256（小写十六进制）。手机只信任配对时拿到的指纹，不依赖任何 CA；局域网和 Tailscale 走同一张证书。10 年有效期超过 Apple 对 TLS 证书 825 天的上限，所以手机端**不调用系统信任评估**，只比对叶证书 DER 的 SHA-256。远程只监听 `::`（双栈）。

**设备令牌。** 除 `GET /healthz`（只回 `{ok:true}`）和 `POST /pair` 外，每个远程请求都要 `Authorization: Bearer <token>`。令牌 32 字节随机数（base64url），库里只存 SHA-256；比较用定长比较；吊销后立即 401。表 `devices(id, name, platform, token_hash, created_at, last_seen_at, revoked_at)`。

**配对。**
- 本地 `POST /pairing`（只在 127.0.0.1 上）生成一次性配对码：8 位 Crockford base32（显示成 `XXXX-XXXX`，输入时 O→0、I/L→1 归一），5 分钟有效、只能用一次、错 5 次作废；同一时间只有一个码有效（新生成即作废旧码），码只在内存里（daemon 重启即作废）。返回 `{code, expiresAt（毫秒时间戳）, link, payload}`；远程未启用时 409。
- 二维码内容 `link = agentswitch://pair?p=<base64url(JSON)>`，JSON：
  ```json
  {"v":1,"name":"<Mac 名称>","port":4713,"fp":"<证书 SHA-256 hex>","code":"XXXX-XXXX",
   "lan":["192.168.1.5"],"tailnet":["100.101.102.103","mac.tail1234.ts.net"],
   "bonjour":"AgentSwitch on <Mac 名称>","gate":{"publicKey":"<base64url 32 字节>","keypair":"default"}}
  ```
  `lan` 取当前私有网段的 IPv4；`tailnet` 取 `tailscale ip -4` 与 `tailscale status --json` 的 `Self.DNSName`（没装或没登录就是空；调用时设 `TAILSCALE_BE_CLI=1`，否则从访达启动时 Tailscale.app 里的可执行文件会去开图形界面）。`name` 默认取 `scutil --get ComputerName`，可用 `AGENTSWITCH_REMOTE_NAME` 覆盖；`bonjour` 由 daemon 拼成 `AgentSwitch on <name>`。读不到 gate 公钥时 `gate` 为 `null`，手机之后再调 `/gate/pubkey`（此时 503）。
- 手机经钉住指纹的 TLS 调 `POST /pair {code, name, platform}` → `{deviceId, token}`。错码、过期、已用、请求体格式不对一律 401 `{"error":"pairing failed"}`；同一来源每分钟超过 10 次返回 429（`Retry-After: 60`，不计入错码次数）。`name` 1–64 字符、不含控制字符。
- 本地另有 `GET /devices`（`[{id, name, platform, createdAt, lastSeenAt, revokedAt, online}]`，含已吊销的）、`DELETE /devices/:id`（吊销，同时切断该设备开着的事件流）、`GET /remote/info`（`{enabled, port, fingerprint, name, bonjour, lan, tailnet, onlineDevices}`；“在线”= 有进行中的请求或 5 分钟内访问过）。
- 模型设置（本地）：`GET /settings/models` → `{router:{model, options}, default:{harness, model}, harnesses:{<名>:{models, default_model}}}`；`PUT /settings/models {router:{model}}` 校验后写 `$AGENTSWITCH_HOME/models.json`（叠加在 targets.yaml 之上，启动时合并），返回 `{restartRequired:true}`，由 Mac 应用重启 daemon 生效。**2026-11-23 起调度模型是唯一的模型设置**（用户决定，调度与凭据网关之后重新设计）：Mac 设置 › 模型里的 Default（执行器 + 模型）一节删除；兜底目标永远是路由器 harness 上的调度模型（`router.default = {harness: router.harness, model: router.model}`）；`PUT` 带 `default` 回 400；旧 `models.json` 里的 `default` 照常读入、不生效、不报错；`GET` 仍回 `default`（等于调度目标），给旧版 Mac 应用解码用。手机的 设置 › 模型 也不再显示“Default Model”。

**远程可用的路由**（其余一律 404，有没有令牌都一样）：`GET /healthz`（只回 `{ok:true}`）、`POST /pair`、`GET /me`（`{deviceId, name, platform}`）、`GET /addresses`（Mac 现在的 `{lan, tailnet}`：手机连上后拿来更新配对时存下的地址，某一类为空时保留旧的，2026-09-26）、`GET /gate/pubkey`、`GET|POST /tasks`、`GET /tasks/:id`、`GET /tasks/:id/events`（SSE，续传参数是 `?after=<seq>`，不认 `Last-Event-ID`；`done`/`partial`/`blocked`/`failed`/`cancelled` 之后流结束）、`POST /tasks/:id/{answer,approve,cancel,handoff,rate}`、`GET /tasks/:id/files`、`GET /tasks/:id/files/*`、`GET /files`、`GET /files/stat`、`GET /files/preview`、`GET /files/thumbnail`、`GET /files/content`（文件栏：只读；受节点自己的开关和这台设备的范围管，AgentSwitch 自己存凭据的地方只给名字，files-v0 §7）、`POST /files/{folder,file,rename,trash,restore}` 与 `PUT /files/content`（文件栏里新建、改名、移到废纸篓与放回、从手机传文件进来；另受节点的 `Paired Nodes May Change Files` 管，AgentSwitch 自己的地方和装着它们的文件夹不动，files-v0 §12.5、§12.8）、`GET /approvals`、`GET /threads`、`GET /threads/:id`、`PATCH /threads/:id`、`POST /threads/:id/{archive,reopen}`、`DELETE /tasks/:id`、`DELETE /threads/:id`（语义同本地：级联删除，运行中 409，`threads-v0.md` 手动删除一节；级联会一并删掉这些任务的战绩行、路由日志行、来源指向它们的 `MEMORY.md` 行和助理对话里提到它们的行）、`GET /quota`、`POST /quota/refresh`、`GET /targets`、`POST /uploads`、`GET /context`、`PUT /context`（与本地同一条路：~~先过 sealer~~ 2026-11-23 起按原样，sealer 已删除；过 lint，凭据样的明文条目行被去掉并返回 `warnings`，超过 64 KiB 截断；旧版本存进 `context-history/`，留最近 20 份；返回 `{warnings, sealed:[]}`，`sealed` 恒为空）、`GET /context/example`、`POST /assistant`、`GET /assistant`、`DELETE /assistant/:seq`（助理对话，assistant-v0 §1.1；删除首页的一项，threads-v0 手动删除）、`DELETE /history`（清空全部记录）、`GET /approvals/policy`、`GET /settings/workdir`（权限模式与默认工作目录，只读；改只能在 Mac 上，control-v0 §1–2）、`GET /sessions`、`GET /sessions/:harness/:id`（Mac 上的编码会话，control-v0 §3）、`GET /sessions/:harness/:id/record` 与 `GET /sessions/:harness/:id/changes`（同一段会话的细记录与改动，简略视图用，simple-view-v0 §4）、`GET /sessions/:harness/:id/images/:item/:n`（你随一句话发的图片，简略视图里的小图）、`GET /sessions/:harness/:id/steps/:item/:n`（一步的完整命令与输出，点开时取）、`POST /terminals/:id/mode`（换 Claude Code 的权限模式；远程不能要 Bypass）、`GET /sessions/:harness/:id/steps/:item/:n/images/:k`（一步带回来的图片）、`GET /terminals/:id/files`（回复里 `@` 的候选：终端文件夹里的文件路径，不含内容）。终端信息与事件流里多一项 `suggestion`（Claude Code 猜的下一句，从它屏幕上读的）、`POST /terminals/:id/model` 与 `POST /terminals/:id/effort`（给终端里的 Claude Code 换模型、换思考强度，simple-view-v0 §5.4、terminal-v0 §1 思考强度）、`POST /terminals/:id/daybreak`、`POST /terminals/:id/choices`（选它自己屏幕上列表里的一行，simple-view-v0 §5.11）、`GET /profiles` 与 `POST /profiles/current`（各 agent 的配置与当前配置，profiles-v0 §3；新建与删除只在 Mac）（Codex 的 Daybreak 开关，simple-view-v0 §5.8）、`GET /sessions/search`（在会话说过的话里搜，terminal-v0 §4）、`DELETE /sessions/:harness/:id`（删除一个会话的记录，terminal-v0 §5）、`GET /attachments`、`DELETE /attachments`、`DELETE /attachments/:id`（所有任务留在数据文件夹里的文件及其删除，dispatch-v0 “任务的文件”）、`POST /sessions/delete`（一次删好几个，规则相同，terminal-v0 §5 批量删除）、`GET /terminals`、`GET /terminals/style`、`POST /terminals`、`POST /terminals/resume`、`POST /terminals/restart` 与 `POST /terminals/:id/restart/cancel`（agent 更新后把还在跑旧版本的终端重启到新版本，接着原会话；忙的等空下来，terminal-v0「agent 更新后重启到新版本」，2026-12-22 用户 #4059）、`GET /terminals/:id`、`PATCH /terminals/:id`、`GET /terminals/:id/stream`、`GET /terminals/:id/commands`、`POST /terminals/:id/input`、`POST /terminals/:id/retry`、`POST /terminals/:id/attach`、`POST /terminals/:id/keys`、`POST /terminals/:id/resize`、`POST /terminals/:id/redraw`、`POST /terminals/:id/permissions/:pid`、`POST /terminals/:id/kill`、`DELETE /terminals/:id`（AgentSwitch 的终端，手动入口，terminal-v0 §4；hook 路由和原始按键 `/write` 不在其中）、`GET /folders/git`（目录树文件夹的 git 状态，terminal-v0 §4）、`GET /browser/tabs`、`POST /browser/tabs`、`GET /browser/tabs/:id`、`DELETE /browser/tabs/:id`、`GET /browser/tabs/:id/stream`、`POST /browser/tabs/:id/input`、`POST /browser/tabs/:id/navigate`、`POST /browser/tabs/:id/take`、`POST /browser/tabs/:id/release`、`POST /browser/tabs/:id/viewport`、`POST /browser/tabs/:id/fill`、`GET /browser/servers`、`GET /browser/speed`（Mac 上服务持有的浏览器，browser-v0 §5；`file://` 只有人能开，凭据与 AgentSwitch 自己的数据、端口除外；`fill` 经网关把密文填进焦点所在的输入框，明文不回到手机；`speed` 给手机测网速，Tailscale 上画面按它分档，2026-10-03；agent 桥的 `/browser/agent/*` 只在本机）、`GET /browsers` 与 `/profile-browser/:key` 下同样的十三条 `browser/…` 路由（有自己代理的配置各有一个自己的浏览器，profiles-v0 §5.4；它的身份与 agent 桥不在其中）、`POST /tasks/:id/ack`（记为已读）、`GET /search?q=`（任务全文搜索，control-v0 §4）、`GET /update`、`POST /update/install`（看有没有待装的新版本、确认安装；真正换版由 Mac 应用做，起不来自动退回上一版）、代理的管理（2026-10-09，用户：手机上也得放）：`PUT /profiles/:agent/:id/proxy` 与 `POST /profiles/:agent/:id/check`（配置自己的代理，密码只收手机上封好的密文，profiles-v0 §4.2；新建、删除、颜色仍只在 Mac）、`GET|PUT /browser/identity` 与 `POST /browser/identity/restart`（共用浏览器的代理；指纹的正文不给手机、手机改不了指纹，browser-v0 §7.6）、`GET /clash`、`PUT /clash/settings`、`GET /clash/templates/:name`、`GET /clash/dns`、`POST /clash/{check,source,update,select,delays}`、`DELETE /clash/source`（Clash Integration，clash-v0 §9；给手机的页面里没有 Clash Verge 取订阅的那条本机地址，`/clash/sub.yaml` 等四类本机地址不在其中）、`GET /redaction`、`PATCH /redaction/settings`、`POST /redaction/words`、`DELETE /redaction/words/:wid`、`GET|POST /rooms/:id/redaction/words`、`DELETE /rooms/:id/redaction/words/:wid`（2026-11-28：另一个已配对节点在它的 Settings › Redaction 里设置这个节点的替换开关和替换词；手机一律 403，新词只收这个节点自己封好的 `sealed`，日志及其设置不在其中，model-gate-v0「Another node's replacement」）、`GET|PUT /settings/acp` 与 `POST /settings/acp/install`（2026-11-29：各 agent 的新会话是否走 ACP 及其适配程序的安装，另一个已配对节点的 Settings › Agents 也能设，acp-v0）、`GET|PUT /settings/terminals`（终端自己的设置，现在只有 `bypassAllow`；手机只能读，`PUT` 只收本机和另一个已配对节点的，terminal-v0 §3）、`GET /storage`、`POST /storage/clear`、`POST /rooms/:id/files/remove`（2026-12-14：设置里的存储页，各群共享文件夹的占用、缓存和「已无主」的东西，手机和另一个节点的 Mac 都能看、能清，files-v0 §17）。
**节点之间（2026-10-10，`mesh-v0.md`）。** 配对的设备也可以是另一台 Mac 的服务。远程表多了 `DELETE /me`（设备移除自己）、`GET /node`（`{name, kind, version, home, has}`）、`GET /live`、`POST /terminals/:id/write`（节点自己的开关关着时 403）。`POST /pair` 多一个可选的 `back`（配对的节点自己的载荷，出码的一方据此反过来配一次，回答里带 `back: paired | failed | declined`）；本地 `POST /pairing {back:false}` 出只要单向的码。本机另有 `GET|POST /nodes`、`DELETE /nodes/:id`、`/nodes/:id/*`（转到那个节点）和 `GET|PUT /settings/mesh`，都不在远程表里。

**推送（2026-12-14，`push-v0.md`）。** 远程表多了 `POST /push/register`：只认配对的 iPhone，交给这台 Mac 加密推送用的钥匙、给它的中转的推送许可、卡片外观和要哪些通知。怎么推（只用手机 / 中转）是本机的 `GET|PUT /push/settings`，不在远程表里。

远程的每个写请求（非 GET）在 daemon 日志里留一行 `remote: device <id> <方法> <路径> → <状态>`。打字、滚动、指点、改尺寸这类一秒好几个的请求（终端的 `write`、`keys`、`resize`、`redraw`，浏览器标签与配置浏览器标签的 `input`、`viewport`）按“设备 + 方法 + 路径”合并：一分钟里第一个照常一行，其余在这一分钟结束时再记一行 `×<个数> more in that minute`；失败的（状态 ≥ 400）仍然一个一行（2026-10-13：一台 Mac 往 Linux 节点的终端里打字，每个键都在日志里留一行，把 journal 刷满）。
事件流每 10 秒发一行 SSE 注释（`: ping`），等待答复的安静任务不会被手机的空闲超时（45 秒）当成断线。
不对远程开放（不能读、不能直接改）：MCP 与 skill 注册表（其中可能有明文环境变量）、`MEMORY.md` 与平台经验、战绩、路由日志、审批策略修改、设备与配对管理、网页 UI。
远程请求的额外限制：`POST /tasks` 不接受 `approval`（审批策略只由 Mac 决定）、`ephemeral`（会在任务结束时删掉目录）；工作目录：2026-09-25 起手机可以带 `cwd` 指定 Mac 上任何目录规则允许的文件夹（用户决定：Mac 的文件夹对任务开放，像 Claude Code 一样；禁区、禁区的上级、整个主目录照旧拒绝）（2026-09-25 晚起没有登记的项目目录了，助理从之前任务用过的文件夹里填路径）；不带就用新的临时目录，追问沿用父任务目录；`PATCH /threads/:id` 只能改 `title`（过期时间只由 Mac 管；要删就用 `DELETE /threads/:id`，删除前界面确认）；任务文件接口只提供任务自己的 `in/`、`out/` 和保留的产物，不提供工作目录里的其他文件。

**gate 公钥。** `GET /gate/pubkey` → `{publicKey, keypair}`，取 secret-gate 的当前密钥对（`secret-gate keys --json`）。

## 3. 手机本地造密文（已移除）

> 2026-11-25 起手机不再造密文（`fd3477e5`，用户 #369、#385）：Sodium 和“封装密文”页都删了，要加密的值（如代理密码）交给节点，节点用自己的 vault 密钥加密（`POST /vault/seal`），手机只拿到密文。Android 同样不再造密文。下面是当时的设计，留作记录。

与 `secret-gate enc` 逐字节兼容：明文载荷是 JSON `{"v":<值>,"host":[...],"use":["http"],"label":"<label>","kind":"secret"|"totp","seed_import_hosts":[]}`，用 libsodium `crypto_box_seal` 加密到 gate 公钥，输出 `enc:v1:` + base64url（无填充）。客户端先按 gate 的规则校验（label 形如 `^[A-Za-z0-9][A-Za-z0-9._/-]{0,63}$`，host 小写、可带端口、可 `*.` 通配，`totp` 值须是 base32），最终仍以 gate 解密时的校验为准。测试用 Python gate 解开 Swift 造的密文来证明兼容。

手机保存的是密文和备注（不是秘密），明文输入框用完即清空，不进剪贴板历史、不进日志。

> 2026-11-23：sealer 已删除（用户决定，待重新设计），手机造密文现在是把凭据变成密文的唯一一条路；下面这段是删除前的说法。

这是可选的第二条路，不替代 sealer：手机发来的 `POST /tasks` 和网页一样先过 sealer（`router-v0.md` §9），任务里直接写账号密码也会在入库前被标出、加密。两条路的差别只在明文到过哪里：直接写，明文经 TLS 到 Mac、给路由器模型看一眼；手机造密文，明文不离开手机，路由器模型也看不到。界面照此提示，不劝阻直接写。

## 4. Mac 应用

- **形态**：`LSUIElement` 菜单栏应用（SwiftUI `MenuBarExtra`）+ 设置窗口；登录自启用 `SMAppService.mainApp`。
- **子进程看护**：应用启动 `secret-gate proxy`（8080）和 daemon（本地 4711、远程 4713，端口可在设置里改），崩溃按退避重启，日志在 `~/Library/Logs/AgentSwitch/`。单实例：启动时对 `<AGENTSWITCH_HOME>/run/app.lock` 加独占锁，第二个副本把第一个带到前台后退出；pid 文件记录启动时间，遗留进程只在“pid + 启动时间 + 本副本 runtime 真实路径”都对得上时才清理。8080 已被占用时先探测是不是 gate（`secret-gate bootstrap` 的探测：解不开的密文必须得到 403），是就复用，否则报错。
- **环境**：`AGENTSWITCH_HOME=~/Library/Application Support/AgentSwitch`；gate 家目录沿用 `~/.secret-gate`（与 secret-gate-ui、已有密钥兼容）。子进程的 `PATH` 取用户登录 shell 的 `PATH`（从 Finder 启动的应用只有系统默认 PATH，找不到 codex/opencode）。
- **首次运行**：没有 gate 密钥对就建一个；生成 mitmproxy CA 并复制成 `~/.secret-gate/ca.pem`；检测 `claude` / `codex` / `opencode` 是否安装与登录，给出安装和登录指引；Tailscale 没装时提示“只能在同一局域网使用”。
- **界面**：状态（daemon、gate、远程监听、局域网与 Tailscale 地址）；配对（二维码 + 配对码 + 倒计时）；设备（列表、吊销）；模型（路由模型，写 `$AGENTSWITCH_HOME` 下的覆盖配置；默认执行目标 2026-11-23 删除，见上）；密钥（当前公钥、切换/新建密钥对）；日志入口。
- **Bonjour**：应用用 `NetService` 发布 `_agentswitch._tcp`，端口为远程端口，TXT `v=1`、`fp=<指纹前 16 位>`；只在远程开启时广播。
- **远程开关**：通用页「允许 iPhone 连接（远程接口与 Bonjour）」，默认开；关闭时 daemon 以 `AGENTSWITCH_REMOTE=0` 启动、不广播 Bonjour，菜单显示“远程已关闭”。
- **Dock**（2026-09-29 改，用户：终端做成主页面，打开应用就有程序坞图标，点它弹出终端）：终端窗口是应用的主窗口。程序坞图标默认常驻（通用页 `show in Dock` 可关，关掉后回到只在菜单栏、窗口打开时才出现）；点程序坞图标（或在访达里再次打开应用）打开终端窗口，服务还没起来时打开设置窗口。用户手动打开应用时直接打开终端窗口；登录自启、首次运行向导未走完、`-openSettings` 指定了设置页时不开。菜单栏图标和面板照旧。菜单里的 `open terminal`（2026-09-30，用户：dock 栏直接点击图标就可以打开 terminal，就不用状态栏里的打开 terminal 了）只在关掉了程序坞图标时出现，那时它是打开终端窗口的入口。2026-10-02 起改为一个主窗口两页（Dispatch、Terminals），见 dispatch-v0 §1：程序坞图标、在访达里再次打开、用户手动打开应用都打开主窗口，回到上次那一页（第一次是 Dispatch；服务没起来时仍是设置窗口）；窗口记住页与位置（第一次沿用原终端窗口的位置）。菜单栏面板的 `Open Console` 改为 `Open in Browser`；没有程序坞图标时 `Open Terminal` 换成 `Open Dispatch`、`Open Terminals` 两项，有程序坞图标时都不放。实时活动里点任务（标题、提问的 `[ Open ]`）打开主窗口的 Dispatch 页并请它打开那个任务，不再去浏览器。
- **菜单栏实时活动（2026-09-30，assistant-v0 §4 的 Mac 版，演示页 `docs/design/implemented/mac-live.html`）**：单独一个状态栏项（`NSStatusItem`，画成黑底胶囊的图片，内容变时才重画），任务进行、等你或刚结束时出现；点开是不激活应用的 `NSPanel`（`.nonactivatingPanel`，所有桌面与全屏应用上都在），里面是手机锁屏那张卡，allow / deny / 选项直接发给 daemon（`/terminals/:id/permissions/:pid`、`/tasks/:id/approve`、`/tasks/:id/answer`），`[ open ]` 与标题打开终端窗口的那个终端（页面的 `window.agentswitch.show(id)`，窗口没开时 `terminal.html?id=`）或网页控制台的任务（控制台链接可带 `?task=<id>` / `?id=<id>`，控制台打开时直接进那条任务；2026-10-02 起任务改为打开主窗口的 Dispatch 页，终端在主窗口的 Terminals 页，见 dispatch-v0 §1）。数据来自每秒一次的 `GET /live`；通用页 `live activity` 可关胶囊和提示音。弹出规则在 `LivePresenter`（MacCore，有测试）；调试版 `-liveDemo YES` 只起这一项、用假数据（不加锁、不起服务，可与已装的应用并存），`-liveDemoScript YES` 自动点 allow 和选项，`-liveDemoShots <dir>` 把胶囊和卡片的每个样子连同位置写下来（锁屏时也能查）；`-designPreview` 另画 `live-bar-*` / `live-card-*`。
- **不让 Mac 闲置睡眠（2026-09-30，用户：手机控制时 Mac 睡着了，回复被打断，连 Claude 官方的远程也失灵）**：有任务在跑、有终端在干活或等你、或有配对的手机在线时，应用持有 `PreventUserIdleSystemSleep` 断言（`SleepGuard`，由 `GET /live`（忙时每秒一次、闲时每 3 秒一次）和远程信息判断），都没有了就放开；屏幕照常熄灭。原因：用手机控制时 Mac 上没人操作，算作闲置；这台 Mac 设的是闲置 1 分钟睡眠，而 agent 自己只在短时间里阻止睡眠（Claude Code 每次 `caffeinate -i -t 300`），中间一旦断档就睡。通用页 `stay awake while working` 可关。合盖且没接外接显示器时仍会睡。
  - **有终端开着就不睡，忙完再撑 15 分钟（2026-09-30 改，用户：电脑还是会休眠）**：原规则在 agent 回完一轮、手机退到后台时立刻放开，而这台 Mac 闲置早已超过 1 分钟，放开后几秒就睡（电源日志：12:39:40 放开，12:39:45 `Idle Sleep`），你稍后在手机上回复时已连不上。现在：有任务在跑、终端在干活或等你、或手机在线时照旧持有；另外只要有没退出的终端（`GET /live` 的 `open`），接着电源时也持有——开着终端就是还要回来接着用；电池供电时这一条不算，免得开着终端放一夜耗电。所有理由都没了之后再持有 15 分钟才放开（任务刚完、手机刚退后台，人多半还会回来）。判断在 `AgentSwitchMacCore.AwakePolicy`，有测试。
- **终端窗口的原生画面**（terminal-v0 §1 Mac）：终端画面是 SwiftTerm 的原生视图（`TerminalScreen.swift`），垫在网页下面；调试版 `-terminalProbe <dir> -probeTerminal <id>`（配 `-localPort` 与 `AGENTSWITCH_HOME` 指向一个运行中的服务）只打开终端窗口、放在所有窗口后面且不激活应用，在原生画面里输入 `abc`、Shift+回车、`def`，把画面文字、窗口合成图和网页快照写到目录里后退出。
- **省电（2026-10-03，用户对运行中的开发版采样 3 秒后问：“是不是还得优化一下 cpu/gpu 占用”）**：采样里主线程最忙的是终端画面的重画（SwiftTerm `TerminalView.draw`：收到输出就重画，每格颜色从 NSColor 转一次 CGColor，每段重新排版），另有几个定时动画在窗口看不见、没有任务时也一直刷新。改动：
  - **终端画面看不见时不画**：AppKit 对被挡住、最小化、应用被隐藏的窗口照样重画（实测画面一直以每秒 ~20 次重画，系统的渲染线程也跟着画）。现在原生画面看不见时——窗口不在屏幕上（关着、最小化、被其他窗口完全挡住、应用隐藏、在别的桌面）或终端页不在前——SwiftTerm 的重画请求被拦下（`NativeTerminalView` 的 `setNeedsDisplay` / `needsDisplay`），回到眼前时整屏重画一次。
  - **看不见时输出攒着一起喂**（`AgentSwitchMacCore.TerminalFeedBatcher`，有测试）：看得见时照旧来一段喂一段（SwiftTerm 自己按每帧最多一次合并重画，打字回显不受影响）；看不见时输出先攒着，最多 0.25 秒或攒到 64 KB 就一起喂进去（程序问终端的话仍很快得到回应，缓冲区一直跟得上），尺寸、退出、终端删除之前先把攒着的喂完，快照来了或换了终端就丢掉（快照里已经有）。回到眼前时先喂完再画。
  - **画格子少转颜色**：方框字符（Claude Code 输入框整行的 `─`）、方块元素、Powerline 符号改用 SwiftTerm 已有的 CGColor 缓存，不再每格把 NSColor 复制、转换两三次（`Vendor/SwiftTerm/PATCHES.md`，只改这三处）。看得见时一次重画的采样：方框字符从 27–28 降到 8–12，颜色转换从 18 降到 0–1，整个重画从 135–149 降到 115–122（每 3 秒的采样数）。
  - **顶栏不再每一步都量整页**：主窗口的页面容器嵌在顶栏的 SwiftUI 里，SwiftUI 每次布局都让 Auto Layout 量一遍它的大小（要走遍各页的全部视图），顶栏的转圈每走一步就量一次；现在它直接取给它的大小（`ContentHost.sizeThatFits`，样子不变）。
  - **动画**：只在看得见、有东西可动时动，见 ui-v0 §7.4（2026-10-03）。
  - **试过、没用的**：SwiftTerm 1.18 自带的 Metal 渲染器（`setUseMetal`；着色器要 Xcode 的 Metal Toolchain 编译，这台机器上有）能跑，但 CPU 不降（单次测量 10.2% 对 9.7%）：每行的排版、取字形仍在 CPU 上做，而 macOS 26 起 Core Graphics 的绘制本来就记成显示列表交给系统的渲染线程用 GPU 画；它又是实验性的，`layer.render` 取不到画面，所以不用。按显示帧或更低的帧率合并输出：看得见时 SwiftTerm 已按每秒 60 帧合并重画，再压低只会让输出变慢，不做。行排版缓存（长的段也按内容复用 CTLine）：省得很少（在测量误差以内），不做。emoji 每次重画都重新解码 PNG：这台机器上的采样里没有复现（绘制交给渲染线程后字形有缓存）。
  - **测量**（优化版构建 `swift build -c release -Xswiftc -DDEBUG`，调试探针 `-perfProbe`，见 `packages/mac-app/README.md`；改前改后交替各跑两次取平均，CPU 是 `ps -o time=` 的差值除以时长，每段去掉开头 2 秒）。一个仿 Claude Code 的终端（119×47，状态区每秒 20 帧、每 250 ms 一行新输出）：

    | 终端页在前时 | 改前 | 改后 |
    |---|---|---|
    | 窗口在屏幕上 | 10.1% | 9.2% |
    | 窗口被其他窗口挡住 | 9.7% | 1.6% |
    | 最小化 | 9.7% | 1.6% |
    | 应用被隐藏 | 9.7% | 1.5% |
    | 切到 Dispatch 页 | 2.2% | 1.6% |

    看不见时剩下的是接收和解析输出；挡住时 3 秒的采样里主线程忙的样本从 200 降到 20，渲染线程从 21 降到 0。设计预览的假数据窗口（Dispatch 页有进行中和等你的任务，没有终端）：Dispatch 页在屏幕上 17.8% → 12.5%，切到 Terminals 页 12.3% → 0.9%，被挡住、最小化、应用隐藏 13.8–14.3% → 0–0.1%。
  - **省电，第二轮（2026-10-05，用户：排查一下app有没有性能问题；看过结果后：全修掉）**：对装好的应用采样：窗口被挡住时 0.5–4%（上一轮的效果还在），窗口在前、终端里 agent 在工作时 12–34%，主线程约三分之二的时间在终端重画和提交上；另外应用每秒向服务发约 4.4 个请求，每个都是新连接。原因与改动：
    - **只重画变了的行**（`Vendor/SwiftTerm/PATCHES.md` “Rows drawn again only when they changed”）：SwiftTerm 记“要重画的范围”只有一个从最小行到最大行的区间，而光标移动也算碰到一行。录了一段真实的 Claude Code 工作时的输出（每秒约 11 段，每段把光标归位、下到状态行、写一个字符和一个词、再把光标停到最后一行）：110 段里 107 段让整屏 46 行重画，实际变了的平均 1.4 行。每行本来就有自己的修改计数（`BufferLine.generation`），现在视图只把计数变了的行（以及被明确要求重画的行：换颜色、指针下的链接）送去重画。验证：补丁自己的测试（`Vendor/SwiftTerm/Tests`，在该目录 `swift test`）里，1600 段混合输出之后“只画被要求的部分”的屏幕与整屏重画逐像素一致；改前改后两版的真窗口在同一段输出播完后，终端区逐像素一致。
    - **客户端共用一个会话**：`AppModel.client` 每次取用都新建 `DaemonClient`，原先每个都带一个新的 `URLSession`，于是每个请求一条新连接（还各有一组系统队列）。现在默认共用 `URLSessionTransport.shared`，请求走同一条保持着的连接。终端流断开重连时，旧流的会话也一并释放（原先只在主动断开时释放）。
    - **历史会话没变就不重传**：`GET /sessions` 的回答带内容的版本（`ETag`），带着版本来问（`If-None-Match`）而列表没变时回 304、不带内容（control-v0 §3）；Terminals 页约每 20 秒问一次，这台 Mac 上那份列表是 580 KB，原先每次都传、解码、比较一遍。
    - **菜单栏的 `GET /live` 闲时放慢**：有任务在跑、有东西等你或刚结束时照旧每秒一次（胶囊上的计时要跟着走），什么都没有时每 3 秒一次（`LivePace`，有测试）；新开始的事最多晚 3 秒出现在胶囊上。
    - **测量**（方法同上一轮，`-perfProbe`，优化版构建；假 agent 循环回放上面那段真实录像，终端 100×39，Terminals 页在前；改前改后交替各三次）：13.9 / 12.9 / 13.5% → 8.7 / 8.8 / 9.2%（平均 13.4% → 8.9%）。改后的 6 秒采样里终端重画只剩 35 个样本，余下的是系统提交画面、SwiftUI 更新和收流。窗口越大、行越多，省得越多（省掉的与整屏行数成正比）。
    - **打字的请求一次一个**（`AgentSwitchMacCore.TerminalWriteQueue`，有测试）：agent 开了鼠标跟踪时，指针在终端上每动一格就有一段上报，原先每 4 毫秒攒一次就发一个 `POST /terminals/:id/write`、排着队一个个发。现在同时只有一个请求在路上，期间攒下的在它结束时一起发；单独打字和原来一样，按下就发。换终端时，为上一个终端打的字先发给它。
    - **没做的**：鼠标移动时 SwiftUI 的悬停命中测试（采样里约 1%）。上一轮“试过、没用的”里 Metal 渲染器的结论不变（本轮一开始又提了它，查到这条记录后放弃）。装上之后对真实使用采了一次（窗口在前、Claude Code 在工作、终端 163×46，12 个读数）：5–16%，平均约 9%；改前同样情形是 12–34%（当时终端 121×46）。只此一次，没有交替对照。
- **退出**：应用同时是服务，⌘Q 或程序坞的“退出”会停止服务、中断正在运行的终端和任务，所以先确认一次（可勾“不再询问”，通用页 `confirm quit` 可恢复）；注销、重启、关机和应用自己的更新不问。菜单栏面板的 `quit AgentSwitch` 是明确的退出，不再问。
- **图标**：像素版的“一分三”标记（亮着的车道在上）、1 像素硬阴影、台阶补半亮、亮车道微辉光，放在终端的黑底和淡扫描线上（`docs/design/implemented/depth.html` 的“应用图标”）；`packages/mac-app/scripts/make-icons.swift` 同时画 Mac 的 `AppIcon.icns` 和 iPhone 的三张（普通、深色、着色），格子落在 1024 的 8 的倍数上，缩到 128 仍是整像素。 **2026-10-04 起换成叠窗（ui-v0 §10）**：两个图标各是一份 Icon Composer 的分层文件——经典版 `AppIcon.icon`（液态玻璃，包里的图标）和像素版 `AppIconPixel.icon`（外观设置是 Pixel 时，Mac 的程序坞在运行期间用它，iPhone 把它作为备用图标）；`make-icons.swift` 写出这两份文件（Mac 的 `Resources/` 与 iPhone 的 `App/` 各一套）和程序坞用的 `AppIconPixel.png`，两个工程把 `.icon` 交给资源编译器，不再有手写的 `AppIcon.icns` 和 iPhone 的三张 PNG。
- **复制配对链接**：只写本机剪贴板（不经通用剪贴板同步），标记 Transient/Concealed，配对码过期时若仍是这次写入就清掉。
- **调试覆盖**：runtime 路径覆盖只在 Debug 版生效；端口、执行器等覆盖保留给冒烟测试。
- **打包**：`packages/mac-app/scripts/build-app.sh` 下载并按固定 SHA-256 校验官方 Node 24（darwin-arm64；`node:sqlite` 需要 ≥ 22.13）和 python-build-standalone CPython 3.12，装入 daemon（`npm run build` 的 `dist/` + `config/` + `ui/` + `package.json` + 生产依赖）、secret-gate（装进内置 Python，`bin/secret-gate` 是 `python -I -B -m secret_gate.cli` 的包装，整包可搬移）和 `runtime/secret-gate/AGENTS.md`（执行者的 gate 指南），用 xcodegen + xcodebuild 构建，组装到 `AgentSwitch.app/Contents/Resources/runtime/{node,daemon,python,secret-gate}`；签名默认用钥匙串里的“Apple Development”证书，没有才 ad-hoc（`SIGN_IDENTITY` 可指定，2026-09-25 起）——macOS 的隐私授权（文件和文件夹、App 管理等）认的是签名身份，ad-hoc 签名按哈希认，每打一次包就成了“新 App”、授权全部作废，这就是反复弹授权框的原因；证书签名下换多少次版都算同一个 App，授权只给一次。每次构建都重新校验并解压 Node/Python 压缩包；Python 依赖用 `--require-hashes --only-binary=:all:` 按哈希安装（`scripts/python-requirements.txt`，`scripts/lock-python.sh` 刷新）；secret-gate 先离线构建成 wheel 再装；包内不留本机路径（构建最后检查，含用户名即失败）；`APP_OUT` 指定输出，目标正在运行时拒绝覆盖。约 557 MB，其中 208 MB 是 Claude Agent SDK 自带的 claude 可执行文件（以后可以改用用户自己装的 claude）。不开 App Sandbox（要启动用户安装的 CLI、读 `~/.secret-gate`），关闭 hardened runtime。发布签名与公证另议。
- **daemon 启动**：`runtime/node/bin/node --no-warnings=ExperimentalWarning runtime/daemon/dist/cli.js serve`，必须设 `SECRET_GATE_BIN`（否则回退到仓库 venv 路径，.app 里不存在）；另设 `AGENTSWITCH_REMOTE_NAME`、`OPENCODE_BIN`、`AGENTSWITCH_OPENCODE_PORT`（开发用 daemon 占着 4712 时要改）。SIGINT / SIGTERM 正常退出。
- **Claude Code CLI**：应用把用户自己装的 `claude` 路径交给 daemon（`CLAUDE_BIN`），模型探测、额度探测、Claude 执行器和 claude-code 规划模型都用它（规划模型起初漏了，每次都“服务调用失败”，2026-09-24 修）；
- **四个 agent 的程序**（2026-10-06，agents-v0 §3）：`claude`、`codex`、`opencode`、`pi` 各用哪一个安装在 设置 › Agents 里选（各家自己的安装、测试版、指定版本，Codex 另有 ChatGPT App 那份），应用启动服务时经 `CLAUDE_BIN`、`CODEX_BIN`、`OPENCODE_BIN`、`PI_BIN` 交给它；没选时用各家自己的安装，和以前找到的一样。`CODEX_BIN` 先于模型目录文件里写的路径，`PI_BIN` 先于 PATH。改了选择要重启服务才生效。
- **换新版（2026-09-25，assistant-v0 §5）**：新构建放在运行中 App 旁边的 `next/AgentSwitch.app`（`APP_OUT=build/next/AgentSwitch.app scripts/build-app.sh`），菜单栏出现“有新版本（构建于 …）· 安装并重启…”，手机「设置 › 新版本」也能确认（`POST /update/install`，daemon 只留一个请求文件，Mac 应用每 3 秒看一次）。安装全程由 App 自己做（事后留下的辅助脚本做文件操作会被 macOS 的隐私检查卡住，实测三次）：先在后台、限时 15 秒把涉及的每个 .app 改名再改回，确认 macOS 允许（“App 管理”，App 在桌面/文稿/下载里还有“文件和文件夹”）——不允许就什么都不停、原样运行，原因写进 `update-result.json`，daemon 下一次检查（≤ 30 秒）让助理在对话里说；允许则停掉 gate 与 daemon、放开单实例锁、把自己挪成 `prev-AgentSwitch.app`、新版挪进来（后台、有时限，超时即放弃并重新启动旧版，被卡住的那步事后放行也不会再挪），以新实例启动新版并隐藏菜单栏图标等待：150 秒内新 daemon 应答则旧实例退出，否则停掉新版（先正常退出、再强制、再清掉它的子进程），新版留作 `failed-AgentSwitch.app`，旧版挪回并重新启动。结果都写进 `update-result.json`，新起来的 daemon 在对话里报一句（“新版本已安装 / 未能启动，已恢复为上一版本 / 新版本安装失败。原因”）。新版的 daemon 应答、旧实例也已退出后，新版删掉 `prev-AgentSwitch.app`（2026-12-14，用户 #926：它留着会在 Spotlight、启动台里多出一个 “prev-AgentSwitch”）。**需要用户在 Mac 上一次性允许**：系统设置 › 隐私与安全性 › App 管理 › AgentSwitch。
- **网关 CA**：执行器环境除了代理，还带 `SSL_CERT_FILE` / `REQUESTS_CA_BUNDLE` / `NODE_EXTRA_CA_CERTS` 指向 `~/.secret-gate/ca.pem`（design-v0 §3）。开发用 daemon 从配过 `scripts/env.sh` 的终端启动，继承了这几个变量，所以一直没暴露；应用给 daemon 的是干净环境，执行器里的 Python / curl 经网关访问 HTTPS 全部“unable to get local issuer certificate”（2026-09-24 修，`gateEnv` 统一带上）。它已有用户钥匙串里登录凭据的授权，SDK 自带的那份签名不同，会被系统再问一次。
- **工作目录与“文件和文件夹”权限**：daemon 以数据目录为工作目录，模型探测和额度探测在临时目录里跑。原因是 Claude Code 会逐级向上找 `CLAUDE.md`，只要工作目录在“桌面/文稿/下载”下面，它就会卡在打开文件那一步，等 macOS 给发起它的应用（AgentSwitch）授权。任务本身若要在这些文件夹里的项目上运行，需要在「系统设置 › 隐私与安全性 › 文件和文件夹」（或完全磁盘访问权限）里给 AgentSwitch 授权；「环境」页有说明和跳转按钮。应用本身建议放在“应用程序”文件夹。启动宽限 120 秒；探测超时会中止 CLI，不留孤儿进程。
- **本地网络权限**：macOS 15 起，Mac 端发布 Bonjour 也要“本地网络”授权；没授权时应用 10 秒内发布不出去就在菜单里提示去“系统设置 › 隐私与安全性 › 本地网络”允许。之后用户放行了，macOS 照样发布、却不再告诉这次登记（用户 #3599），所以写了 Blocked 以后应用自己浏览 `_agentswitch._tcp`，找到同名、同端口、TXT 里 `fp` 也相同的（同名同端口的另一台 Mac 证书不同，审计 #3609）就写 Published；没找到 5、10、20、40 秒后再找，之后每分钟一次，即从 Blocked 起第 0、5、15、35、75、135 秒……浏览，满等过一分钟仍没找到才重新登记，第一次在 Blocked 后 135 秒（从开始发布算 145 秒），之后每分钟一次（手机那边会看到它消失又出现，所以不早做；lead #3600–#3606）。
- **CA**：“复制 CA 到 `~/.secret-gate/ca.pem`”自动做；“加入登录钥匙串”只在用户点按钮时做（`secret-gate install-ca` 会两步一起做，所以应用没有直接调用它）。
- **执行器路径**：`targets.yaml` 里写死的 codex 路径（如 ChatGPT.app 内的）在别的 Mac 上不存在时，daemon 改用 PATH 上的 `codex`。

- **节点（2026-10-10，`mesh-v0.md` §5.2、§9）**：设置里的 `Devices` 换成 `Nodes`（这台 Mac 作为节点、每个配过对的节点和手机、两个方向各一个开关、`Pair With a Link…`）；主窗口顶栏多了节点选择，选了别的节点以后各页都是那个节点的，顶栏下面有一条说明和 `[ Back to This Mac ]`。应用仍然只连本机的服务：别的节点的请求是在路径前加 `/nodes/<节点>`，由本机服务转过去。

## 5. iPhone 应用（本轮做骨架）

- SwiftUI，iOS 17+，Swift 6，xcodegen 生成工程；纯逻辑放在可在 macOS 上 `swift test` 的 `AgentSwitchKit` 包里（接口模型、配对链接解析、地址选择、SSE 解析）。手机不做加密，也不手写密码学：要加密的值交给节点（§3）。只用仓库里的包，没有外部依赖（审计 #1069）。
- 构建环境：Xcode 26.4（iOS 26.4 SDK）；部署目标 iOS 17，可装到 iOS 27 的手机上。用 iOS 27 SDK 构建需要 Xcode 27。模拟器构建需要安装 iOS 模拟器运行时（约 8.5 GB）。
- **配对**：相机扫码或粘贴链接 → 钉住指纹调 `/pair` → 令牌存 Keychain（仅本机、解锁后可用），服务器信息存本地。
- **两个标签页（2026-09-28）**：`Dispatch`（调度：现在的对话首页；2026-10-02 由 `Tasks` 改名，dispatch-v0 §0）与 `Terminals`（手动：AgentSwitch 的终端，terminal-v0 §1）。终端屏幕用 SwiftTerm（固定 1.18.x；构建需 Xcode 的 Metal Toolchain）。「设置 › 编码会话」移到 terminals 里。视觉按 ui-v0 §7。2026-10-02 加第三个标签页 `Browser`（Mac 上服务持有的浏览器，browser-v0 §1）：像素地球图标（2026-10-03 重画得更干净），按持有者分组的标签列表与本地服务、新标签、实时画面（点击、滚动、右键、本地缩放）、接手与交还、打字与密文填入；角标是等你的 agent 标签数。
- **底栏四项，打开先到 Terminals，向下滚动时收起（2026-10-07）**。用户：然后手机默认进入 terminal 页吧，设置也放到下面的液态玻璃面板里，是不是应该弄一个自动隐藏？你找一下 Apple 的自动隐藏逻辑规范。
  - 应用打开落在 `Terminals`（原来是 `Dispatch`）。实时活动与通知点进来仍去它们指的那一页。
  - `Settings` 成为底栏的第四项（`Dispatch` · `Terminals` · `Browser` · `Settings`），原来是 Dispatch 页右上角齿轮打开的一张表单；齿轮去掉，设置页不再有 `Done`。
  - **自动收起照 Apple 的做法，不自己写**。查到的规范（developer.apple.com，SwiftUI `TabBarMinimizeBehavior` 与 HIG「Tab bars」）：
    - iOS 默认不收起（`automatic`：“On iOS, iPadOS, tvOS, and watchOS, the tab bar does not minimize”）。要收起须写明 `tabBarMinimizeBehavior(.onScrollDown)`（iOS 26 起，只在 iPhone 上生效）：“Minimize the tab bar when downwards scrolling starts”，收起是“becomes smaller so that the content behind it has more room”，往回滚就恢复。另有 `.onScrollUp`（向上滚时收起）和 `.never`。
    - HIG：“A person can exit the minimized state by tapping a tab or scrolling to the top of the view.”
    - HIG 同时要求不要把底栏藏掉：“Make sure the tab bar is visible when people navigate to different sections of your app. If you hide the tab bar, people can forget which area of the app they're in.” 例外只有盖住它的模态页。它举的收起的例子是带附件的底栏（音乐的迷你播放器收进底栏一行）。
  - 所以我们用的是 `.onScrollDown`：列表往下读时底栏**缩小**成当前这一项，往回滚或滚到顶恢复，点它也恢复；不是隐藏。iOS 26 以前没有这个状态，底栏照旧。终端页、任务页这类“进到一件事里”的页面照旧整个不显示底栏（它们本来就占满屏）。
  - **Dispatch 页不缩小**（同日，用户发来截图：这个页面处理一下，你看看是不是不太协调）。我原先以为它是从底部往上读的对话、很少向下滚，实际一滚就缩了：输入框留在原处，下面空出一条，角上孤零零一个圆钮。Apple 的做法是让附件跟着缩小的底栏排成一行，但输入框做不了附件（它会长高，还要跟着键盘升起）。所以这一页底栏保持原样，输入框仍然坐在底栏上面。
  - 同一张截图里另一处不协调：对话里连着八条一模一样的“新版本已安装（构建于 …），服务运行正常。”——每装一次服务就加一条。改成**连着的几次安装只留最新一条**（它说的是现在跑的哪一版）；中间说过别的话的不合并，安装失败和回退的照留。服务每次启动时整理一次，所以已经堆着的那几条在下次安装后就没了。手机原来只收新增的消息，Mac 上删掉的行在手机上要等重开应用才消失；现在收到一条提示、以及应用回到前台时，会把 Mac 现有的最新一段整段读一遍，Mac 没有的行这里也去掉（Mac 主窗口里删掉的对话行同样受益）。
- **多台 Mac（2026-09-27）**：手机可以配对多台 Mac，同一时间只连“当前 Mac”，在设置顶部切换。
  - 存储：`macs.json` = `{active: <指纹>, servers: [ServerProfile…]}`，按证书指纹区分；令牌仍按指纹存 Keychain，每台一个。旧版的 `server.json` 在首次启动时迁移成只有一台的 `macs.json` 并删掉。
  - 配对：扫到已配对的指纹就更新那一台（新令牌、新地址），扫到新指纹就加一台，两种情况都切到它。配对成功前不动已有的配对。
  - 切换：停掉当前连接，清空从上一台取来的任务、会话、审批、对话、用量和“指定执行者”，再连新的那台；输入框里的文字和附件保留（附件在发送时才上传）。实时活动跟随当前 Mac。
  - 移除：“移除此 Mac”删掉当前这台的令牌和配置，切到剩下的第一台；一台都不剩时回到首次配对页。配对失效时的“重新配对”直接打开扫码。
  - 密文：新造的密文记下是给哪台 Mac 造的（`mac` = 指纹），因为密文只能被造它时那台 Mac 的 gate 解开。插入和管理只列出当前 Mac 的、旧版留下未标记的，以及标记的 Mac 已不在列表里的（重装后重新配对指纹会变，这些多半还是给这台的）。
  - 不做：同时连多台、在后台跟踪非当前 Mac 的任务和提问（要等推送）；Mac 端本来就支持多台设备，不用改。
- **连接**：优先 Bonjour 发现且指纹前缀匹配的局域网地址，其次二维码里的局域网地址，再次 Tailscale 地址；每次用 `/healthz` + 带令牌的 `/me` 探测；网络变化（`NWPathMonitor`）时重选。所有请求都经过钉住指纹的 `URLSession`。连上后 `GET /addresses` 取 Mac 现在的地址更新存档（2026-09-26）。
  > 2026-10-07 用户：局域网 ip 是写死的？我换个网络环境换个局域网 ip 就连不上了，应该连接上的时候自动更新局域网 ip 吧。地址不是写死的——Mac 每次都报当前网卡的地址并用 Bonjour 广播，手机连上时也已经在更新——但有两处缺口，补上了：
  > - **连着的时候也问**：原来只在“连上”的那一刻问一次。手机经 Tailscale 一直连着、Mac 换了网络，手机就不知道。现在连接期间每 5 分钟问一次，回到前台时也问一次。
  > - **记住以前的地址**：原来存档里的局域网地址整个换成 Mac 现在的，Mac 在两个网络之间来回，每换一次手机都得靠 Bonjour 或 Tailscale 重新得知。现在把现在的排在前面、以前的留在后面，最多 8 个（`ServerProfile.rememberedLAN`）；回到去过的网络，即使那里发现不了设备、Tailscale 也没开，照样连得上。证书钉着指纹，旧地址上换成了别的机器也连不上它。
  > 仍然办不到的：Mac 到了一个**没去过**的网络，那里不让设备相互发现（很多办公、校园 Wi-Fi 如此），手机上的 Tailscale 又没开——这时手机没有任何渠道得知新地址。出路是开一次 Tailscale，或者重新扫 Mac 上的配对二维码（扫到已配对的指纹只更新那一台）；排障页的“常见原因”里写了这一条。设置 › Mac 列出上次选线路时每个地址的结果与原因。
  > 2026-09-27：Tailscale 地址一律“TLS 错误导致安全连接失败”（0.1 秒，`-1200`/`-9802`），Safari 却能打开。原因是 iOS 的 App Transport Security：它放过私有网段与回环地址，不放过 Tailscale 的 100.64.0.0/10 和 `*.ts.net`，自签证书在系统层就被拒，走不到我们的指纹校验；`NSAllowsLocalNetworking` 也不覆盖。改为 `NSAllowsArbitraryLoads`（模拟器验证：Tailscale IP 通、错指纹仍被我们的代理拒）。应用只有这一条出网路径（经钉指纹的 `URLSession`、只用 https），不加载网页和图片，所以放开 ATS 不增加面。调试版 `-tlsProbe host1,host2 -tlsProbePin <指纹>` 在 Documents/tlsprobe.txt 写出每个地址的底层错误。
- **页面（2026-09-24 改为单输入框）**：
  - **首页（2026-09-25 起是和助理的对话，见 assistant-v0 §1.1 与 §6 第 2 步；下面的日志部分照旧用于任务卡片）**是唯一的主界面：底部一个输入框（原为发送即 `POST /tasks`，现发给助理 `POST /assistant`；不带线程、不带父任务，归属交给路由器；等 Mac 最多 60 秒，因为 sealer 可能要 30 秒；连接断了就提示“结果未确认，先看日志再决定是否重发”，不自动重发；输入框不自动纠错）；上方是日志，按时间从旧到新排列最近的任务，每条显示你发的话、状态与执行者、进行中任务的实时事件尾巴（最多同时跟 3 条流，其余靠轮询）、结果或错误；这条任务待处理的审批和问题直接嵌在日志里作答。点一条日志进完整事件流（取消、交接在那里）。不属于日志里任务的待处理审批，顶部显示“还有 N 项待处理”，点开是全部待处理项的列表。实时流只在首页可见时跑，续传从收到的最后一条事件算起。
  - 输入框左侧的“+”只放三件事：插入已保存的密文、生成新密文、给下一条任务指定执行者（选了显示成输入框上方可移除的标签；默认是路由器自动选）。没有线程、目录、审批策略这类选项。
  - **删除（2026-09-24 用户要求加显式按钮；2026-09-29 重新设计为只删看得见的东西，threads-v0 手动删除）**：首页每一项长按 `delete`（一问一答连同它建的任务、一条任务、一行提示）；任务页菜单 `delete task`；话题页 `delete topic`；设置 › manage › `clear history` 清空全部记录；`history` 列表每行 `delete`（左滑也行）。都先确认，运行中的给出原因；删完回到上一页。
  - **设置**（右上角）：环境说明 `CONTEXT.md`（编辑、插入密文、保存后显示加密了哪些凭据和校验提醒；有未保存修改时不能下滑关掉；空文件时可载入示例）、密文（生成与管理）；**manage**：`history`（全部任务，搜索，左滑删除）、`models`（执行目标与额度）、`clear history`（清空全部记录，确认后执行，运行中的给出 409 的原因）；Mac 与连接（多台时可切换、添加、移除）、Face ID 开关。
- **权限说明**：本地网络（`NSLocalNetworkUsageDescription`、`NSBonjourServices`）、相机、Face ID。
- **附件（2026-09-24）**：输入框的“+”里有拍照（相机）、照片（多选）、文件（“文件”应用）、粘贴图片（剪贴板有图时才出现）。选中的附件以缩略图排在输入框上方，可逐个移除；发送时先 `POST /uploads`（multipart，一次最多 20 个、每个 ≤ 50 MB，手机端再限总计 ≤ 100 MB），再带上 `attachments` 建任务，文件落在任务工作目录的 `in/`。照片、相机和粘贴的图片在手机上缩到长边 ≤ 2048 像素、摆正方向、转 JPEG（PNG 保持 PNG），重新编码时不带原图元数据（含位置）；GIF 与矢量图原样；从“文件”里选的按原文件发送（超过 50 MB 或读不出的会提示没加上）。附件还在处理时不能发送；只有附件没有文字也能发（任务文本为“请查看附件。”）。上传失败时任务还没建，提示重发。附件区常驻一行提醒：附件不过 sealer，里面的密码会原样给模型（router-v0 §9）。
- **任务的文件**：任务详情里有“文件”一栏（`GET /tasks/:id/files`），分“你发的”（`in/`）和“交回的”（`out/`）；点开先下载到应用缓存（开启数据保护，应用每次启动清空），再用系统预览（图片、PDF、文档）打开，预览里可分享、存到照片或文件；HTML、SVG、XML 只显示源码不渲染（本地渲染会去加载远程资源），可分享。首页日志上，结束的任务有交回文件时显示“📎 N 个文件”（每个结束的任务只查一次）。已知限制：临时工作目录在任务结束后删除，“你发的”随之消失，只剩交回的；同一线程共用工作目录的任务会看到彼此的 `out/`。
- **实时活动（2026-09-25，assistant-v0 §4 本地版）**：任务进行时锁屏和灵动岛上有一个汇总活动（最多三条，等你的在最前），应用在前台时更新，被挂起后停在最后状态、计时照走；点它或“去处理”打开那条任务（`agentswitch://task/<id>`，只认这一种任务链接，配对链接照旧）。小组件扩展只拿显示用的状态，不连 Mac、不存令牌。
- **朗读（2026-09-24，为以后的语音做准备）**：任务详情有“口播”一栏，显示朗读要念的原文（清洗后的口播稿，没有时是它的替代），旁边是播放 / 停止；口播稿生成中或旧任务没有时注明。首页日志上结束的任务有口播稿时，用喇叭图标显示（≤ 4 行，正在念时高亮），结果预览随之缩到 4 行、淡一档。任务详情和日志长按有“朗读”，念任务的口播稿 `speech`（没有就念 `spoken`，再没有就念状态加结果开头）。念之前手机端再清洗一次（去密文、链接、Markdown、长串编号）。用系统离线语音（`AVSpeechSynthesizer`，简体中文）：默认挑已装的最好的普通话声音（高音质 > 增强 > 基础），设置 › 朗读声音 可手动选、试听，并说明去 系统设置 › 辅助功能 › 朗读内容 › 声音 下载更自然的声音（基础声音很生硬；应用无法直接跳到那一页）；音频类别 `.playback`，静音开关打开也能听到。自动播报要等推送。
- **链接**：结果里只有 http/https 链接可点（解析时就去掉其他协议，全局的打开链接动作也只放行这两种），`agentswitch://pair` 之类的链接不会因为出现在模型输出里就被打开。
- **Markdown**：执行者和路由器写的是 Markdown。手机自己按块解析（标题、嵌套列表、有序列表、引用、代码块、表格、分隔线），块内的粗体、斜体、行内代码、链接用系统的 Markdown 解析；任务详情按块渲染，日志预览和事件行压平成带格式的一段。图片一律不加载，只显示替代文字（模型输出里的图片地址不会让手机发请求）；链接点了才用浏览器打开。daemon 自己写的事件行（工具命令、路由）不当 Markdown，免得命令里的 `*` 变成斜体。
- **锁**：Face ID 锁屏是盖在最上层的单独窗口（`LockCover`，比 PixelBox 的确认框和菜单那层还高），底下的界面原样留着：推进去的会话、群、话题、Files 里进到的目录、Browser 的页面、弹出的单子和框、草稿都在，只是看不到、点不到，读屏也选不到（底下的窗口对读屏隐藏），键盘收起、没有输入框拿着焦点，所以外接键盘也打不进字、发不出去；解锁后回到原处（2026-12-16，lead #2859、用户 #2858：原来上锁时把整个界面从视图树里拿掉，解锁后重建，终端里推进去的会话丢了只剩目录；审计 #2860）。退到后台的那一刻（UIKit 的 didEnterBackground）就上锁，赶在系统给多任务切换拍缩略图之前，缩略图里只有锁屏。上锁期间新弹出的确认框也在锁下面、读屏选不到。底下的页面照常轮询，但只有用户看得见时才做的事都等解锁（审计 #2969，`LockCover.locked`、`Seen`）：群和话题不标已读（回答回来时再看一次锁，锁前发出的读也不标），点名你的那条不褪色，终端不把尺寸拿给手机，Browser 不把标签页拿给手机，正在看的终端和群的通知照常弹；在锁下面打开的终端、Browser 页面（比如点了通知）也先不连（不是先连上再断，`start(seen:)`），解锁后的第一次轮询就标已读、连上；终端在锁下、后台时屏幕大小变了（比如上锁时键盘收起）也不发尺寸，解锁后按那时的大小拿（#2978）；退后台上锁时还在路上的拿尺寸请求，回来后不再重开流（#3008）。“看得见”统一是前台且解锁（`AppModel.looking`）：锁着时正看的终端开始等批准、一轮结束，群里等你处理的，都照在后台时那样发本地通知；锁下进到终端不清它已送达的通知，解锁时再清（#3007）。系统换了一个场景（旧的放掉、新建一个）时，旧窗口丢掉，按现在锁没锁在新场景里重新盖上（#2975）；每次上锁记一个号，上锁前开始的 Face ID 验证回来不解开这次的锁。应用到了前台（场景变成 active）就自动弹一次 Face ID，每次上锁只自动弹一次，同一时间只发起一次验证；自动那次失败不提示，留着按钮手动解。手动解失败时说人话，不显示系统原文（2026-12-04，用户 #208/#210：原来锁屏一出现就发起，应用还没到前台，系统拒掉并显示“com.apple.LocalAuthentication 错误 6”，要手动点才行）。
- **省电（2026-10-03，同 §4 “省电”）**：动效只在应用在前台（`scenePhase` 为 active）、有东西可动时动——转圈、等你的闪烁、方块光标、应用标记（idle、off、出错时是静止的图）、在跑的行的轻 glitch、`Quiet 14m` 的检查（只对还在跑的任务）、文字标显形；所有转圈同一个节拍。见 ui-v0 §7.4（2026-10-03）。终端页里 SwiftTerm 的画面这次没有改。
- 推送不做；留 `NotificationSink` 接口。
- **本地通知**（2026-11-11，用户：现在手机端的通知有点问题，就算我开着app 也不会给我推送通知）：查下来应用里没有任何通知的代码，只有实时活动，所以从来没有通知。现在应用自己发本地通知（`App/Sources/Live/Notifier.swift`）：终端新出现“等你处理”（标题 `名字 · Needs You`，正文是问题或要批准的工具）、终端这一轮结束（`名字 · Done`）。应用在前台时也以横幅显示；正开着的那个终端不通知；点通知打开那个终端；同一个终端后一条顶替前一条。第一次有话要说或第一次打开终端页时问系统要通知权限。**限度**：通知是应用得知变化时自己发的，所以只有应用在运行时才有——在前台，以及退到后台后系统还让它运行的那一小会儿。应用被系统挂起或关掉之后收不到，那需要苹果的远程推送（付费开发者计划加一个发送端），仍然没做。只编过模拟器版，真机上没有装、没有看过。
- **慢网络（2026-11-29，用户 #801、#804：tailscale 延迟可能有点大，一直超时；移动设备上也要改，包括缓存策略、加载策略、重连策略）**。
  - 原来的样子：
    - 每个请求固定等 15 秒；探测地址固定 4 秒，Tailscale 也一样。
    - 一个请求没回应就丢掉这个地址、重新选一遍，经 DERP 中转（一个来回一两秒）时会反复判死、反复重探。
    - 断了以后 2 秒起翻倍重试，最多 30 秒；切网络、回前台时马上重选。
    - 终端和浏览器的流断了按 1→15 秒退避续上，从收到的最后一个序号接着（服务补发漏掉的）。
    - 列表每次启动都从空白开始等第一次读取，没有缓存。
    - 同一个读请求同时发两次就真发两次。
  - 现在：
    - **超时随延迟放宽**（`LinkHealth`）：记下正在用的地址每次普通请求花了多久，取平滑值作往返时间。等待时间是 8 个往返，不少于原来的值，最多 60 秒。探测 Tailscale 地址等 10 秒，局域网仍是 4 秒。上传、慢的写操作这类本来就长的请求不计入往返时间。
    - **不一次判死**：同一地址连续 3 次没回应，或者连续 45 秒都失败，才放弃它重新选；在那之前下一个请求还发给它。读请求失败了照旧再试一次，写请求不重试。回前台的检查问两次才算不通。
    - **只是慢就显示 Slow**：有过一次没回应、或者往返超过 1.2 秒时，连接行显示 `Slow · Tailscale`（琥珀色），不显示 Unreachable，列表照常可用。
    - **重连**：断了从 1 秒起翻倍重试，最多 30 秒，一直试下去；切换 Wi-Fi、蜂窝或 VPN，以及回前台时马上重试。流断了照旧从断点续上。
    - **缓存**（`ResponseCache`）：每个页面第一次读到的东西按 Mac 分开存在应用的 Caches 目录里，有终端列表、会话列表、频道列表、一个房间和它最近的消息、一个会话最近一页的记录。下次打开先显示存着的，连接行后面写 `Saved 12:03`，表示这是什么时候存的；新的一到就换掉。没网时也能看。翻到的更早几页不存。移除这台 Mac 时删掉。
    - **加载**：页面本来就只先拉首屏（房间最近的消息、记录最近 60 条），往上翻再按页拉。图片和文件点开或滚到时才下载。同一个读请求在路上时再要一次，就共用这一个请求（`ReadCoalescer`），不重复发。
  - 测试：Kit 的 `ConnectionTests`、`LinkHealthTests`、`SlowNetworkTests` 覆盖往返时间、放弃的规则、等待时间、缓存的存取和请求合并。没在真机或真的高延迟线路上试过。
- **连接与重连，第一批**（2026-12-16，用户 #2488；connection-2476/plan.md 第 1 到 3 条；词与规则和 Android 对齐，在 room-files `connection-2476/batch1-words.md`）。上面“慢网络”里的连接行和重连照这里改了：
  - **连接行**（`ConnectionLine`、`ConnectionPhase`）：自己会好的只剩三种：`Waiting for Network`（手机自己没网，NWPathMonitor 说的；灰色静止的 `wifi.slash`，不转圈，因为这时什么也没在试）、`Connecting`（原来的 Connecting、Reconnecting、`Unreachable · Try N` 合成一种，不报次数）、`Updating`（刚选定地址、网回来用回旧地址、或回前台确认过，还没有普通请求拿到回答）。三种都从离开正常那一刻起满 1 秒才出，中间换成另一种不重新计时，恢复立刻收。`Mac Not Found`（带 Retry）、`Unpaired`、`Certificate Changed` 照旧立刻出。`Slow` 不再上连接行，Settings › Mac 照旧写。列表页在顶上，房间页、终端页在标题下面（终端画面那边是深色的）
  - **重试**（`RetrySchedule`）：出事那一刻立刻试，之后失败 1 次等 1 秒、2 次 1 秒、3 次 2 秒、4 次 4 秒、5 次起每次 8 秒，各乘 0.8 到 1.2 的随机数。正在用的地址被放弃时（连续 3 次没回应）自己立刻选一次，不等下一个请求
  - **没网**：什么都不试，请求立刻失败（`APIError.offline`），正在跑的那轮选址作废；正在用的地址记着，网一回来先用回它，再在后面安静地选一次；计数清零。启动时先读一次当前网络再选址，所以没网时一个地址也不探
  - **网络变化**：有地址时不先清掉，等 0.5 秒后安静地选一次（这 0.5 秒里断网就不选了），选出别的才换；一个都没选出，就对旧地址问两次 `/healthz`，通就留着，不通才变成 Connecting。选址按“轮”算：网络一变，上一轮作废，它晚到的结果不算
  - **前台、后台**：回前台计数清零，有地址先问两次 `/healthz`，没地址立刻选。到后台不排定时重试，网回来、换网也不主动探，只有请求要用时才选
  - **审计 #2557、#2558 之后**：管理器建好时就开始读当前网络，第一次读到之前任何请求、选址、回前台的检查都先等它（没网就一个也不发）；回前台的两次 `/healthz` 也按轮算，中途换网、断网就不再改状态；停下以后不再给地址、不再探。每个请求记着自己拿地址时是第几次连接（`EndpointLease`），换了地址或换了网络（Wi-Fi 直接到蜂窝、地址没变也算，#2638）以后，旧连接晚到的回答和失败都不算进新连接；同一个读合并也只在同一次连接里合并。回前台的检查每次是自己的一次，退后台或再回前台，上一次就作废，不再发第二个 `/healthz`、不再选址，也不再读 Mac 的地址
  - **读按发出的先后采用**（审计 #2639、#2655，`ReadsInOrder`）：同一个东西（发出去的路径加查询）后发的先回来了，先发的晚到时拿到的是后发的那个回答，失败也一样，缓存只写最新的；304 只对发它的那份副本算数，不给别人，而它回来时如果中间已经采用了另一个版本，就去掉 If-None-Match 重读一次；反过来，后发的 304 先说 A 还有效，先发的晚回来却是 B，也重读（#2699）；重读按现在的连接重新取地址，停了就不发；最多重读两次，第三次还被抢先，带回来的已知是旧的，不交出去，当作 304 没有新的：页面留着正在显示的，还没有内容的等下一轮再读，旧的 404 也不会当成 Mac 不支持群聊（#2725）；后发的 304 已说某份副本还有效，先发的、问的是同一份的那个晚到时只是网络错或 5xx，交那个 304，不把旧错误挂到页面上（#2745）；只认网络错（断了、没连上、没网）和 5xx，证书和配对时不一致、令牌失效这类不是网络的问题照旧是它自己的，不被 304 盖住（#2794），取消的也是它自己的；在途的都回来了就不再留着。在真正发出去的那一份里取号，合并进来的拿它处理后的结果。按 Mac 一份，换连接也接着用
  - 测试 `ConnectionPaceTests`（28 个）。拿改之前的代码跑：用到新接口的编不过；只用旧接口的 4 个（换网不丢地址、选到同一个不动、没选出先问旧的两次、没网不试）都是断言失败；审计 #2531、#2532、#2536、#2557、#2558 的时序每条一个测试，把对应的改动拿掉测试就失败。演示屏幕加 `-uiDemoLine waiting|connecting|updating|lost`
  - **没验证**：没在真机上切过网络、开关过飞行模式；连接行只在模拟器的演示屏幕上看过
- **连接与重连，第二批：发消息不怕断**（2026-12-16，用户 #2488；connection-2476/plan.md 第 4 条；和 Android 同一份规则 room-files `connection-2476/batch2-send.md`、`batch2-ios.md`，审计给 Android 的 #2687 到 #2690、#2733、#2772 也照做；服务端的 `Idempotency-Key`，chatroom-v0「重发不重复」）：
  - 群页、话题页按发送：输入框和附件立刻清空，消息立刻出现在页底，是自己的样子，脚上 `Sending…`（转圈）或琥珀色的 `Not Sent · Tap to Retry`（Mac 回了错误时下面一行红字写原因）。点 Not Sent 弹 Retry / Delete；长按有 Copy、Retry（Not Sent 时）、Delete，Delete 只从手机上去掉，它要是其实已经到了 Mac，刷新回来照常显示。Mac 收下后，这一行原地换成 Mac 返回的那条（`RoomsStore.said`，每群留最近 20 条），刷新回来的同一条按 `cid` 对上，不会出现两条也不会有一刻两条都没有
  - 刷新回来带同一个 `cid` 的立刻出队（只认自己发的，成员的同号消息不算），哪怕它那次发送还在路上：那次当场停掉，不变 Not Sent、不再重发，队里下一条马上发。出队前先把刷新读到的那条当作 Mac 的回答记进 `RoomsStore.said`：话题里勾了“同时发送到群”的回复，群页先读到时话题页也马上显示这条，不会只剩话题头等到话题自己读成功（断网时一直看不到），反过来话题先读到时群页也一样（审计 #2984）。Delete 也一样，这一条正在传的图片或文字当场停掉。只停这一条，别的在路上、在等的都不动，只有连接回来才叫醒所有群的队
  - 每条一个编号（32 位十六进制，随机），放在 `Idempotency-Key` 头里，重发、自动补发都用同一个。图片照旧先一张张传进共享文件夹，传好的记住路径，重发不再传；超过 25 MB（413）是“文件超过 25 MB，没有发出”
  - 一个群一条队（群页和话题页一起排），按先后一次发一条；Sending… 的挡住后面的，Not Sent 的不挡；Retry 排到队尾。Retry 经过 `RoomsStore.retry`：Not Sent 重新变 Sending… 时再向系统要一次后台时间（变 Not Sent 时已经还回去了，审计 #2984）；排到队尾是一次写回整条队，中间没有一刻队里没有 Sending…，不然刚要的后台时间当场就还掉了（审计 #3024）
  - 失败怎么算：请求没离开手机（`APIError.neverLeft`：没网、没地址、证书不对，或者底层是拒绝连接、找不到主机、DNS、TLS 握手失败这些还没发出字节的错，`APIError.unsent`，由 `APIError.of(URLError)` 分出来）→ 任何 Mac 都保持 Sending…；可能已经到了 Mac（超时、半路断，`transport`）→ 这台 Mac 上一次发送的回答带了 `cid`（会去重）就保持 Sending… 自动重发，否则 Not Sent；Mac 回了错误（4xx、5xx）→ Not Sent 带原因。读请求遇到 `unsent` 和 `transport` 一样重试一次
  - “可能已经到了”记在这一条上（`RoomOutgoing.mayBeThere`），直到 Mac 收下、刷新认出它或用户点 Retry：中间哪次重试没离开手机也不抹掉。每次发之前都再看一遍：它可能已经到了，而这台 Mac 现在不算“会去重”（等的时候别的群的回答没带 `cid`），就变 Not Sent、不自动再发，队里后面的接着发，只有点 Retry 才再发（审计 #2980：原来只在失败那一刻判断，醒来后照样重发，Mac 上可能多一条）。从没离开过手机的照旧自动发
  - 什么时候补发：连接回来（`OutboxWakes`：没地址变有地址，或换了地址；断网时地址是空的，所以回到同一个 Wi-Fi 也算，审计 #2689）立刻按顺序发；连着却还失败，照第一批的节奏 1、1、2、4、8 秒；没地址、证书不对时只等连接回来。离开屏幕后不按定时重发，退到后台之前定好的也作废，哪怕很快回到前台（审计 #2981：原来只看到点时在不在后台，快速退出又回来会抢在前台的地址确认之前重发）；已经发出的那次让它发完（发送时向系统要一段后台时间，队里没有 Sending… 了就还回去）；回前台确认过地址后接着发
  - “会去重”只看发送的回答，每次都更新，换 Mac 清掉；换 Mac 前发出、换后才回来的回答不算数，也不再从新队里取（#2690）。待发的只在内存里，App 被杀掉就没了
  - 代码：`AgentSwitchKit/API/RoomOutbox.swift`（`RoomOutbox`、`RoomOutgoing`、`OutboxWakes`），`RoomsStore.outbox`、`deliver`，`RoomOutgoingFoot`。测试 `RoomOutboxTests`（27 个）；把规则一条条改回去（没离开手机的变 Not Sent、Delete 不停在路上的、回答后不看换没换 Mac、成员的同号消息也算、不看会不会去重就重发、后台照样定时重发、删一条叫醒所有的；发之前不再看“可能已经到了”、只按最近一次失败记、退后台前定的时还算数、后台里等的也定时、刷新认出时不记那条消息、Retry 不清“可能已经到了”），每条都有测试失败。演示屏幕 `-uiDemoScreen roomsending`
  - 模拟器真点（临时服务、编的群和成员）：在线发出马上落地；服务关掉时发的一直 Sending…，服务回来只送一次（Mac 上一条、带 `cid`）；超长被 Mac 拒绝显示 Not Sent 和“消息太长（最多 16000 字）”，Retry 后同样被拒，Delete 后手机上没了、Mac 上也没有；话题里回复走同一条队
  - **没验证**：没在真机上断网、开关飞行模式发过；后台那段时间到点被系统收回的情况
- **连接与重连，第二批第 5 条：群页只拿新的**（2026-12-16，room-files `connection-2476/batch2-item5.md`，lead #2711、iPhone #2718；和 Android 同一份规则，审计给 Android 的 #2754 到 #2777 也照做）：
  - 手里有读回来的消息时，每 2 秒的轮询带 `after=读回来的最大序号`（`GET /rooms/:id?main=1&after=N`），新消息并进已有的，房间、成员、回执、已读用回来的整份替换。`after` 从读回来的算（上次留下的缓存也算读过的），不从自己发出后页面先显示的那条算，否则会跳过别人在它之前发的
  - 不带 `after` 整份读最近 200 条、按序号盖掉已有的，删掉、撤回、退回的老消息这时才看得到：第一次读、读失败后的第一次（连接回来）、页面打开或换了地址、回到前台、离上次整份读满 30 秒、自己在群里做了操作之后（戳一下、删除、撤回、改群和成员）。Mac 回了自己发的那条，只让下一次读不收 `304`，照旧带 `after`
  - 带 `after` 回来的每一条都进时间线、都拿去对待发的，房间里只留最近 200 条；从房间里挤出去的（整份读挤出去的也一样）留在时间线上面，不会从页面上消失（`RoomTimeline.show`，审计 #2754、#3095）。在手机上删除、撤回的，Mac 说好了就当场标成已删除，之后不管什么读回来都照已删除显示：它在房间最近的 200 条里时，紧接着的整份读可能已经不含它，它被挤到上面，读群再也读不到；删除前发出的读晚点回来也带着原文（审计 #3055，`RoomTimeline`）；Mac 回了、还没被读回来的自己那条（`RoomsStore.said`，接在页底）也一样（#3080）。正好 1000 条：先拿去对待发的，丢掉本地的，同一次刷新里马上整份读（#2777）。整份读回满 200 条而且全在本地最大号之后：丢掉本地的从它开始，从头来之前发出的往上翻，回来不再接上（#2759）
  - 两种读的 ETag 分开记，带 `after` 的只给同一个 `after` 用；一种读回 `304`，按这种读上次回来的样子恢复房名、成员、回执（#2756）；带 `after` 的不进缓存（`ResponseCache.keeps`），下次冷启动看到的还是整份。回答和失败都按发出的先后采用，两种共用一个号，晚到的成功不清错误、不标已读，晚到的 404 不关页面（#2755、#2760）。每次读群详情都是自己的请求，不和路上同样的读合并（#2776，`room()` 带 `alone`）。话题页不变
  - 代码：`AgentSwitchKit/API/RoomReads.swift`（`RoomReads`、`RoomTimeline`），`RoomPageModel.refresh`、`startOver`，`ReadsWholeInFront`。测试 `RoomReadsTests`（13 个）；把规则一条条改回去（失败或回前台后照样带 `after`、不按 30 秒整份读、读失败不要整份、1000 条当普通的并、不认缺口、两种读共用 ETag、别的 `after` 也用这份 ETag、`304` 不恢复、晚到的回答或失败照样采用、`after` 回来的不并进已有的、挤出去的丢掉、在这里删掉的被后来的读或挤到上面时回到原文、缓存不算读过、`after` 进缓存、和路上的读合并、1000 条后还记着旧的最大号、自己发的回来后还收 `304`、重新开始时不丢上面的、删掉的还留着字），每条都有测试失败
  - 模拟器真点（临时服务、编的群和成员，页面里临时加日志看每次读）：打开先整份，之后都是 `after=N`、多半 `304`；Mac 上新说的三条下一次就到；Mac 上删掉一条，`after` 读看不到，19 秒后到了 30 秒的整份读才显示「这条消息已删除」；回前台整份读；手机发一条后下一次 `after` 读不带 ETag，带回自己那条；Mac 的远程端停掉、本机说 250 条再回来：读失败后整份读，200 条全在本地之后，时间线从它重新开始，往上翻正常；在手机上删掉房间最近 200 条里最早的一条，同时 Mac 上来一条新的，删除后的整份读已经不含它，它在上面仍是「这条消息已删除」，过了下一次 30 秒的整份读也还是
  - **没验证**：模拟器里退到桌面应用照样在轮询，所以“退后台很久回来”是用停掉 Mac 的远程端代替的；没在真机上试；一次正好回 1000 条只在单元测试里试过
- **群页标题下的成员**（2026-12-16，用户 #2462、#3113，概念图 #2470，lead #3115）：标题下原来那条可折叠的 `Members` 栏去掉了，时间线多出一行。标题下的 `n Sessions` 换成成员叠在一起的小头像（最多 4 个，经典外观是圆的、像素外观是方的；外圈按状态上色：橙色等你、红色出错、蓝色工作中，没事的不加圈），后面一句最要紧的：`+2 · 2 个等你`（出错的也算等你），没有等你的说 `n 个工作中`，都没有说 `n 位成员`，不超过 4 个时没有 `+n`；房间里还没有成员时照旧写 `n Sessions`。`Compact` 样式下点标题这一块打开成员页；`Title Menu` 样式下标题本来就是菜单，成员在第一项，菜单里的人数和成员页一样不算你自己（原来算上了你，比标题下多 1）。规则在 `AgentSwitchKit/API/RoomPresence.swift` 的 `RoomTitleMembers`，测试 `RoomPresenceTests.testTheWordsUnderTheRoomsName`；头像那一排是 `RoomTitleFaces`（`App/Sources/Rooms/RoomPresence.swift`）。模拟器上对着临时服务真点过两种外观、两种标题样式；头像外圈和 `+2` 用的是演示房间（临时服务里的成员会话都已结束，没有圈）。
- **群页往上滑停在 100 条**（2026-12-16，lead #3079、#3112，查在 #3109）：打开群只画最后 40 行，滑近顶上再多画 30 行、刚才最上面那行留在原处。原来顶上的哨兵只在“不近顶→近顶”变的时候加，一甩停在顶上，加完还是近顶，值没变就不再加：画到 100 行（40+30+30）就停，往下一点再上去只多 30 行，要用搜索跳过去才画到更早的。v1.5.10 起就这样（5ee75f66）。现在哨兵的值带上已经加过几批，每批放回原处后加一，还在顶上就接着画下一批；停在中间照旧不加，打开照旧只画 40 行
  - 放回原处（#3406，审计 #3402、#3404、#3408、#3418、#3419）：第一版（cc469877）是补行后异步 `scrollTo(原来第一行, .top)`，新行还没排好就滚，下一批跟着就来，慢拖时一步加了 120 行、屏幕跳了 3700 多 pt；而且把那行顶到屏幕最上面本身就挪了最多 300pt。`scrollPosition(id:)` 和只靠 `defaultScrollAnchor(.bottom)` 都试过，一样跳。现在补行前记下原来第一行和它在屏上的 y（就是哨兵的底），补的行排好后量那一行，不在原来的 y 就 `scrollTo` 它，锚点按它的高度算成正好落回那个 y，对上了才算一批；最多试 3 次，1 秒没动静也算。不用末尾当参照：同一轮末尾来了条长消息，末尾和读的地方之间就长高了。放回途中不按末尾的位置改“是否在底部”，否则中间位置会让它以为到底了、跟着滚下去。手指按着时不补（iOS 18 的 `onScrollPhaseChange`），按着补了会被拖动的位置盖回去，抬手再补；跳到某条、自己发消息、点 Latest 时不放回，跳到某条后 0.8 秒内也不补
  - 模拟器真滑（iPhone 17、临时服务、编的群“周末小组”，最近 200 条里有 195～197 条“缺口N”）：甩 12 下，改前画到 97 条停住（顶上是缺口154），再慢拖 12 下也只到 157 条；改后每甩两下加一批，画到最早的缺口56，到了屏幕上，每步截图没有空白
  - 跳不跳（lead #3398、#3407）：每步慢拖同样长、停住再松手，记屏顶那条下一步移了多少。不补的步是 +117pt。改前第 9 步补 30 行，那条移了 +1227pt，之后停在 65 条；cc469877 第 8 步一下补 120 行、移了 +3738pt；现在第 9、19、28、37 步各补 30 行，那条都是 +117pt。临时让同一轮里来一条很长的别人消息（只在临时副本里），补的那步也是 +117pt
  - 回归（临时 UI 测试真点）：打开在底部、往上滑出 Latest 点了回底、底部时来新消息跟着、键盘起来末尾还在、搜索跳到某条在屏幕上，都过。搜索那条改前就挂（跳到的那条在屏幕上方 5600 多 pt），现在过了
  - 并发警告（审计 #3438，lead #3439）：`onGeometryChange` 量位置的闭包不在主线程跑，原来在里面读写 `marks`、`settled`、`batches`、`nearTop`。现在它只量哨兵的 y，近顶时连同画它时的 `batches`、`settled`（先取值再捕获）一起交出去（`TopNear`），记位置、能不能补都在主线程的 action 里判断。同文件 `SeenAfter` 里读 `screen` 的同类警告也改成先取值。Release 构建里 `RoomPage.swift` 的警告从 8 条到 0
  - 画满以后往上读更早的（#3112 第 2 件，照安卓 `loadOlder`）：原来画满 Mac 给的 200 条就到头了，要靠搜索跳才读得到更早的。现在都画了、房间的开头还不在页上时，顶上的哨兵近顶就向 Mac 要上一页（`roomMessages(before: 最早一条, limit: 200, main: true)`，`RoomPageModel.readAbove`），放进时间线上面，再照样一批批补。读的时候时间线顶上浮一个小胶囊“更早的消息”（浮在上面，不占时间线的高度）；Mac 说上面没有了（只剩话题里的回复也算）就不再要，页面重来以后才再问；读失败胶囊写“没能读到更早的消息，稍后再往上滑”，顶离开再回来才重读（一直近顶时每帧都会再要一次）。房间里的 `app.banner` 只在配对页显示，所以不用它
  - 读上一页时查出的跳：最后一批要 30 只剩 10 行时计数超过实有行数，上一页到了，多出的 20 行一下画出来、没放回，屏顶跳了 676pt，现在读之前把计数定成已画的行数；上一页到了以后，原来第一行上面没有前一条，带着日期或名字，现在有了前一条就不带了，下面整体上移 58pt，这一次按它的底放回（读之前一直记着第一行的底）；放回的那一帧里哨兵还近顶（读上一页没在它下面加行）就接着补了一批，补的那批放回后下一帧被撤回、跳了一批，现在放回后下一轮才算数、再补
  - 上一页读了两次（审计 #3534）：近顶读上一页还没回来时搜索跳到更早的一条，跳转也要同一页，两边回来各放一次，同一条消息成了两行，`ForEach` 和跳转的目标都重复了。现在 Kit 的 `RoomTimeline.putAbove` 每条只放一次，已有的那条照旧（不拿后到的那份换掉），回它放了几条；读上一页和跳转回来时都核对最早那条还是不是问的那条，不是就是对方已经放了，不再放。测试 `RoomReadsTests.testAPageAboveReadTwiceIsPutOnce`（改前 6 处挂）
  - 读失败的两种时机（审计 #3535、#3540）：读上一页失败原来在核对页面是否重来之前就回“失败”，页面重来后旧的那次超时也会在新页面上挂出失败胶囊、不再读；现在失败也先核对页面重来没有、最早那条还是不是问的那条，不是就当没读。失败晚到、顶已经离开时，原来照样挂上，回顶第一次被它挡住，要再离开再回来才读；现在哨兵记着当前近不近顶，离开后才到的失败不挂，回顶就读，还在顶上照旧挂一次。模拟器（iPhone 17、临时副本让第一次读 8 秒后失败、读的时候甩回下面）：改前失败胶囊一直挂着，回顶 6 下都不读，停在 187 条；改后不挂，回顶第一下就读，画到缺口1。临时副本让读的时候页面重来：改前挂失败胶囊，改后不挂、照常读
  - 跳到顶上附近（审计 #3489）：跳转保护 0.8 秒到期时不会有什么在动，哨兵不再问；现在到期后再问一次
  - 模拟器（iPhone 17、临时服务、编的群，房间共 528 条）：慢拖读上一页的那一步屏顶 +117pt，和不补的步一样，之后每批也是 +117；甩到最上面一直画到“这是房间的开始。”和第一条；临时让第一次读失败（只在临时副本里），胶囊出来、一直近顶时只读了 1 次，往下再回来读到、接着补；读上一页在临时副本里多等 1.5 秒才看得到胶囊（截图）；回归：打开在底部、Latest、底部来新消息跟着、键盘起来末尾还在都过；搜索跳那项这次挂了，查到是原有的：搜索框关掉时输入框重新拿到焦点，`writing` 变真时页面还在底部，0.3 秒后跟到底部，把刚跳过去的又滚了回去（输入框有时拿回焦点有时不拿，所以时过时挂），单独一笔修
  - 搜索跳回去（#3112）：搜索框关掉、输入框拿回焦点时页面还在底部，0.3 秒后跟到键盘上面，把刚跳到的那条滚走。现在跟到底部（键盘起来、有人在回）都等跳转落定（`quietUntil`），和顶上补行一样。模拟器回归连跑两遍都过，搜索跳到的那条在屏幕上（y 326，屏幕中间 437）
- **搜索定位后卡（iPhone）**（2026-12-22，用户 #4245，lead #4253）：群消息的 VStack 不是 lazy，跳到老消息时把那条到最新的全画出来，之后也不收回。现在画的是一段（Kit `RoomDrawn`）：平时最后 40 行；跳过去只画前后各 30 行，滚近上沿或下沿各再续 30 行；点 Latest、自己发消息、滚到底停 1 秒，收回到最后 40 行。下面还有没画的时不算在底部：新消息只出 New，画面不动，正在输入也不显示
  - iOS 18 起，下面还有没画的时，内容变高不跟到底（`TimelineAnchor`），不然滚到下沿会一批接一批续到最新。iOS 17 没有这个接口，没验证
  - 量法：模拟器 iPhone 17、Debug 版、编的 1500 条的群，搜第 120 条跳过去，CADisplayLink 记帧。改前画 1386 行，跳转卡 2.9 秒、之后又卡 3.1 秒，还停错了位置；改后画 50 行，最长一帧 0.1 到 0.2 秒，停在那条上
  - 模拟器走过：跳转、来新消息、往下滚过下沿、往上滚过上沿再读上一页、跳到靠近末尾的、滚到底、从老消息处发一条，屏上的消息号一直连续。没在真机上试。话题页一次最多读 500 条、全部画出，跳转不会让它变多，这次没改
- **话题里的图片和文件（iPhone）**（2026-12-22，用户 #4196，lead #4198）：话题里点开图片，前后翻的是这个话题的图，原来翻的是群里的，只发在话题里的翻不到；正文里写了路径的图也按消息顺序一起翻，群和话题都是（`RoomTextFiles.shown`，和消息下面显示的是同一份，lead #4225、审计 #4343）；长按文件的 Show in Files 打开它所在的文件夹，原来点了没反应。模拟器（临时服务、编的群）两种外观都点过，没在真机上试
- **失败后点 Retry（iPhone）**（2026-12-22，审计 #4301，lead #4306、#4311、#4335）：成员名片上的 Retry 走服务的 `POST /terminals/:id/retry`，带群里说的会话和失败时间（`failed.session`、`failed.at`），由服务在写之前当场核对，不再自己往 `/input` 写 continue。409 显示服务说的原因；504、5xx、没回音写「可能已经重试，请先打开终端查看」，不自动再发；404 带 `gone` 是终端没了，不带、或者群里没说会话，就提示更新 Mac，什么也不发。路上只发一次，有结果后可以再按，同一次失败由服务挡重复。代码 `AgentSwitchAPI.retryFailedTurn`、`RetryLedger`
  - 模拟器 iPhone 17（临时服务、假 agent）：输入框有字被拒、服务停住 20 秒没回音、之后再失败再点只进去一次 continue，两种外观都过；旧服务提示更新，只在经典外观试过。没在真机上试；终端没了、同一次失败重复点、经别的节点转发没在界面上试
- **Wait for Unsent Text（iPhone）**（2026-12-22，用户 #4150，lead #4153、#4160）：设置 › Rooms 在 Safeguard Rewind 下面多一个开关，每台 Mac 各一份，默认开；下面一句说明随开关换，和 Mac、安卓同样的英文。只发改的那一项（`{"holdForDraft":false}`）；旧服务没有这一项，就不显示开关。和 Safeguard Rewind 一次只改一项，没改成就回到原来的值并写出原因（`RoomSettingsHolder`）
  - 模拟器（iPhone 17，两种外观，两个临时服务）：旧服务上没有开关；新服务上关、开、再关，说明跟着换，服务里读到的是最后一次的值。没在真机上试
- **终端页的操作只发给最初那台 Mac**（2026-12-22，审计 #4185、#4205，lead #4187）：Resume、Resume As、Continue As、换文件夹、fork、删除、重启和取消重启，从点下去起就绑定那台 Mac 的 API 和当时的轮次（Kit `MacCall`、`ResumeOperation`）。每次发送前和回包后都核对，中途换了 Mac 就不再发送，晚到的结果和错误都丢掉；目标 Profile 跟着这次操作走，不再按会话 id 另存
  - 换 Mac 时收起终端列表上的所有确认框、菜单、提示、已打开的终端页和选择（`TerminalsTab.settle`）；`Restarting` 标记一起清掉，旧 Mac 的收尾不动新 Mac 的标记
  - 审计 #4278、#4280：点了确认、还没开始发就换 Mac 的空档也堵上。删除从弹出确认框起、终端页从打开起就带着那台 Mac，取消重启和跟到新终端都用它；刷新列表、会话、配置和 git 每读完一样先核对，旧 Mac 晚到的不写进新 Mac 的列表。审计附的 7 例都过
  - 审计 #4365：列表和搜索结果的行、长按菜单、多选的 Delete、会话页的 Resume 都带着画出来时的那台 Mac（会话页存在 `TerminalRoute.session` 里），不再等点下去才取；换了 Mac 之后才到的点按不弹框、不开页、不发请求。换 Mac 的两套模拟器流程重跑过；“旧行晚到的点按”没法在界面上造出来，没验证
  - Resume As 和 Continue As 的确认框改成英文，和安卓同一套说法
  - 验证：两个临时服务、编的终端，暂停 A、换到 B、再放开 A。旧版会在 B 上弹出 A 的重启确认框和 Continue As 的错误，改后都没有；回到 A 照常能用。只在 iPhone 17 模拟器的经典外观上点过，没在真机上试
- **Restart on New Version（iPhone）**（2026-12-22，用户 #4059，lead #4085，接口见 docs/terminal-v0.md「agent 更新后重启到新版本」）：agent 更新后还跑着旧程序的终端，在手机上重启到新版，接着原会话
  - 终端列表：旧版的行标 `Old Version`，等空下来的标 `Restarts when idle`，正在重启的标 `Restarting`；长按有 `Restart on New Version` 或 `Cancel Restart`；有旧版时列表上面一行写有几个，带 `Restart All on New Version`，一行放不下就上下排。终端页的标题状态旁和 More 菜单同样有
  - 先问 Mac 会怎样（`restartPlan`），确认框列出马上重启的、等空下来的、不重启的和原因，确认才重启；没成的连同 Mac 给的原因列出来。Restart All 只问列表数到的那几个（在跑、旧版、没在排队），Mac 回的清单再按问的 id 过滤（`RestartPlan.within`），已排队的不重交，刚取消的不会又排上（审计 #4112）
  - 从终端页重启，页面换到新终端；等空下来由 Mac 重启的，旧终端没了时按同一个会话找到新终端打开。排着队时退出再进来也跟（`RestartWait`）；Mac 先摘掉排队标记再起新终端，所以标记没了的 5 分钟内旧终端消失仍算重启，在这页取消就立刻不跟（审计 #4205）
  - 确认框（`PixelBox`，所有确认框共用）正文放不下时在框里滚动，按钮一直在；放得下的照旧
  - 模拟器真点（main 的临时服务、编的 Claude Code，改它的程序让终端变旧版）：iPhone 17 两种外观走完单个、全部、排队、取消、再排、空下来后重启；iPhone SE 最大字号两种外观，23 个长名字的清单和 22 条以上失败都能滚到底，按钮能点。没在真机上试
- **房间里的提示看不到**（2026-12-17，lead #3507，查在 #3112 第 2 件）：`app.banner` 只在配对页上显示，配对以后没人画它，房间页、话题页、链接页、建群表单设的提示（`没能读到 #5，稍后再试`、`没有 #n 这条消息`、`#n 已删除`、坐不上的会话、打不开的链接）都看不到，也从不清掉。现在配对以后提示出在最上层一个只放这条的窗口里（`BannerWindow`，在 `RootView.swift`）：屏幕顶上一条，盖过页面、表单、sheet 和全屏页，锁屏和弹框盖在它上面；经典外观是圆角磨砂卡片，像素外观是墨线方框加点阵阴影；点它或 4 秒后收起，只有这条接触摸，下面的页面照常点，不抢键盘；读屏念出来，锁着时不念。配对页照旧，配对成功时清掉配对页留下的提示。提示在的 4 秒里盖住导航栏中间的标题
  - 模拟器（iPhone 17、临时服务、编的群）：群里写“看 #5 那条”，临时服务暂停 30 秒，点 #5，两种外观都出了“没能读到 #5，稍后再试”，提示在时 More 菜单照样打开，4 秒后没了；Release 构建 RootView 0 警告。没在真机上试
  - 配对时只清配对页的提示（审计 #3582）：第一台 Mac 配上时存 Mac 列表失败，`banner` 和 `macs` 在同一轮设，配对成功那下把新的错误也清了。第一版（bb565a6e）记着配对页正显示的那句，配对成功只清那句，后来被下一条换掉。临时副本假装未配对、配对页先显示一句、再在同一轮配上并设一句存储失败：改前存储失败那句没出来，改后出在顶上、4 秒后收；只配上不设新提示时，旧的那句清掉、什么都不出
  - 同一句又说一次（审计 #3588）：配对页已显示“本地存储失败”，再配对又存失败、同一句，按字比较把它当成配对页那句清了。现在照审计的办法：第一台 Mac 存进列表前（`AppModel.save`）清掉配对页的提示，存失败再设新的；`RootView` 只在已配对时看 `banner`（未配对时当它是空），所以配对后同一句也算新的一次。临时副本三例都过（配对时存失败、只配上、配对页和配对时同一句存失败），模拟器日志里没有 Unbalanced calls；Release 构建 0 警告
- **窄屏标题下那行**（2026-12-16，lead #3321，照安卓 f91815ac 的 `RoomTitleLine.ways`）：iPhone SE（375pt）上标题下那行原来被截：`Compact` 样式只剩 4 个头像加 `……5 小时后解散`，等你和 Paused 没了；`Title Menu` 样式的胶囊按整行的宽度排，压到返回键和话题键底下，`解散` 也被切掉。现在这一行按宽度从宽到窄选第一种放得下的：全部；解散时间写短（`5h后解散`，Kit 的 `RoomLifetime.saysShort`，不到一分钟照旧 `即将解散`）；去掉 `+2`；头像一个个减到 1 个；只留一个头像和暂停、时间；只留暂停和时间；最后 `‖ 5h后解散`。暂停和解散时间始终都在；不暂停也不解散时最后是一个头像和那句话。读屏不管显示哪种都读最宽的那句（`Members`，值是 `+2 · 2 个等你 · Paused · 5 小时后解散`）
  - 选的办法：`ViewThatFits` 里按 `RoomTitleLine.ways` 一种一种排（`RoomTitleLineView`），`RoomTitleFaces` 只画给它的那几个头像。`Title Menu` 的标题是菜单的按钮，菜单按它想要的宽度排而不是按导航栏给的宽度排，所以外面套一层 `WidthCap`：窗口宽度减去左右各自占的（左边返回键到 60pt；右边话题键最大字号下 84pt、话题数每一位加 9pt，没有话题键时和左边一样；各再留 8pt）
  - iPad 和横屏（lead #3379）：iPhone 版只做了 iPhone、只支持竖屏，所以没有横屏排版；在 iPad 上是 iPhone 大小的兼容窗口，窗口左上角的三个点也放在导航栏里，返回键被推到 126pt，原来的估算让经典外观的胶囊正好贴住返回键和话题键。现在用 iOS 26 的 `containerCornerInsets` 量窗口左上角被占的宽度（iPad 兼容窗口 66pt，SE 和 iPhone 17 是 0；iPhone 17 启动时有一下报 62，是屏幕圆角，最后是 0）加到左边，宽度改成减左右各自占的，不再按宽的一边乘二。话题数 12 时在 SE、iPad 兼容窗口、iPhone 17 上两种外观、默认和最大字号都截了图，胶囊两边都有空；iPad 上原来两边都贴着
  - 测试：`RoomPresenceTests.testNarrowerTheLineLosesFacesAndWordsButNeitherThePauseNorTheTime`（照搬安卓那几组）、`RoomLifetimeTests.testTheWordsOfWhenItEndsSaidShort`
  - 模拟器（iPhone SE 375pt，演示房间：6 个成员、暂停，截图时临时让它也 5 小时后解散，这处没提交）：两种外观、两种标题样式、默认和最大字号都截了图，`Compact` 和 `Title Menu` 都是一个头像加 `Paused · 5h后解散`，胶囊在返回键和话题键中间；402pt 的手机上是一个头像加 `2 个等你 · Paused · 5h后解散`。临时 UI 测试真点：四种组合读屏都读到整句，点标题照旧打开成员页或群的菜单
- **话题里发图**（2026-12-16，用户 #3113，lead #3115，和安卓 75c110d7 一样）：话题回复框和群页的输入框一样，左边有 `+`（Camera、Photos、Files、Files on Mac、Paste Image）；框换成群页用的 UIKit 文字框（`ReplyTextView`），长按菜单里的 Paste 能粘图。选好的排在框上方，各带 `×`，框里每个是一个 `[Image #1]` / `[File …]` 标记，删掉标记就移除那个。发送和群页走同一条路：发件箱先把图放进群的共享文件夹，再把回复发到话题里（勾了“同时发送到群”照旧），没写字时和群页一样写 `[图片]`、`[文件]`。两个框用同一份规则：Kit 的 `RoomDraftFiles` 管附件、标记、一条最多 10 个和还在读的批数（有单测），`RoomAttaching`、`RoomAttachMenu`、`RoomAttachmentStrip` 是两边共用的 `+`、粘贴和框上方那条。
  - 图还在读时不能发：原来群页用一个开关记“在读”，同时读两批时先读完的那批就把它关了，后一批还没进框就能发（安卓审计 #3136 说的同一种情况）；现在按批数记，最后一批读完才能发，`+` 也一直灰着。
  - 模拟器真点（临时服务、编的群、编的图，经典和像素各一遍）：话题框长按 Paste 粘一张、`+` › Paste Image 再粘一张，框上方两张、框里 `[Image #1] [Image #2]`；键盘弹着点第一张的 `×`，图和标记一起没了；发出的回复在话题里、带图，图进了群的共享文件夹。群页框 `+` 挪出去后照旧：粘图、键盘弹着和不弹着点 `×` 都对
- **草稿留着**（2026-12-16，lead #3171、#3215，和安卓 3153069d、1dcb5c30 一样）：原来话题框的草稿离开话题就没了；终端离开再进来只留字，图没了（字里的旧标记还在，再加的图从 #1 重新数）
  - 话题：每个话题的框（字、图、同时发送到群）放在群页的模型上（`RoomPageModel.topicBoxes`，Kit 的 `RoomTopicBox`），离开话题再进来都还在，离开时还在读的图读完也进这个框；框上方说的话跟着页面走；“同时发送到群”只管这一条，发出后取消勾选（原来离开话题前一直勾着）。离开群就和群自己的框一样清空
  - 话题模拟器真点（临时服务、编的群、编的图）：话题里写字、粘图、勾同时发送到群，回群再进话题三样都在；发出带图，框清空、取消勾选
  - 终端：回复的图和字一起放在 `ReplyDrafts`（应用开着就一直留着），页面再开时拿回，再加的接着编号；发出只拿掉这次带走的那几个（菜单发的命令不带附件，原来会把附件清空）；在页面上关闭、Mac 答应了，或 Mac 那边移除了，就清掉存着的，之后这个页面不再写回（`TerminalPageModel.end`）；没关成、普通返回照旧留着
  - 终端模拟器真点（示例终端、编的图）：粘图写字，回列表再进来图和字都在，再粘是 `[Image #2]`
- **终端回复发送中**（2026-12-16，lead #3277，审计 #3310、#3316，照安卓 #3182 和 `TerminalDraft.afterSent`）：
  - 发送中回复框照样能打字，但不收新的图和文件：长按或键盘的 Paste、`+` 里的各项（发送中本来就是灰的）、Files on Mac 都拒，框上方提示“正在发送，稍后再粘”（这条发出后提示随之清掉，这时就能粘）；Files 页交过来的等这条发完再接。Photos 和文件 App 选的从选中起就算在读，读完前点发送不发，`send` 执行时再查一遍在发、在读。原来发送中能长按粘图（只有 `+` 是灰的），回答回来时框里留着已发的那段和它的标记
  - 回答回来时框里只去掉发出去的那段和它的标记，后打的字留着；菜单发的命令和点选的回答不动框
  - 每个终端一份草稿（Kit 的 `TerminalReply`：字、附件、还没插进框的标记、在发、在读；`ReplyDrafts` 按终端 id 给，`TerminalReplies`），离开再进来的页面拿到的是同一份：离开的页面发的回复晚回，按 UUID 从现在的附件里扣掉带走的，不再把旧页的附件整个写回（审计 #3310：新页删 A 换 B 后旧命令晚回，重开是 B 的标记配 A 的图）；关闭或移除时从 `ReplyDrafts` 拿掉，旧页再写只写到没人用的那份。离开页面后才读完的图，附件和标记一起等着，下次打开时插进框（审计 #3316：原来只存了附件，标记丢了，打一个字附件就被删）
  - 不从框里发的不带附件（审计 #3345）：点选的回答和菜单发的命令一律不带图，哪怕文字里正好有草稿的 `[Image #1]`；原来照文字挑附件，选项“查看 [Image #1]”会把草稿的图发走、草稿里的图也没了。读完的图标记还没插进框时也不发（审计 #3346）：`send` 入口和发送键一起挡，原来读完到插进框之间点发送只发出文字，图留到下一条
  - 测试：`TerminalReplyDraftTests` 10 条（安卓三种时序、命令不动草稿、点选的回答不带草稿的图、同一终端两个页面交错三例、离页后才读完的图、`afterSent`；读完未插框时拒发补在“在读时发送”那条里），新加的两处在 aa2e9a6d 的 Kit 上都挂；Kit 里改坏 6 处（发送中收图、在读时发送、旧的清框、不认待插的标记、写回旧附件、读完才计数）各有挂的
  - 模拟器真点（临时服务、编的终端、假 agent、编的图）：暂停服务进程按住回复，接着打 new、长按粘图被拒并提示，`+` 灰；放开后框里只剩 new，再粘是 `[Image #1]`；按住时返回再进，还是同一条在发、粘图也被拒，放开后这页只剩 new，再进来也是；同样两条在 7137b1f8 的代码上都挂：发送中粘的图收进来、不提示，放开后框里是 `[Image #1] 看这张 new [Image #2]`，重进的页还留着已发出的那张图
- **桌面小组件 Channels（2026-11-27，用户 #754：ios应用我想做个小组件，可以把channels放桌面上）**：主屏幕小、中、大三种，锁屏圆形、长条、单行三种。
  - 显示：每个频道一行，有频道名、最后一句是谁说的和它的第一行、多久以前、没看的条数（点名你的是琥珀色）、等你处理的件数。小号只放一个频道，头上是等你的总数；中号 3 个；大号 7 个。锁屏只放等你的总数和最该看的那个频道。点某一行打开那个房间（`agentswitch://room/<id>`），点别处打开频道列表（`agentswitch://rooms`）。
  - 设置：长按小组件编辑，`Show` 可选 全部按最近 / 只看点名我的 / 自选几个频道（AppIntent 配置）。
  - 外观：跟着应用的外观（Pixel / Classic），配色用应用的；浅色和深色跟系统。
  - 数据从哪来：小组件不连 Mac。应用每次从 Mac 读到频道列表有变化、或者切换外观时，把一份快照写进 App Group 的共享目录（`group.<应用的 bundle id>`，`channels.json`；`ChannelsShelf`），再通知小组件重画。快照只有画出来要用的东西：频道名、条数、最后一句的说话人和第一行、时间；没有地址、令牌，也没有别的消息。换 Mac 或移除 Mac 时快照删掉。
  - 多久刷新：应用在前台时频道列表 3 秒读一次，在后台还能运行时 20 秒一次，有变化就写。应用被系统挂起后小组件停在最后一次的内容，时间照走（每 5 分钟重画一次）。要应用不开也能更新，得有推送，没做。
  - 签名（2026-11-27）：App Group 要求应用和小组件的描述文件都带上这个组。用免费个人团队在命令行自动签名时，Xcode 给了 App Groups 能力，却没有注册我们的组（报 `doesn't match the entitlements file's value for application-groups`，换别的组 id 也一样）。所以组做成开关：`USE_APP_GROUP` 在模拟器上默认开，真机上默认关。关着的时候应用和小组件都不带这个组，照常能签能装，小组件只显示 `Open AgentSwitch`。有付费开发者账号时用 `USE_APP_GROUP=YES scripts/install-device.sh` 打开；组 id 是 `APP_GROUP`，默认 `group.<bundle id>`。
  - 没有 App Group 时（免费个人团队装到真机就是这样）小组件自己去连 Mac（同日，用户 #789：小组件读不到应用的数据和外观）：
    - 应用连上 Mac 后，把这台 Mac 的地址（正在用的排第一）、证书指纹、令牌和外观写进应用和小组件共用的钥匙串组（`团队前缀.com.agentswitch.shared`，`WidgetLink`）。开发描述文件本来就允许团队前缀下的所有组，免费团队也签得上，不用注册。这一项只存在本机，首次解锁后可读，因为小组件在锁屏时也要画。换 Mac 或移除 Mac 时删掉。应用自己的钥匙串组排在第一，所以令牌照旧存在原来的地方。
    - 小组件按顺序试最多 4 个地址，每个等 6 秒，用钉住指纹的连接读一次频道列表，每 15 分钟一次（系统可能推迟）。
    - 小组件编辑里加了 `Look`：`Same as App` / `Classic` / `Pixel`。`Same as App` 用应用写的外观，读不到时用 Classic。
- **换 Mac 时，页面只管自己那台**（2026-12-22，lead #4402、#4416、#4448）：打开时认定一台（`MacCall`，群页是 `RoomPageModel.mac`），之后换了别台就不再读、不再发，晚到的回答和报错也不显示。晚到的 401 不会把新的那台说成没配对（`MacCall.failure`）。
  - 设置各页、会话删除、群和话题里的发送、删除、撤回、戳一下、导出，浏览器标签的开和关都照这样；`New Terminal`、`New Room` 和加会话的面板在换 Mac 时关掉，Browser 标签回到列表。
  - `Files`：每台 Mac 一个浏览器（`FilesSession`），换 Mac 就换一个新的，旧目录、勾选和没答完的问题不留下。
  - `New Terminal` 的文件夹按 Mac 记（`TerminalFolders`，键是 `terminal.folder.<证书指纹>`，和安卓一样）：没记过的只用它自己最近用过的预填。以前共用的那一个，更新后第一次打开时归当时那台。移除 Mac 时一起删掉。
  - 群里的图片和文件大小按 Mac 分开记，同群号同路径不会串。
- **Clash 页的改动排队**（2026-12-22，审计 #4384，lead #4523；`OneAtATime`）：读和写一个一个来，轮到时才按最新的设置改。原来连改两项会同时发出两份整份设置，后存的把前一项抹掉。删除和拖动记的是哪一行的内容，不是第几行，排队期间列表变了也不会改错行。
- **消息为什么没送进去（iPhone）**（2026-12-22，lead #4533；`RoomSeat.blockedSays`）：成员空闲但打不进它的终端时，成员列表写 `Idle · 输入框里有字`，名片在 State 下面写全句 `打不进去：输入框里有字`，标记和字用琥珀；长按自己消息的 `0/1 已读`，看到的是这句，不再只写 `Sent`。@ 候选只有一行，原因放在 agent 名前面，免得被截掉。`正在尝试投递` 不算要用户处理。agy 请你打分时原因代替 `Waiting`。群名下面的“n 个等你”不把它算进去。
- **Trust This Folder（iPhone）**（2026-12-22，用户 #4186，lead #4523、#4557；Kit `SessionTrust.swift`，`TrustLine`）：New Terminal 和群里 Add Sessions、New Room 的新会话，文件夹下面都有这个勾，规则和文字同 Mac 与安卓。默认勾着；取消后开会话带 `trust: false`，由 agent 自己问。停止输入 250 ms 后问 `GET /settings/trusted-folders/check`。旧服务（404）、拒绝、没回都一样：勾变灰，写 `Update the service on this Mac to change this.`。取消了勾又换到还没查到的文件夹时不能开始，可以把勾打回去。群里再加一行新会话时，文件夹和勾一起照上一行。
- **点下去那一刻就定好（iPhone）**（2026-12-22，审计 #4569、#4570、#4575、#4584）：点了按钮，问哪台 Mac、发什么内容，都在开始异步之前取好；弹出页和列表行用的是打开或画出来时的那台，之后换了 Mac 就不发。用在群里 Add Sessions 和 New Room、New Terminal、Topics 页的回复、浏览器关标签和开标签。群里的文件由页面带上它的 Mac（`RoomFileRef.mac`，环境值 `roomMac`），换了 Mac 就不再取；已经在路上的图、大小和失败记录，回来时换了台就不存也不显示（审计 #4620）。`Show in Files` 从点的那一刻起记着是哪台（`FilesModel.OpenRequest`），面板收起后、Files 打开时各核对一次，换台时没用掉的请求一并清掉。Clash 的节点行按画出来的那份列表删和拖；报错按问的是哪件事分开记，测速成功不会擦掉保存失败。
- **清空群消息、多选删除和撤回（iPhone）**（2026-12-22，用户 #4555、#4561，lead #4560、#4598、#4614、#4616、#4640；Kit `RoomClear.swift`）：
  - 群菜单 `Clear Messages…`，确认框里可以先 `Export First…`。消息长按有 `Select`，选好后在下面删除、删除并告知、撤回并退回成员，一次最多 200 条；只选一条时走原来的单条路由。退回后只列出没退回的是谁、为什么。
  - 一个群同一时间只做一件（`RoomDeeds`），进行时清空和删除都点不了。开始的是哪台 Mac 就只问那台，换台后它的回答不算数。旧服务没有这两条路由，提示先更新那台 Mac。
  - 确认框记住打开时的 Mac、清到哪条、选了哪些（`RoomAsking`）。打开和确认时各核对一次，不一致就不发；别处清空时框会收掉。清空请求带 `after`，服务回带 `cleared` 的 409 时按它收掉旧消息，不自动重发；别的错误带 `cleared` 不采纳。
  - 清到哪条（`cleared.seq`）一知道，群页、列表、话题、等你处理里的旧内容就去掉；晚到的回答按收到时已知的编号过滤。没发出的话题回复随话题去掉并说明；群里没发出的话留着，只去掉引用。服务因引用已清空回 409 时，那条马上去掉引用，由用户点重试。开着的话题页会关掉。
  - 手机上存的也清：响应缓存（`ResponseCache.cleared`，编号存在同一文件夹的 `cleared.json`，读和写都按它挡）、小组件的列表、内存里这个群的图片、已送达的通知（Mac、群、编号都对上才删）。关注的话题不再存盘，以前存的删掉。
- **只看某人、全选、选到这里（iPhone）**（2026-12-23，用户 #4742，lead #4744、#4778、#4780、#4784、#4786；Kit `RoomChoice.swift`）：
  - 成员卡和消息长按里有 `只看 TA 的消息`（自己的是 `只看我的消息`），打开单独一页：标题写在看谁、共几条，话题里说的也在内并标出话题，往上一页页翻，返回就退出。点引用、`#n`、话题会回到群里再过去。
  - `全选` 选的是服务给的编号（`messages/numbers`），没加载的也算，之后新来的不带上；超过 5000 条只选最新的 5000，确认框写明还剩几条。超过 200 条不能撤回，按钮下写原因。
  - 选了一条再滑到看不见它，出现 `选到这里`，往上往下都行。起点是按选择顺序第一条还在的（`选到这里` 加进来的从起点往另一头排，`全选` 的从旧到新）；任何一次读到选中的被删，就从选中里去掉它，在途的取编号作废，一条不剩就退出多选（lead #4794、#4802）。只有两头都在连续读到的消息里才直接选；否则（比如自己刚发的先显示了）用编号补齐，旧服务这时不显示这个按钮。
  - `只看` 页从缓存打开时先显示 `正在读取`，等这次从网络来的群详情核对过是同一位才读消息（`RoomOnly.known`，lead #4804）；没读到或等了 5 秒给 `Retry`。
  - `只看` 页不显示已删除的（用户 #4907，lead #4915；群里不变）：读取带 `live=1`，自己再滤一遍；是否到头、下一页的 `before` 按滤掉之前算，一整页都是已删的就接着读下一页（`RoomOnly.isSeeking`）。开着时被删的当场拿掉，也从已选里去掉：群里的读取说的、消息自己标的，带 `member` 读到的页或编号里该有却没有的也算（比那页更旧的不推，lead #4925）。
  - 已知删除或清空的不再能选，本地的 `选到这里` 也滤掉；截断的 `全选` 里有被滤掉的，确认框只写实际选中的条数（lead #4830）。
  - `Rewind Files…` 预览时记下那位的 `member` 和返回的 `rewound`，确认时原样带回（Kit `RewindFiles`，lead #4818、#4820）；从缓存打开的，先等这次从 Mac 读到群详情再预览；没带 `member` 却收到 `rewound`（页面开着时 Mac 更新了）不显示，整页重读后带上再问一次，读不到或换了人就停下并说明（lead #4855）；旧服务给的预览，确认前整页重读，只认这一次读取自己成功，进群时间、终端、`rewound.at` 和预览前一样、也仍没有 `member` 才发（`RewindFiles.isStill`，lead #4871）；Mac 回 409 时收起预览，原因写在这个按钮下面，再点才清掉，文件不动。
  - 认人用席位的 `member`，不用名字（`RoomMember`）。取编号必须带它：手机存的详情里没有时先等最新详情，最新的也没有就是旧服务，只能选已加载的，一次最多 200 条。服务回 409 时退出这一页，清掉选择和确认框。
  - 上一份详情里的名字在新详情里换了 `member` 或不见了，算成员有变化（新加入、只是离开都不算）：已加载的消息全部丢掉，不带 `after` 和版本重读整页，之前发出的读取回来不收，页面回到最新一条；选择、确认框、成员卡、`只看` 页都收掉，之前画出的按钮再点也不执行（`RoomPageModel.membersMoved`）。话题页同样重读。

## 5b. Android 应用（2026-11-11）

起因：手机端只有 iPhone 版；用 Android 手机的人（提出这件事的是三星 S26 Ultra）没法用。

- **同一个设计，两种手机**。Android 版不是另一个应用：页面、文案、颜色、字号、间距都取自 iPhone 版（§5、ui-v0 §7 与 §8），iPhone 上的一点在这里是一个 dp 或 sp。五个标签页的顺序、打开先到 `Terminals`、像素与经典两种外观、演示屏幕的名字都相同。不同的只有系统给的东西（见下）。
- **技术**：Kotlin + Jetpack Compose，Android 10（API 29）起，`packages/android-app/`。分两个模块，对应 iPhone 的包与应用：
  - `kit`：纯逻辑，不含 Android，在 Mac 上跑测试（`./gradlew :kit:test`）。是 `AgentSwitchKit` 逐文件的移植——一个 Swift 文件一个 Kotlin 文件，类型名、成员名相同，包名 `com.agentswitch.kit.<目录>`——连同它的测试。逻辑改动两边一起改：先改 Swift 与它的测试，再照样改 Kotlin。
  - `app`：Compose 界面，加上只有手机才有的东西（`platform/`）。
- **服务端不用改**。配对时平台报 `android`（daemon 接受任意平台名，Mac 应用的设备列表显示为 `Android`）；用的是 iPhone 用的同一批远程接口。
- **与 iPhone 不同的地方**（都是系统给的东西）：
  | 事 | iPhone | Android |
  |---|---|---|
  | 钉证书指纹 | `URLSession` 的代理 | OkHttp + 自己的信任管理器：只比对叶证书 DER 的 SHA-256，不认 CA、不查主机名；每个重载都走同一处比对。不缓存、不存 cookie、不跟重定向、写请求不重发（Mac 关掉的连接见下） |
  | 发现 Mac | Bonjour（`NWBrowser`） | 系统的服务发现（`NsdManager`），同一个 `_agentswitch._tcp` 与 TXT `fp` |
  | 网络变化 | `NWPathMonitor` | `ConnectivityManager`（包含 VPN：Tailscale 是 VPN） |
  | 设备令牌 | Keychain（仅本机、解锁后可用） | Android Keystore 造并保管的 AES-256-GCM 密钥封存，密文放在应用自己的偏好文件里；应用不参与备份与换机迁移 |
  | 造密文 | 不做，交给节点（`POST /vault/seal`，2026-11-25 起，§3） | 同左（原来的 lazysodium 和 `CrossLanguageTests` 已一起删掉） |
  | 扫码 | AVFoundation | CameraX 取画面，ZXing 认码。不用 Google Play 服务：没有它的手机也能用。只认 `agentswitch://` 开头的码 |
  | 终端屏幕 | SwiftTerm | Termux 的 `terminal-emulator` 与 `terminal-view`（Apache 2.0）。和 iPhone 一样只显示：不接键盘，回复走回复框，按键与滚轮按名字发。它不保留 OSC 8 链接，链接只从屏幕上写出来的地址里认 |
  | 行内 Markdown | Foundation 的解析器 | `kit` 自己的小解析器（粗体、斜体、行内代码、删除线、链接），给出带标记的文字段，由界面画；只放行 http/https，图片不加载，HTML 不解释 |
  | 等宽字 | 系统的 SF Mono | 内置 JetBrains Mono（OFL）。它没有盲文字符，所以转圈是照盲文点阵画的，不靠字体 |
  | 通知 | 本地通知，只在应用运行时发 | 本地通知，Android 13 起要先问权限。有事在进行时应用在后台也继续跟着（见下“后台跟随”），所以离开应用后照样发。一轮结束看 `/live` 的 `ended`：成了是 `名字 · Done`，出错是 `名字 · Incomplete`；群消息起的轮次不报，正看着应用时不报；旧服务没有 `/live` 时只从终端状态得知，静音发 `Done` |
  | 实时活动 | Live Activity 与灵动岛 | 一条常驻通知，内容是同一份摘要（`LiveSummary`） |
- **只在一边能跑的坑**：`kit` 的测试跑在 Mac 的 JVM 上，手机上是另一个运行时。2026-11-11 就有一处：`Pattern.UNICODE_CHARACTER_CLASS` 在 JVM 上是必须的，在 Android 上直接抛异常——测试全过，应用一打开 Markdown 就崩。现在这类正则一律经 `support/UnicodePattern.kt` 的 `unicodePattern` 造；调试版另有一个自检页（`--es uiDemoScreen selfcheck`）：在真机或模拟器上把 `kit` 的每个类加载一遍（文件里的正则都在加载时编译），再拿示例数据走几条路径。新加逻辑后在模拟器上跑一次。
- **Mac 关掉的连接**（2026-11-11）：Mac 的服务在一条连接空闲 5 秒后关掉它（Node 的 `keepAliveTimeout`）；OkHttp 默认把空闲连接留 5 分钟，只在空闲满 10 秒且要发写请求前才细查连接是否还活着，而为了“写请求不重发”它自己的重试是关掉的——于是请求拿到一条对面已经关掉的连接就直接失败，页面上隔一阵闪一下 `Unreachable`，从后台回来必闪。iPhone 的 `URLSession` 自己会换一条连接，所以那边没有。这里三处一起管，都不会把写请求发两遍：空闲连接只留 4 秒，比 Mac 先放手；隔了更久没发请求（手机睡了、应用被系统冻在后台）时，发请求前先把留着的连接清掉；读请求（`GET`、`HEAD`）在连接上失败时换一条新连接再问一次，超时、握手被拒（指纹不符）、地址根本不通不重问。`kit/api/HTTPTransport.kt`，测试 `PinnedTransportTLSTests`。
- **手机上的 VPN**（2026-11-12，第一次装到真机就撞上）：Android 上的 VPN 应用默认接管所有应用的流量，包括发往 Mac 局域网地址的连接。常年开着 Clash 一类代理的人很多——它把发往 `10.x.x.x` 的连接送去代理节点，节点到不了家里的 Mac：手机和 Mac 明明在同一个 Wi-Fi，配对页却说“无法连接此 Mac”，Mac 这边一个连接都没收到。（iPhone 上这类应用默认不碰局域网，所以那边没有这件事。）Android 允许应用把连接绑到 VPN 底下的那个网络上，只要 VPN 允许绕过，多数都允许。做法（`kit/connection/DirectRoute.kt`、`PinnedSessionTransport`、`platform/AndroidDirectRoute.kt`）：默认网络是 VPN、手机同时连着 Wi-Fi 或以太网、而且要去的是局域网地址（RFC 1918、链路本地、`.local`）时，发请求前先从底下那个网络试一次——连上并完成钉了指纹的握手，不发请求，0.8 秒内；Mac 在那边应答了，这个地址的请求就都走那边（单独一个连接池），60 秒后再确认；没应答就走平常的路，15 秒后再试。**先试而不是认定**：有的 VPN 本身就是去 Mac 所在网络的路（WireGuard 回家、组网），绕过它反而到不了；也可能这个 Wi-Fi 上恰好有别的设备占着同一个地址——握手时指纹对不上，就不当它是 Mac。tailnet 与组网的地址（100.64/10）是 VPN 自己的，不绕。VPN 不允许绕过时这条路走不通，只能在 VPN 应用里把 AgentSwitch 排除或让它放行局域网。
- **网络不上主线程**（2026-11-12，同一次真机上）：Android 禁止在主线程上做网络操作，而关闭一个应答就是网络操作——TLS 连接关闭时要写一笔，没读完的应答体要读到头。Mac 的两个地址（配对码里的局域网地址和 Bonjour 找到的那个）同时应答探测时，慢的那个被取消，它的应答在调用方的线程上被关闭，调用方在主线程，应用当场退出。模拟器发现不了第二个地址，测不出来。现在传输层的收发整个在 `Dispatchers.IO` 上做，没人等的应答也不在发现这件事的线程上关。
- **后台跟随**（2026-11-12）：Android 在应用离开屏幕几秒后就把它冻结，冻结后不再问 Mac，也就什么都不知道、什么通知都发不出——终端要你批准、一轮结束，都收不到。所以**有事在进行时**（有任务在跑，或有终端在工作）起一个前台服务（`platform/FollowService.kt`）：应用不被冻结，不在前台时每 5 秒问一次终端与进行中的任务，通知照常发；服务自己的那条常驻通知写着正在进行什么（一件事时是它的名字、状态和正在做的事，带计时；多件时是“1 Needs You · 2 Busy”加每件一行），点它回到那个终端或任务。这就是 iPhone 实时活动在这边的样子，多出来的是 iPhone 做不到的“离开后还跟着”。规则（`FollowRule`，有测试）：有东西在跑就一直跟；只剩等你处理的，再跟 10 分钟（你可能在 Mac 上答了，工作接着跑）就停——一个问题晾一夜不该让手机醒一夜，关于它的那条通知还在；最后一个终端停了、Mac 还没说这一轮怎么结束的（出错后在看要不要自动重试），再跟最多 30 秒（`TurnEnds`），常驻通知写 `Finishing`；什么都没有就不起服务，也没有常驻通知。离开应用的那一刻再问一次、2.5 秒后又问一次，这样“发完回复马上锁屏”也跟得上（Android 只允许应用离开屏幕后的几秒内启动前台服务）。服务类型是 `connectedDevice`（配对的 Mac，经网络连接；它要求声明几个网络权限之一，用的是安装时自动给的 `CHANGE_NETWORK_STATE`），没有 `dataSync` 那样每天几小时的上限；两次询问之间持一把会自己松开的唤醒锁，否则屏幕一灭计时器就不走了。代价是这期间多耗一点电、通知栏多一条通知；Settings › Alerts & Voice › `Follow in Background` 可以关，关掉后和 iPhone 一样只在应用运行时发通知。没有通知权限时不跟（没处显示，也没处通知）。手机不知道的事跟不了：应用被冻结期间在 Mac 上新开的终端，要等下次打开应用才看得到。
- **提示条**（2026-12-22，lead #4183，同 iPhone 的 `BannerWindow`）：`AppModel.banner` 说的话显示在所有页面和弹层上面、确认框和锁屏下面（`components/BannerStrip.kt`），点掉或看得见 4 秒后消失；Settings 底部原来那一行去掉。没配对时仍由引导页显示。
  - 中途锁屏或退到后台，再看到时重新计时；换 Mac 或配对成功时清掉之前的提示（审计 #4248）
- **`#n` 消息链接**（2026-12-22，lead #4183，同 iPhone 的 `RoomRefs`）：群和话题的消息里单独写的 `#1572` 可以点（代码、已有链接、`[Image #4]`、群里没有的编号不算）。在群里的滚过去，不在手里的先往上读（最多 25 页）；只在话题里的打开那个话题并滚到那条，长话题只读它前后那一段，发了回复就回到最新。没有、已删除、没读到都用提示条说；引用、搜索结果、等你处理走同一条路。
  - 已删除的说 `#n 已删除`，页面不动；点之前发出的旧读取，回来或失败都不动刚点到的那条；长话题里已经读到的较早回复，不会被新的读取挤掉（审计 #4247）
- **Markdown 文件渲染显示**（2026-12-22，lead #4183，同 iPhone 的 `MarkdownFileView`）：Files 的预览和群里的 `.md` 文件默认渲染显示，栏上 `Source` / `Rendered` 切换（窄屏大字时收进 `⋯`）；1 MB 以内才渲染，更大的只显示源文本的前一段；群里的文件已知超过 4 MB 时不取，仍是 `Open Preview`。同一文件夹内的相对 `.md` 链接在预览里打开，出了文件夹的说明原因，网页链接照常打开；图片不画，只显示文字
  - 下载文本文件原来每行切一次线程、报一次进度，600 KB 要 7 秒左右；现在攒够 64 KB 才写一次（`FileRoutes.downloadFile`），模拟器上不到 1 秒。文本还在路上时显示 `Loading`，不再先显示 `Open Preview`
  - 模拟器走过（临时服务、编的文件）：两种外观、320dp 加 200% 字号、613 KB 渲染后滚动、1.5 MB 只显示源文本。没在真机上试
- **群聊的几处小项**（2026-12-22，lead #4183，gap 3.8 到 3.11、3.20，同 iPhone）
  - Rooms 右上角 Import Channel：选一个导出的 zip，在当前这台 Mac 上建成新群并打开（`rooms/RoomImport.kt`）。一次一个；中途换 Mac 就不发、不提；发出后没收到回答写「可能已经导入」，不说失败。归档先在 IO 线程抄进缓存的 `room-imports`，边抄边数，超过 1 GiB（服务的上限）就拒绝，再从文件流式上传，不整份进内存。选文件时 App 被系统关掉过，就不知道是给哪台 Mac 选的，不发，请用户再选。像素外观字号大时 Import 和 New 收进 `⋯`
  - 换 Mac（2026-12-22，lead #4416；`Nav.anotherMac`）：前一台的页面和面板立即拿掉，不滑出，免得滑出时拿前一台的路径去问新的那台（审计 #4455）。只有 Files 留着，它上面就能换 Mac，换后重新开始；配对页也留着，由它自己收。发请求时先取定当前的 Mac，回答晚到、已经换了 Mac 的，不写进新的那台，也不提示。配对链接在页面开着时也能换 Mac，不只是各标签顶上的菜单
  - 图片翻页（gap 3.7，用户 #4196；`rooms/RoomPictureViewer.kt`，kit `RoomPictureSet.kt`，规则同 iPhone）：点群里或话题里的图片，全屏黑底打开，左右滑翻这一页上的所有图片，正文里写到的也算，同一张只算一次。上面写第几张、谁发的、几点，点一下图片收起。双指或双击放大，放大时拖动只移动图片，缩回原大小才能再翻页。先显示小图，原图到了换上；打不开的写明原因。右上角 Share 分享当前这张。和 iPhone 不同：不从缩略图放大出来，是从下面升起
  - 1.5.30 实测的三处（2026-12-22，lead #4514）：消息还没交给成员、又打不进它的终端时，点 `0/1 已读` 看到的是原因（`@x 未读 · 打不进去：输入框里有字`），不再只写 `Sent`；成员列表、名片、@ 候选也写，标记是琥珀色，用词和规则同 Mac（服务的 `sayBlocked`，`RoomSeat.blockedSays`；`正在尝试投递` 不算要用户处理）。新的一页或弹出页盖上来之前先收键盘（`Nav.covering`），草稿留着，自己有输入框的页照样拿到键盘。底部标签的字跟着系统字号放大到放得下为止，五个一样大，不再截断（`TabWords`）
  - 从 Mac 取来的文件每次下载单独一个目录（审计 #4518，`files/Downloads.kt`；群文件页、看图页、Files 预览都用它）：分享给别的 App 的那份不会再被同一路径的下一次下载换掉，换了 Mac 也一样。页面关了就删，分享出去的留着（`PhoneStorage.lend`），以后再下载或重开 App 时清。时间线的缩略图换 Mac 就清，换之前发出的读回来得晚也不再存（`RoomPictures.era`）
  - 换 Mac 时停掉的上传说一声：`N 个没传完的文件已停止上传`（lead #4523，两端同一句）；已经失败、说过原因的不算（`FilesStore.reset` 返回个数）
  - New Terminal 和群里开新会话的文件夹下面有 `Trust This Folder`（用户 #4186，lead #4523；kit `SessionTrust.kt`，`terminals/FolderTrust.kt`），规则和文字同 Mac 的 `NewSessionTrust`：默认勾着；取消后开会话带 `trust: false`，由 agent 自己问。停止输入 250 ms 后问 `GET /settings/trusted-folders/check`；已信任过的勾着变灰，不能整个信任的不勾变灰，服务不让手机查或没回的勾着变灰并写 `Update the service on this Mac to change this.`。取消了勾又换到还没查到的文件夹时不能开始。这条 GET 要等服务对配对设备开放，之前的服务都按最后一种
  - Clear Messages 和多选消息（用户 #4555、#4561，lead #4573；kit `RoomClear.kt`，`rooms/RoomDeeds.kt`）：群的 ⋯ 菜单里 `Clear Messages…` 红字，先确认，框里有 `Export First…`。清到哪条只看服务给的 `cleared.seq`（群列表和群里都有），不看编号变小：编号不大于它的消息、话题页、搜索结果、看图、关注的话题、问你的话、正在回复或正在选的都收掉，清空前发出、之后才到的旧回答不再放回来；正在写的留着，还没发出的话题回复随话题一起没，会说一声。消息长按菜单里 `Select`，可选多条（最多 200），底下三个按钮和删一条时的一样，确认框写明会退回哪些成员。清空、删除、退回都由 `RoomDeeds` 发一次，不随群页关掉：进行中不能再按，也不能清空；结果单独一行，点 ✕ 才消失；没收到确认时照实说，不自己再发。只选一条时走原来的接口，旧服务也能用；多条和清空遇到旧服务，说先更新那台 Mac 的服务。清空的回包或群列表一说被清空，开着的群页、话题页马上收，问要不要清空的框也关掉。回复的那条已清空、服务回 409 时，那句话停在 Not Sent，显示服务的原话，不自己再发，引用当时就去掉（只认点名这条引用的拒绝，别的 409 不动）：`Retry` 不带引用再发，`Edit` 把字放回输入框（只给被拒绝、没带附件的）（lead #4590、#4598）。磁盘上的也删（lead #4616，审计 #4615）：`ResponseCache` 在这台 Mac 的缓存夹里用 `cleared.json` 记每个群清到的最大编号，只增不减；一清空就删掉这个群的缓存，群列表和桌面小组件里去掉它的最后一句，读写都按它挡，晚到的旧回答写不回去；引用已清空消息的通知从通知栏收走（通知记着来自哪台 Mac，别台同号群的不动），内存里的缩略图也清掉，清空前要的图晚到也不留；确认框记着打开时清到哪、选了哪些，点的那一刻和最新的对不上就不发，开框时按钮上画的和此刻选中的不一样也不问（审计 #4633、#4647）；清空的请求带 `after`（打开框时清到哪，没清过是 0），路上别处先清了，服务回 409 带现在的 `cleared`，按它收掉旧消息，不再发（lead #4640）。关注的话题（`GET /rooms/topics`）和搜索结果不写磁盘，以前的版本写过的话题文件在读群列表或清空时删掉；群列表还没读到就先知道清空的，小组件换成磁盘上去掉旧话的列表，没有就清空（审计 #4632）
  - 只看某人、全选、选到这里（用户 #4742，lead #4744；kit `RoomClear.kt` 的 `roomNumbers`、`RoomPicks.reach`，`rooms/RoomOnly.kt`）：成员卡片和消息长按菜单里 `只看 TA 的消息`（自己的是 `只看我的消息`），群页原地换成这个人说的话，话题里说的也在内并标出是哪个话题，往前一页页翻；顶上一条写着在看谁，`退出` 回到群里原来的位置，换视图时已选的清掉。`全选` 按 `messages/numbers` 取的编号选，没加载的也算，之后新来的不带上；超过 5000 条只选最新的 5000 条，确认框写明更早的几条没有选上、这次不会删；之后选择有任何变化，或编号回来时有被滤掉的，就只写实际选中的条数（lead #4811、#4830）。选了一条后滑到看不见它，屏幕边上出现 `选到这里`，从最先选的到这一条都选上，两头都在手机上、也没越过已经连续读到的那条（`RoomReads.reached`：自己刚发的会先显示，前面可能还有别人的没读到）就直接选，否则用编号补，旧服务提示等刷新完再试。看某人时记住那位的 `member`（席位自己的编号，改名不变、重新加入换新），取消息和编号都带上（lead #4772）；没有它就不按成员取编号（lead #4786）：从缓存打开的群，要等这次从 Mac 读到群详情（`RoomPageModel.heard`）才读那位的消息，之前显示 `正在读取`，没读到或等了 5 秒给 `Retry`，不给多选（lead #4804）；读到了仍没有 `member` 就是旧服务，只在已加载的里面选。回 409 就退出视图并说明。房间详情里任何名字换了人、改了名或重新加入（lead #4778、#4780；`RoomDetail.sameNames`，旧服务按加入时间和终端核对）：先换本轮标记（`RoomPageModel.round`，旧的行、菜单、成员卡、确认框的点击从此不执行；要发请求的在协程里、发之前和回包后各核一次，`inTurn`，lead #4796），再退出视图、清掉选择和确认框，丢掉读过的消息和还在路上的回包，不带 `after` 和版本整页重读一次，话题页也重读；这在决定消息怎么用之前做，一次回来 1000 条要整页重来的也一样，里面带的清空也先收下（lead #4830），后面的重读失败也已经退出（lead #4809）；离开了但名字没给别人的照样能看能选。选中的某条被删，任何一次读到（群、只看、话题）都当场从选择里去掉，在途的取编号作废，一条不剩就退出多选（lead #4794），已知被删的和已清空的也选不进来（lead #4811、#4830）；「选到这里」从起点往另一头依次加，从剩下的第一条算起（lead #4802）。编号回来时选择、视图、Mac 变了或群被清空就不用。超过 200 条撤回按钮灰掉，写明只能删除。旧服务没有编号接口（404）：不显示 `全选`，跨没加载的也不给 `选到这里`，一次最多 200 条
  - 只看某人时不显示已删除的（用户 #4907，lead #4915）：取消息带 `live=1`；旧服务照样给回已删的，手机自己滤掉，是否到头和下一页的 `before` 按滤掉之前的算（`RoomOnly.oldest`），一整页都是已删的就接着往前取。开着时哪一次读到被删都当场拿掉，也从选中的里去掉；新服务的回包里不提已删的，这页够得着却没有的就算被删（没有 `member` 时不这样推，改过名的旧服务也查不到）。更早几页里在别处删掉的，页面开着时每 30 秒按编号核对一次（`messages/numbers?from=&member=`，`RoomOnly.check`，lead #4940）：编号没给全时只核对给到的那一段，没答就不动，没有 `member` 的旧服务不核对。群里主聊天不变
  - 退代码（`Rewind Files…`，lead #4820）：预览时记下那位的 `member` 和返回的 `rewound`（哪一次退回的），确认时放在地址里原样带回（`RoomPageModel.filesBack`、`putFilesBack`）；名字换了人或又退回过一次，Mac 回 409，文件不动，收起这页并显示它的原因。返回里没有 `rewound` 是旧服务，不带。成员卡上的操作都先要有这次从 Mac 读到的群详情（`heard`）：还是缓存时先读一次、核对来源，没读到就不发（review #4851）；预览的 409 晚于收卡回来，也用横幅说明。开着页时服务升级了（返回带 `rewound`，请求却没带 `member`）：这次预览不显示，按重读到的详情带上 `member` 再取一次（review #4853）；旧服务时打开的预览，点 Restore 先整份重读详情：换了人、读不到、或刚升级（有了 `member`）都不发并说明；一直是旧服务的，再核对预览时记下的进群时间、终端和 `rewound.at`（`RewindPreview.still`），都没变才发，变了就请重新预览（lead #4860，review #4868）。这一行等待时写 `正在读取`，没读到写 `没读到，点这里重试`
  - 按 Mac 的证书指纹各记各的：Topics 页卡片上没发的回复（`rooms/TopicReplyDrafts.kt`，只在内存里），New Terminal 的文件夹（lead #4448；`terminals/TerminalFolders.kt`，设置键 `terminal.folder.<指纹>`）。没记过文件夹的 Mac 不拿别台的来填，只用它自己最近用过的；旧的 `terminal.folder` 搬给更新后第一次打开时的当前 Mac，搬完删掉。移除 Mac 时两样都删
  - 群列表每行显示 ⚠ 等你处理的件数；Mentions 不再列会话之间自己聊的；群的 `⋯` 里写 `Notes ·`（有笔记）和 `Board · n`；名片上有 Reset Avatar，两种外观一起恢复，先问。群页里改群、改成员的操作都先核对还是打开时那台 Mac（`RoomPageModel.run`）
  - 顺手修的：列表里未读数和 Paused 原来停在行中间，现在靠右；菜单或确认框开着时按系统返回，原来连下面那一页也退了，现在只关框（`PixelBoxHost`）
- **Clash 多订阅**（2026-12-22，lead #4183，同 iPhone 的 `ClashScreen.swift`，规则见 clash-v0 §10；`settings/ClashSubscriptions.kt`、`ClashModel.kt`）：Clash 页列出每份订阅和节点数，可加链接、文件或 Clash Verge 里的；每份一页，能改名、改自动更新间隔、立即更新、删除（先问）。All Nodes 是全部节点，按名字搜、按订阅筛、Test All 测速，点一下把单个节点关掉或打开。两份以上时 Only My Rules 锁定为开。旧 Mac 仍是原来的单订阅表单
  - 改动排队：上一个有了回答才发下一个，轮到时才按最新的设置改那一项；改之前就开始的轮询不会盖掉改动，较早按下的成功也不会清掉后来的失败
  - 大字号时节点名占满一行、延迟放到下面，方框跟着字放大
  - 测试用的服务要用沙箱挡住本机 Clash 的 socket（`e2e-service.sh` 的 `NO_CLASH`）：它按用户 id 找，换 HOME 挡不住
  - 模拟器走过（临时服务、编的订阅，304 个节点）：加链接、更新、链接失效、改名、改间隔、搜索、筛选、关开节点、逐个删到一份；两种外观，320dp 加 200% 字号。测速和真的加载进 Clash 没试（测试服务碰不到 Clash），也没在真机上试
- **Settings › Storage**（2026-12-22，lead #4183，同 iPhone 的 `StorageScreen.swift`；`settings/StorageScreen.kt`、`StorageHolder.kt`，kit `StorageRoutes.kt`、`PhoneStorage.kt`）：各群共享文件夹占用（点进去按图片 / 30 天前 / 逐个选了删）、Mac 缓存和无主文件（逐项或整组清）、本机缓存。都先问再清，清完写释放多少、哪些没清掉和原因；只发给这些数字所属的那台 Mac，换 Mac 就丢掉。离开页面清理照常进行。请求发出后没等到回答，写「可能已经做完」并重读，不说没清。本机：正在下载、打开着的文件不清；交给别的 App 的文件留 10 分钟（安卓不会告诉我们对方何时读完）；等待上传的不动。旧 Mac 写一行请更新
- **成员名片 This Turn**（2026-12-22，lead #4183，同 iPhone 的 `RoomTurn.swift`；`rooms/SeatTurn.kt`，kit `RoomTurn.kt`）：名片上写最后被问了什么、最后一步或回答、现在在做什么（压缩、等重试也写），每 2 秒重读；等你确认权限或回答的单独一行。点开是它的终端页，盖在名片上，返回回到名片
  - 一轮出错结束时有 `Retry`：走服务的 `POST /terminals/:id/retry`，带界面看到的会话和失败时间，由服务在写之前当场核对，不再自己往 `/input` 写（审计 #4301、#4309，lead #4311）。409 显示服务说的原因；504、5xx、断线写「可能已经重试，请先打开终端查看」，不自动再发；404 带 `gone` 是终端没了，不带就提示更新 Mac。路上只发一次，有结果后可以再按，同一次失败由服务挡重复。名片认打开群时的那台 Mac，换了 Mac 之后旧群页上新开的名片也不读不发（审计 #4310）
  - 盖在上面的页按系统返回，原来会被下面那页接走（名片悄悄退回成员列表）；页内的返回现在只在自己是最上面一页时才管（`PageBackHandler`），Files 和看板同样改了
  - 模拟器走过（临时服务、假 agent、编的记录）：批准权限、出错后 Retry、agent 卡住、服务没回音；两种外观，320dp 加 200% 字号。没在真机上试，换 Mac 只有单元测试
- **演示屏幕**：同 iPhone 的 `-uiDemo YES -uiDemoScreen <名字>`，这里是 `adb shell am start -n com.agentswitch.android/.MainActivity --ez uiDemo true --es uiDemoScreen <名字>`（只在调试版），名字相同；`--es appearance classic` 看经典外观；`--es uiDemoScreen design` 是全部公共零件一页。
- **拿一个随手可丢的服务来试**：`packages/android-app/scripts/e2e-service.sh` 用 Mac 应用里打包的运行时起一个服务——临时目录、非默认端口、**自己的 HOME**——打印配对链接。`FAKE_AGENT=1` 时 `claude` 是 daemon 测试里的替身，可以开终端、要权限，不调用任何模型。HOME 必须是临时的：服务启动时会往 HOME 下各 agent 自己的配置里写东西（比如 Codex 的 hook 信任哈希），也会把 HOME 里的文件开放给配对的手机；第一次沿用 iPhone 端到端脚本的做法用了真实的 HOME，用户的 `~/.codex/config.toml` 就被写了一次（装着的那个服务下次开 Codex 终端时会改回去）。`../ios-app/scripts/e2e-live.sh` 仍是原来的做法，没有动。
- **装到手机上**：装 `release` 这一种（`./gradlew :app:assembleRelease`）：不可调试，所以界面比调试版顺；没有开代码压缩。**签名**（2026-11-12）：构建机器上有发布密钥时用它——`packages/android-app/keystore.properties`（不入库）里写密钥库的位置、口令与别名，或者同样四项从环境变量给（`AGENTSWITCH_ANDROID_KEYSTORE` 等，给发布任务用）；都没有时退回构建机器自己的调试密钥，谁都还能构建。密钥本身放在仓库之外，丢了就再也发不出能覆盖安装的更新。签名不同的包不能互相覆盖：换密钥、换机器构建的包，装之前要先卸载，配对随之失效。开启“USB 调试”后 `adb install`，或者把 APK 拷到手机上点开（三星手机要先关掉“自动拦截”才能装商店以外的应用）。演示屏幕与自检页只在调试版里。换一台机器构建的包签名不同，装之前要先卸载，配对随之失效。步骤在 `packages/android-app/README.md`。
- **做到哪了**（2026-11-12）：五个标签页都在；`kit` 整个移植完（测试 400 个）；在 Android 16 模拟器上用 `release` 包对着上面那个服务走过：配对、终端列表、新建终端、回复、权限卡片、通知与点通知回到终端、Dispatch 发任务、Files 浏览与预览、Browser 列表、Settings；后台跟随：发完回复立刻离开应用，服务启动、常驻通知出现，38 秒后应用没有被冻结，这一轮在 Mac 上结束时 `Done` 通知送到、服务自己结束。**真机**：三星 S26 Ultra（Android 17、One UI 9），手机上开着 Clash（FlClash）的 VPN——扫码、配对、终端列表与 Settings 的 `Connected · LAN` 都通了，上面两条就是在它上面找到并修掉的。真机上还没看过的：后台跟随会不会被三星的省电策略停掉、指纹解锁、其余各页。
- **跟上 Mac 的聊天室**（2026-11-26，用户 #625：iPhone 和 Android 的应用 ui 别忘了优化）：频道列表分成 `Mentions`（等你处理的事一条一行，加上有人 @ 你而别无他事的频道；原来标题栏的「等你处理」入口去掉）、`Dispatch`、`Topics` 三组，各自可折叠，折叠与否记在手机上；经典外观里消息是圆角块，你自己的在强调色的淡底上；没选头像的成员是同色字母在同色淡底上（Mac 的 B 款）；你点自己的头像可以换头像（`PUT /rooms/:id/seats/you/avatar`，每个房间都是这一个），没选时仍是 `YOU`；成员用 `/btw` 回的话名字旁有 `Aside`；会话之间往返的提示（房间顶上那条、列表里的 `n Rounds`）删掉了；New Room 与 Add Sessions 里可以 `New Session`——和新建终端同一页选 agent、配置、模型、思考强度、文件夹，建房间（或加人）时启动、跳过权限确认、拉进房间；房间的输入框收键盘给的图片（剪贴板、截屏建议），和终端的回复框一样成为消息的附件。**没验证**：这些都没在模拟器或真机上看过（这台 Mac 上没有 Android 10 以上的模拟器），只过了编译和单元测试。
- **跟上 Mac 的终端**（同日）：简略视图的头上、新建终端的格子里是各家 CLI 自己启动画面上的图标（Mac 的 `AgentLogoArt`，数据逐格照搬到 `kit/design/AgentLogoArt.kt`；经典外观在圆角浅底上，像素外观在方框里，格子里只有图）；回复框下面那行有了用量：只有上下文时照旧在右端（`Context 28%`），有 5h / 7d 时整行另起一行 `Context 28% · 5h 12% · 7d 84%`，到 80% 的那项琥珀色（`TerminalInfo.meter`、流里的 `meter`、记录里 Codex 的 `limits`，`RecordDisplay.usageLine`）。手机没有悬停，Mac 上停在上面看到的 token 数和重置时间这里不显示。Antigravity 本来就有（新建、查看、恢复、删除、标记）。**没验证**：同上，没在设备上看过。
- **慢网络：缓存、加载、重连**（2026-11-29，用户 #801、#804）：和 iPhone（§5「慢网络」，7bc5ee6c、1fd4c0f5）同一套规则，`kit` 逐个移植——`connection/LinkHealth.kt`、`storage/ResponseCache.kt`（含 `ReadCoalescer`），测试 `LinkHealthTests`、`SlowNetworkTests`、`ConnectionManagerTests`。
  - **改之前**（Android 原来的样子）：请求一律等 15 s；探测地址 4 s，Tailscale 也一样；**任何一次网络失败都立刻丢掉这个地址重新选**，慢网下一次超时就掉成 Reconnecting/Unreachable；断了 2 s 起翻倍重试，最多 30 s；切网络、回前台立刻重选；终端的流断了按序号从断点续上；每次打开都从空白开始等第一次读取；同一个读请求同时要两次就真发两次。
  - **现在**：超时 = 8 个往返（往返取平滑值，新值占 0.3），不少于原来的，最多 60 s；同一地址连续 3 次没回应、或连续失败满 45 s 才换地址，答上一次就清零；有过一次失败或往返超过 1.2 s 时连接行写 `Slow · Tailnet`（琥珀色，列表顶上和 Settings 里都显示），不写 Unreachable；探测局域网 4 s、Tailscale 10 s；回前台检查地址时问两次；重试从 1 s 起翻倍、最多 30 s。
  - **缓存**：页面的第一次读取（终端列表、会话列表、频道列表、一个房间和它最近的消息、一个会话最近一页记录）按 Mac 存在应用的 cache 目录（`responses/<证书指纹前 16 位>/`），原样存 Mac 发来的内容；打开时先显示这份，连接行后面写 `Saved 12:03`（不是今天的写 `11/27 12:03`），新的读到就换掉；断网也能看。往上翻到的更早几页、搜索结果不存。移除 Mac 时清掉；系统清 cache 只是下次打开要等第一次读取。
  - **加载**：同一个读请求在路上时再要一次，就等那一个的回答（`ReadCoalescer`）。带版本号的读取（频道列表、房间）也按路的快慢等。写请求只发一次、不自动重试。
  - **没验证**：没在真的慢网（Tailscale 中转）上走过。
- **连接与重连，第一批**（2026-12-16，用户 #2488；connection-2476/plan.md 第 1 到 3 条，和 iPhone 对齐的词与规则在 room-files `connection-2476/batch1-words.md`）：
  - 连接行：还在自己处理的只剩三种：`Waiting for Network`（手机自己没网；`AndroidPathMonitor` 一个网络都没有时也报一次“没网”）、`Connecting`（原来的 Connecting、Reconnecting、`Unreachable · Try N` 合成一种，不报次数）、`Updating`（刚选定地址、或回前台确认过，还没有普通请求拿到回答）。三种都从离开正常那一刻起满 1 秒才出，中间换成另一种不重新计时，恢复立刻收（`ConnectionLine`）。`Mac Not Found`（带 Retry）、`Unpaired`、`Certificate Changed` 照旧立刻出。`Slow` 不再上连接行，Settings › Mac 顶上照旧写。列表页在顶上，房间页、终端页在标题下面
  - 重试（`RetrySchedule`）：出事那一刻立刻试，之后失败 1 次等 1 秒、2 次 1 秒、3 次 2 秒、4 次 4 秒、5 次起每次 8 秒，各乘 0.8 到 1.2 的随机数。没网不试，请求立刻失败；网一回来计数清零、立刻试。回前台清零。离开屏幕后不排定时重试（开着 Follow in Background 时，后台轮询的请求自己会去找）
  - 网络变化：有地址时不先清掉，等 0.5 秒后安静地选一次，选出别的才换；一个都没选出，就对旧地址问两次 `/healthz`，通就留着，不通才变成 Connecting
  - 没网（审计 #2531、#2532、#2536 后补齐）：请求立刻失败，有地址也不用，但留着；这期间的失败不算这个地址的。正在跑的选址作废，等 settle 的那次也取消，`verify`、`reselect` 都不发探测。网回来先接着用旧地址，连接行写 Updating，直到有请求答上；同时安静地选一次。监视器起来时先同步问一次系统有没有网（`PathMonitoring.current()`，安卓读 `activeNetwork`），所以 App 起来后的第一次选址不会在没网时发出去
  - 换网时正在跑的选址作废，新网络自己从头选；作废的那次后来的结果按代次丢掉，不会清掉新的、也不会盖掉新地址。地址因连续失败被放弃后，前台有网时立刻自己选一次，再按上面的间隔试
  - 在后台时换网、网回来都不主动探，只有后台的业务读取自己去找；`stop()` 之后旧的 `verify`、`reselect` 不再发探测，`endpoint()` 也不再给地址
  - 地址按“这一次网络、这一次选定”借出（审计 #2563）：网络变了、重新选定或回前台确认过之后，之前发出的请求再报成功不结束 Updating，报失败也不算这个地址的。回前台的 `/healthz` 检查每次问之前和之后都看网络变没变、App 有没有离开屏幕、有没有开始下一次检查（#2587），有一样就不再发、结果也不写；它之后的刷新也只在还在前台、且是最后一次回前台时做。读请求的合并只在同一次借出的地址里（#2558）
  - `Waiting for Network` 前面是不转的灰色斜杠 Wi‑Fi 图标（这时并没有在试，lead #2527，和 iPhone 的 `wifi.slash` 对齐）；`Connecting`、`Updating` 照旧转圈
  - 测试 `ReconnectTests`（24 个）；把每条规则改回旧样子，对应的测试都会失败（断网时取消 settle 的那一步除外：它到点时 `reselect` 入口也挡无网，两道是重复保护）。演示屏幕可以加 `--es uiDemoLink nonetwork|connecting|updating|lost`
  - **没验证**：没在真机上切过网络、开关过飞行模式
- **连接与重连，第二批：发消息不怕断**（2026-12-16，用户 #2488；connection-2476/plan.md 第 4 条；和 iPhone 商定的规则在 room-files `connection-2476/batch2-send.md`、`batch2-ios.md`；服务端 6cbd4bdc 的 `Idempotency-Key`，chatroom-v0「重发不重复」）：
  - 群页、话题页按发送：输入框立刻清空，消息立刻出现在页底，是自己的样子，脚上 `Sending…`（转圈）或琥珀色的 `Not Sent · Tap to Retry`（Mac 回了错误时下面一行红字写原因）。点 Not Sent 弹 Retry / Copy / Delete，长按 Sending… 也能 Delete（只从手机上去掉；它要是其实已经到了 Mac，刷新回来照常显示）。Mac 收下后，这一行原地换成 Mac 返回的那条（按 `cid` 对上；刷新回来带同一个 `cid` 的也算，只认自己发的，成员的同号消息不算，审计 #2688）。刷新认出来的立刻出队，哪怕它那次发送还在路上：那次发送当场停掉，不变 Not Sent、不再重发，队里下一条马上发，不等它的回包（#2688、#2733）。出队前先把刷新读到的那条当作 Mac 的回答交给页面：话题里勾了“同时发送到群”的回复，群页先读到时话题页也马上显示这条，不会只剩话题头等到话题自己读成功（断网时一直看不到），反过来话题先读到时群页也一样（审计 #2984，iPhone 同款）。话题页那次读要是在它被认出之前就发出去了，回来时没有这条，也不拿读回的整个盖掉：这之后认出的自己的消息按序号并进去，第一次读也一样（审计 #3037、#3039）；之后才发出去的读说了算，改了、删了都照它。话题的读和群详情一样每次是自己的请求，重试也是，不和路上同样的读合并：同一话题开在两处时，后一处认出之后才读，合到前一处更早发出的读上，回来就没有这条（审计 #3051，`topicMessages` 带 `alone`）。Delete 也一样：这一条正在传的图片或文字当场停掉，剩下的都不再发，下一条马上发（#2687、#2733；它要是其实已经到了 Mac，刷新回来照常显示）。只停被删、被认出的那一条，别的在路上的不动，也只叫醒正等着它的那一队：别的群、同群里别的在等网的不会因此多试一次，只有连接回来才叫醒所有的（#2772）；不管怎么出队，手机上留着的图片都放掉。话题列表卡片上的快捷回复照旧
  - 每条一个编号（32 位十六进制，随机），放在 `Idempotency-Key` 头里，重发、自动补发都用同一个。图片照旧先一张张传进共享文件夹，传好的记住路径，重发不再传
  - 一个群一条队（群页和话题页一起排），按先后发；Sending… 的挡住后面的，Not Sent 的不挡；Retry 排到队尾
  - 失败怎么算：请求没离开手机（没网、没地址、还在选，或者底层是拒绝连接、找不到主机、无路由、TLS 握手失败，`APIError.Transport.unsent`）→ Mac 一定没收到，任何 Mac 都保持 Sending…；可能已经到了 Mac（超时、半路断）→ 这台 Mac 上一次发送的回答带了 `cid`（会去重）就保持 Sending… 自动重发，否则 Not Sent；Mac 回了错误（4xx、5xx，图片 413 写“图片超过 25 MB，没有发送。”）→ Not Sent 带原因
  - “可能已经到了”记在这一条上（`RoomOutgoing.mayBeThere`），直到 Mac 收下、刷新认出它或用户点 Retry：中间哪次重试没离开手机也不抹掉。每次发之前都再看一遍：它可能已经到了，而这台 Mac 现在不算“会去重”（等的时候别的群的回答没带 `cid`），就变 Not Sent、不自动再发，队里后面的接着发，只有点 Retry 才再发（lead #2982，照 iPhone 的审计 #2980：原来只在失败那一刻判断，醒来后照样重发，Mac 上可能多一条）。从没离开过手机的照旧自动发
  - 什么时候补发：连接回来（没地址变有地址、换了地址，或前台断网后网回来而地址一直留着，比如回到同一个 Wi-Fi，审计 #2689；`OutboxWakes`）立刻按顺序发；连着却还失败，照第一批的节奏 1、1、2、4、8 秒；没地址时只等连接回来，不排定时。离开屏幕后不排定时重发，退到后台之前排好的也作废，哪怕很快回到前台（照 iPhone 的审计 #2981：原来只看到点时在不在后台，快速退出又回来会抢在前台的地址确认之前重发）；已经发出的那次让它发完；回前台确认过地址后接着发
  - “会去重”只看发送的回答，每次都更新（Mac 降级也跟得上），换 Mac 清掉，换 Mac 前发出、换后才回来的回答不算数，也不再从新队里取（#2690）；待发的只在内存里，App 被杀掉就没了
  - 代码：`kit/api/RoomOutbox.kt`（`RoomOutbox`、`RoomOutgoing`），`RoomsStore.outbox`，`PendingRow`。测试 `RoomOutboxTests`（30 个，同 Wi-Fi 回来那个用真的 `ConnectionManager`），`RoomSendTest`（2 个，真的 `RoomsStore` 接假 Mac），`DirectRouteTransportTests.aFailureSaysWhetherTheRequestLeftThePhone` 用本机真的拒绝连接和超时各试一次；把每条规则改回去，对应的测试都会失败（#2982 这次：发之前不再看“可能已经到了”、只按最近一次失败记、退后台前定的时还算数、刷新认出时不交那条消息、Retry 不清“可能已经到了”）。演示屏幕 `--es uiDemoScreen roomsending`
  - 读的先后（审计 #2590、#2593、#2622 到 #2624）：同一样东西的读按真正发出的请求排先后，合并进来的读拿它那一份的结果；晚到的旧回答不盖新的，也不写缓存。`304` 只给问的是同一版本的读，别的读拿这个版本的完整回答，没有就重发一次；`304` 回来时期间已经收过别的版本，就不带 `If-None-Match` 再读一次完整的（#2655）。重发时重新借当前的地址、重建请求，没网或已停止就不发（#2651）；重发到次数仍被更新的抢先，已知是旧的就不交出去：手里有副本的按 `304` 交，页面保留现状（#2652）；第一次读、手里什么都没有的报一次网络错，下次轮询再读，不假装“没变”（#2716）。最后一次在路上丢了（网络错）也一样：有副本的不变、不报错，第一次读报错；没网了照报（#2741）。这些记录只在还有同一样东西的读在路上时留着。键是请求里已编码的路径和查询（`SlowNetworkTests`）
  - 群页只拿新的（第 5 条，room-files `connection-2476/batch2-item5.md`，lead #2711、iPhone #2718 同意）：手里有读回来的消息时，轮询带 `after=读回来的最大序号`（`GET /rooms/:id?main=1&after=N`），新消息并进已有的，房间、成员、回执、已读、stage 用回来的整份替换。下面几种不带 `after` 整份读最近 200 条，按序号盖掉已有的，删掉、撤回、退回的老消息这时才看得到：第一次读、读失败后的第一次（连接回来）、页面回到前台或换了地址、离上次整份读满 30 秒、自己在群里做了操作之后。`after` 从读回来的消息算（上次留下的缓存也算读过的），不从自己发出后页面直接插进去的那条算，否则会跳过别人在它之前发的。带 `after` 回来的每一条都进时间线、都拿去对待发的，房间里只留最近 200 条（审计 #2754）。带 `after` 回来正好 1000 条（Mac 按序号从小到大最多给 1000 条），后面可能还有：先拿这 1000 条对待发的，再丢掉本地的，马上整份读（#2777）。整份读回满 200 条而且全在本地最大号之后，中间不知道缺多少，也丢掉本地的从它开始，往上翻再读；从头来之前发出的往上翻，回来不再接上（#2759）。两种读的 ETag 分开记，带 `after` 的只给同一个 `after` 用；一种读回 `304`，说明房间还是这种读上次回来的样子，期间另一种读改过房名、成员、回执的，按这份恢复（#2756）；带 `after` 的不进缓存（`ResponseCache.keeps`），下次冷启动看到的还是整份。回答和失败都按发出的先后采用，整份和带 `after` 的共用一个号，晚到的丢掉：晚到的成功不清错误、不标已读，晚到的失败（404、5xx、网络错）不改页面（#2755、#2760）。每次读群详情都是自己的请求，不和路上同样的读合并：同一地址、同一 ETag 的老读晚回来是老样子，合并了就顶着新的号被采用（#2776，`room()` 带 `alone`）。话题页不变。代码 `kit/api/RoomReads.kt`，`RoomPageModel.refresh`；测试 `RoomReadsTests`（9 个）、`RoomPageReadTest`（真的 `RoomPageModel` 接假 Mac）
  - **没验证**：没在真机上断网发过
- **锁**（2026-12-16，lead #2945、#2970；和 iPhone 的 #2858、#2859 同一回事）：指纹、面容或系统密码的锁屏是盖在最上层的单独窗口（`LockWindow`，一个全屏、不变暗、没有动画的 Compose `Dialog`，比应用自己的对话框和菜单都高），底下的界面原样留着：推进去的终端、群、话题，Files 里进到的目录和开着的 New Folder 框，Browser 新标签页里打了一半的地址，Notes 没存的字，草稿，开着的菜单都在，只是不画（`drawWithContent`）、读屏选不到（`clearAndSetSemantics`），键盘收起，打字进不去；在锁屏上按返回回桌面；解锁后回到原处。原来锁着时整个界面换成锁屏，解锁后重建：群和话题的草稿、Notes、Files 的目录和框、Browser 的地址、菜单都丢了（终端的草稿和推进去的页存在模型里，才没丢），而且最近任务里的缩略图是终端页和草稿的原样。
  - 什么时候锁：应用离开屏幕（`ON_STOP`）就上锁；回到前台（`ON_RESUME`）自己弹一次系统验证，取消了就留在锁屏上，点按钮再问；系统的验证窗口开着时（输 PIN 也算离开屏幕）不会再弹第二个，在设置里关锁要验证时离开也不会把应用锁上，只有验证没通过又离开过才锁（`AppLock` 的 `out`、`behind`）。最近任务的缩略图：Android 13 起 `setRecentsScreenshotEnabled(false)`，更早的用 `FLAG_SECURE`（和 Passwords 页共用 `SecureWindow` 的计数）。
  - 锁着时，只在用户看得见时才做的事都等解锁（照 iPhone 的审计 #2969、#2978、#3007、#3008）：底下的页面拿到的生命周期最多到 CREATED（`LockedLifecycle`、`UnderTheLock`），所以群页和话题页的已读、@ 高亮的淡出、终端和 Browser 的流与尺寸都停着，解锁后接上；全应用的轮询（终端列表、Browser 列表、群和提及）照常跑（`WhileAppStarted` 跟着应用自己的生命周期）。通知看“在前台而且没锁”（`AppModel.looking`），所以锁着时正开着的群、终端也照常通知。终端停下时取消还在路上的尺寸认领，认领的回答回来先看还在不在前台；锁着时键盘收起不报尺寸；锁着时从链接打开的终端解锁后才开始。群页上自己做的事（群设置、戳一下、删消息这些）回来时已经锁了：照样把群读回来，但不标已读（标已读前看页面这时看不看得见，`RoomPageModel.seen`），解锁后群页自己读的那次补标，哪怕群没变（审计 #3028）。跳到的消息（引用、搜索、从通知打开）解锁后才亮，亮满 1.8 秒看得见的时间才灭，中间锁了就重新计；原来一跳完就把目标清掉，自己的效果跟着被取消，亮了可能不灭（#3030）。
  - 测试 `AppLockTest`（7 个）、`LockedLifecycleTest`（4 个）。模拟器真点（临时服务、编的群和成员，Android 15）：上面留着的每一样锁前锁后都在；缩略图是灰的（开着框时也是）；深色、锁着时旋转都看过；锁着时成员在开着的群里 @ 我，15 秒没有已读，通知照来，解锁马上 `read`；话题一样；终端离开后尺寸交还给 Mac，锁着时没有认领，解锁那一刻认领；锁着时从链接打开的终端解锁后才认领。**没验证**：Android 13 以下 `FLAG_SECURE` 那条路、真机的指纹。
- **话题里发图**（2026-12-16，用户 #3113、lead #3115，和 iPhone 一样）：话题回复框和群页的输入框一样，左边有 `+`（拍照、照片、文件、Mac 上的文件、粘贴图片）；选好的排在框上方，各带 `×`，框里每个是一个 `[Image #1]` / `[File …]` 标记，删掉标记就移除那个。发送和群页走同一条路：先把图片传进群的共享文件夹，再把回复发到话题里，勾了“同时发送到群”照常
  - 图还在读时不能发（审计 #3135、#3136）：拍照、选照片、选文件、粘贴图片，从拿到图（URI 或剪贴板）、开始读之前，到放进框里为止，都记在这个框的草稿上（`RoomDraft.whileReading`，读完、读失败、页面关掉都放开）；记着的时候发送键是灰的，`send` 什么也不发，框里的字、标记和“同时发送到群”的勾都留着。同时读几批的，等最后一批；群页和话题各记各的。原来只在读完第一段后才转圈、发送键不看它，点了只发出文字，图留给下一条，勾也清掉了
  - 两边共用 `RoomDraft`（框里写的和待发的附件）和 `RoomPlusButton`、`rememberRoomPaste`、`RoomAttachmentStrip`（都接 `RoomWriting`）。测试 `RoomSendTest`：`aTopicsReplyTakesPicturesAsTheRoomsDoes` 两张图删掉一个标记只剩一张，发出去先传图、再发带 `topic`、`files`、`alsoRoom` 的消息，发送时不带附件这条就挂；`nothingGoesWhilePicturesAreStillRead` 读着时零请求，A、B 两批重叠时 A 完不放行、群页照发，B 完两次 PUT 一次 POST；`aBatchThatFailsStopsCounting`。不计数、任一批读完就清零、读失败不放开，各有一条挂
  - 模拟器真点（临时服务、编的群，Android 15）：话题里选照片、发送，Mac 上那条在话题 1 里、带图、也在群里，群页显示这张图；`×` 移除图和标记；群页自己发图照旧；`+` › 粘贴图片在话题里能用（Chrome 里复制的编的图）；话题里选一张编的大图（4000×3000 噪点），读着时框上方是 Preparing、Send 是灰的，连点两下什么也没发，字和勾都留着，读完点一下发出一条，带图、也在群里
- **键盘和长按粘图**（2026-12-16，lead #3144，审计 #3145、#3153）：群页的输入框、话题回复框、终端回复框都能直接收键盘给的图（Gboard 的剪贴板条和剪贴板面板）和长按菜单里的 Paste，图变成一个附件和它的标记，不进正文。原来三处用的是按值的 `BasicTextField`，它告诉输入法只收文字，Gboard 说“这里不支持粘贴图片”，`Modifier.contentReceiver` 收不到；现在三处都是 `BasicTextField(TextFieldState)`
  - 群页和话题：框里的字放在草稿自己的 `TextFieldState` 里（`RoomDraft.input`），一份，没有两边同步；程序写的（加标记、选 `@`、发出后清空）只改有变化的那段（`TextFieldState.become`，`design/Fields.kt`），用户正在打的、输入法正在组的不会被盖回旧的；用户改了字，页面告诉草稿（`typedInto`），删掉的标记拿掉它的文件；发送前再对一遍，刚删的标记那张不跟着发，只剩删掉的那个标记、没写字的就不发。框是 `RoomWritingField`（`RoomFileViews.kt`）
  - 终端：回复框的 `TextFieldState` 由页面拿着，草稿照旧在 `ReplyDrafts` 里（lead #3314 起框本身就是这个终端那份 `TerminalReply` 的，所有页面共用）；标记插在光标处（没有键盘时在末尾，`putTokens`）。键盘给的图只把地址交给页面，在 IO 上读（原来在界面线程上同步读整张图），读着时发送键不亮（选照片、选文件、粘贴图片也一样）；`+` › 粘贴图片在主线程取剪贴板，读图放到 IO（群页和终端共用的 `pastedImages`）
  - 终端发送中（lead #3182，审计 #3175、#3179、#3181）：回复框照样能打字，但不接新的图和文件：键盘给的、长按 Paste 的都不收，页面上提示一下“正在发送，稍后再粘”（用页面的 `say`，报错那行会被这条的回答清掉；原来 `say` 只在终端视图里显示，现在简单视图的记录上也显示）；`+` 发送中本来就是灰的，菜单里的相机、照片、文件、Mac 上的文件、粘贴图片也各自再查一遍；发完就能粘。Files 页交过来的等这条发完再接。原来发送中能粘，回答回来时把附件整个清空，框里留着标记，下一条只发出空标记（#3175）；删掉 A 再粘 B，B 也拿到 `[File #1]`，回答回来时框按字对上被清空，B 也跟着没了（#3181）。读图的计数放在 `TerminalPageModel`（`reading`、`whileReading`），`send` 自己再查一遍正在读、正在发：点发送时用的是现在的，不是上次画页面时算好的（#3179）。测试 `TerminalSendFilesTest`（真的 `TerminalPageModel` 接假 Mac，按住上一条的回答），三种时序各一条，断言拒了、提示是这句、发完能粘、下一条带上它；读着时点发送什么也不发；去掉“发送中不收”、`send` 不查正在读、Mac 上的文件发送中照收、发送中还能再发一条，各有一条挂
    - 模拟器真点（临时服务、假 agent、编的图，暂停服务进程按住这条回复）：发送中长按 Paste、Gboard 剪贴板面板粘图都不进框，提示出现，`+` 是灰的；发送中点 × 去掉 A 再从键盘粘 B，也被拒；放开后这条带着图发出，框清空（改过字的框留着改后的字）；之后键盘粘图成了 `[Image #1]`，再发带上它。读图太快，读着时点发送这一条在模拟器上没卡住时机，靠单元测试
  - 测试：`RoomDraftFieldTest`（打了字还没告诉草稿就加标记，字不丢；框里删标记拿掉文件，发送前删的也不发；只删了唯一的标记不发），`FieldEditTest`（只改有变化的那段、光标位置、终端标记插在光标处）
  - 模拟器真点（编的群、编的图、示例终端，Android 15，Gboard 加了拼音并开“行内组字”）：群页 Gboard 剪贴板条粘图、长按 Paste 粘图、`+` › 粘贴图片都进框；拼音组字时字带下划线在框里，选字后加图、再打字、把光标移到中间打字都对；退格删进标记，那张图从框上方拿掉；发出的一条字和图都对；退后台、锁屏再回来，群页草稿和图还在。话题框 Gboard 剪贴板面板粘图能用。终端回复框：拼音打字、光标放在两字中间粘图，标记插在光标处；长按 Paste 粘 Chrome 复制的图能用；离开再进来字还在。Gboard 剪贴板面板里点过的图，长按 Paste 再粘会说读不了（`+` › 粘贴图片也说剪贴板中无图片）：剪贴板上换成了 Gboard 自己的地址，本应用读不到，Chrome 里重新复制就好
  - 原来就这样、这笔没改：话题框的草稿和终端重进的图，后来改了，见下一条
- **草稿留着、读不到的图**（2026-12-16，lead #3171、#3215，审计 #3211）：原来话题框的草稿离开话题就没了，终端离开再进来只留字、图没了（字里的旧标记还在，再加的图从 #1 重新数）；发送中接着打字，回来后框里留着已发出的那段和它的标记，附件却已清空，再发只发出空标记。iPhone 这两处原来也一样
  - 话题：每个话题的框（字、图、同时发送到群）放在群页的模型上（`RoomPageModel.topicBox`），离开话题再进来都还在；框说的话（比如超出数量）给现在开着的话题页。离开群就和群自己的框一样清空
    - 审计 #3256：话题页离开时（`RoomTopicModel.leave`）框把说话的去处放掉（`RoomPageModel.letGoOf`），群页只留着草稿，不再拉着已经离开的话题页模型和它读到的消息；离开的要是旧页、新开的页已经接过去了，就不动
  - 终端：回复的图和字一起放在 `ReplyDrafts`（应用开着就一直留着），页面再开时模型从这里拿回附件，再加的接着编号；发出、删掉标记、终端关掉都会清掉
    - 审计 #3252、#3253：在终端页上点 Close，Mac 答应了就在 `TerminalPageModel.close` 里清掉，不等另一条“已移除”的通知；没关成照旧留着。菜单发的 `/model` 这类命令走同一个 `send`，原来发完把回复的附件整个清空，框里只剩空标记；现在发完只拿掉这次带走的附件，命令不带附件，草稿的图留着。测试 `TerminalSendFilesTest` 加了两条（真模型接假 Mac），关成清空、没关成留着，发命令后附件和存着的都在、再发带上它；改回整个清空、关成不清、没关成也清，各有一条挂
    - 审计 #3284：关成的那一刻要是还有一条命令在路上，它回来时又把附件写回了存着的回复；页面退出还有一下动画，这段时间里收集的字和晚到的选图也会写回。现在关成或收到“已移除”就由模型 `end()`：清掉存着的，之后这个页面什么都不再写回（附件经 `draftFiles`，字经 `keepReplyText`）。普通返回、没关成照旧留着。测试 `TerminalSendFilesTest` 两条：挂着 `/model` 时关成、挂着时 Mac 说已移除，放行后字、附件、再选的都没写回
    - lead #3314（照 iPhone 审计 #3310）：返回再进不会写回，离开时页面的协程作用域取消，挂着的命令跟着取消；退出动画里再点同一终端，Nav 栈顶 key 相同不推。但终端页上开着别的页或底单时点这个终端的通知，会在上面再开一页，旧页还活着：旧页挂着的 `/model` 回来时按它自己那份把 `a` 写回，新页加的 `b` 没了；旧页发送中新页照样能粘图；旧页的回复晚回时还按它自己的框改掉存着的字和附件。现在每个终端一份 `TerminalReply`（`RecordShared.kt`：框的 `TextFieldState`、附件、发送中、在读），这个终端的所有页面共用，和 iPhone 的 `TerminalReply` 一样；发出后按 id 从现在的附件里扣掉带走的；关掉或移除时 `ReplyDrafts.forget` 丢掉这份，旧页之后只写进没人再打开的那份。测试 `TerminalSendFilesTest` 加 4 条：旧页 `/model` 挂着时新页是同一份、粘图被挡、发不出，删 `a` 写字后放行不写回；旧页回复晚回只扣掉带走的，新页拿掉的不回来；旧页还在读图时新页发不出；返回时旧页挂着的命令取消，发送中不残留。改回按页面各存附件、发送中、在读，按旧列表扣，`forget` 不丢，各有一条挂
      - 模拟器（演示终端，临时让它在 Files 底单上再开一次同一终端，没提交）：上面那页写字，返回两次回到下面那页，框里是同样的字，接着写也在
    - 审计 #3345（iPhone 的，安卓同样有）：点问答卡片上的选项、菜单里的 `/model` 都走同一个 `send`，原来按文字里的标记挑附件，选项文字里正好有草稿的 `[Image #1]` 就把草稿的图带走了。现在 `send` 分 `fromBox`，只有框里发的带附件，选项和菜单一律不带，草稿的字和图都不动。测试 `TerminalSendFilesTest.anAnswerTappedTakesNoFileWhateverItSays`，改回按文字挑就挂。iPhone 的 #3346（读完到标记进框之间能发）安卓没有：读完当场把标记插进框，之后在读数才减到 0
  - 发出后（审计 #3211）：发出去的那段离开框，发送中接着打的字留着（`TerminalDraft.afterSent`）；改到发出去的那段里面的，字原样留给用户，但已发出附件的标记拿掉（它们已经不在草稿里）。发送失败字和图都留着，和原来一样
  - 剪贴板的图读不到：`+` › 粘贴图片原来读不到剪贴板上的图（比如 Gboard 剪贴板面板留下的它自己的地址）时，和没有图一样说“剪贴板中无图片”；现在说是图片的和说不出类型的都试着读，读不到就说“剪贴板里的图片读不到，请回到原来的应用重新复制”；长按 Paste 和键盘给的读不到也这么说，群页超出一条消息的数量另外说（`PastedWords`）
    - 审计 #3255：读图挪到 kit 的 `GivenPictures`，剪贴板、长按 Paste、键盘给的、群页收的都走这一处（`TerminalPage.givenPictures`）。每个地址只问一次类型，问类型抛错当成说不出类型，读取抛错算读不到；字节要真能解成图片（`ImagePrep.pictureType`）才算读到，GIF、SVG 照旧原样带上。原来解不开的坏图算读到了，到框里被丢掉却什么也不说；终端现在按实际进了框的张数算，少了的都说读不到。键盘当图片给的、类型却说不是图片的也算读不到；剪贴板上的文字地址照旧不算
    - 审计 #3286：只读尺寸不够，坏了的 PNG 头还在，尺寸照样读得出；`BitmapFactory` 整张解也不够，像素坏了或截断的它在 Android 15 上照样给回一张部分空白的图。`ImagePrep.pictureType` 改用 `ImageDecoder` 缩到 64 像素解一次，不收半张图（`setOnPartialImageListener { false }`），解不开就算读不到。JVM 测试跑不了 Android 的解码，在模拟器（Android 15）上用临时探针对过：好的 PNG、JPEG、3000×2000 的 PNG 和 2.6 MB 的 JPEG 都读到（最慢 12 毫秒），IDAT 数据开头 6 字节清零的两张（一张手机上压的，一张 Mac 上做的）、截断一半的、只有头的都读不到（Mac 上做的那张和截断的，`BitmapFactory` 照样解出半张），真的 `GivenPictures` 一好一坏只收好的、坏的算一张读不到
  - 测试：`RoomTopicKeptTest`（再开话题框还在、别的话题各有各的、框的话给现在的页面、离开群就清空），`TerminalDraftKeptTest`（再开附件还在、接着编号、删标记和关终端清掉），`TextLogicTests.testWhatWentLeavesTheBoxWhatWasTypedSinceStays`，`PastedWordsTests`，`GivenPicturesTests`（问类型抛错只问一次、非空坏图、好坏混着、键盘给的非图片、GIF 原样），`RoomTopicKeptTest.aTopicLeftIsLetGoOf`；话题自己建框、框的话给第一次开的页面、终端附件不存、读不到当成没有图、发出后标记留着，各有一条挂
  - 模拟器真点（临时服务、编的群、假 agent、编的图）：话题里写字、粘图、勾同时发送到群，回到群再进话题，三样都在，发出带图、框清空；装新版后剪贴板上留着 Gboard 的地址，`+` › 粘贴图片说读不到、请重新复制（原来说剪贴板中无图片），Chrome 里重新复制后就能粘；终端粘图写字，离开再进来图和字都在，再粘是 `[Image #2]`；暂停服务进程按住回复时接着打 new，放开后这条带着两张图发出，框里只剩 new
- **群页标题下的成员**（2026-12-16，用户 #3113，lead #3118，照 iPhone b0dcca0e）：标题下的 `n Sessions` 换成成员叠在一起的小头像（最多 4 个，经典外观是圆的、像素外观是方的；外圈按状态上色：琥珀等你、红色出错、工作中的颜色在工作，没事的不加圈），后面一句最要紧的：`+2 · 2 个等你`（出错的也算等你），没有等你的说 `n 个工作中`，都没有说 `n 位成员`，不超过 4 个时没有 `+n`；房间里还没有成员时照旧写 `n Sessions`，暂停和多久后解散照旧跟在后面。点这一行打开成员（右上的 Members 照旧）。安卓原来没有成员栏，也没有菜单里的 `Members · n`，所以只换了这一行
  - Kit：`RoomSeat` 读 Mac 给的 `failed`（时间和那行错）、`retrying`、`elsewhere`、`compacting`；`RoomPresence.kt` 的 `RoomSeat.dot`（出错的红，退出的不算）、`RoomDetail.strip`（坐着的成员、不含你，等你的在前、工作中的其次、其余按坐下的先后）、`RoomTitleMembers.words`。测试 `RoomPresenceTests` 4 条
  - 头像那一排是 `RoomTitleFaces`（`rooms/RoomTitleFaces.kt`），读屏读作 Members 和那一整句（窄屏少显示了也念全）
  - 模拟器（演示房间）两种外观都看过：三个头像、工作中的那个带圈，`1 个工作中 · 5 小时后解散`；点这一行开成员
  - 窄屏（审计 #3320）：标题两边各留 96dp，360dp、320dp 宽时原来一行硬截，暂停和多久后解散被截掉。现在 Kit 的 `RoomTitleLine.ways` 从宽到窄排好几种写法，页面量实际宽度取第一种放得下的：全写；解散时间写短（`5h后解散`，`RoomLife.saysShort`，取整和长写法一样）；去掉 `+n`；头像一个个减到 1 个；只剩 1 个头像和 `Paused · 5h后解散`；不要头像；最后把 Paused 写成小组件里的 `‖`（`‖ 5h后解散`）。没暂停、没期限时最窄是 1 个头像加那句话。再放不下才省略号。测试 `RoomPresenceTests` 和 `RoomLifeTests` 各加 1 条
    - 审计 #3335：量宽度原来把 18dp 整体取整，头像外框却是 15dp 加两边 1.5dp 各自取整，480dpi 时每个多 1px，正好放满的宽度上最后一个字被省略。现在外框固定 `size(18.dp)`，按像素算：每个外框、叠上去的那段、和字之间的空各自取整，和排版时一样。模拟器在 420、480、540dpi 两种外观下宽从 900px 到 1440px 逐档扫过（480dpi 每 4px），记下选了哪种、字有没有被省略，没有一档省略
  - 模拟器（演示房间临时改成 6 位成员、暂停、带期限，没提交）：540dp 全写 `+2 · 2 个等你 · Paused · 5 小时后解散`；411dp 经典 4 个头像、像素 3 个，都去掉 `+2`、写短解散；360dp 经典 1 个头像带那句话，像素只剩 `Paused · 5h后解散`；320dp 两种都是 1 个头像加 `Paused · 5h后解散`；320dp 再加 130% 字号是 `‖ 5h后解散`（像素）。200% 字号时标题栏固定 48dp 高，下面这行本来就被裁掉，不在这笔里
  - 顺手修的（lead #3302）：小头像里的字偏下，标题下 15dp 那排经典外观的首字母（`DO`）、话题条和引用行里的 `YOU` 都是。`RoomParts.kt` 的 `ClassicAvatarView` 首字母和 `RoomFaceView` 的 `YOU` 没设行高，吃了默认的 24sp，比小头像还高；现在各按头像边长给行高，两种外观前后截图对过，别的没动
  - 字大时标题栏跟着长高（lead #3334）：标题加副标题的栏原来写死 48dp（`NavBar`、终端页的栏；文件页 Add to Reply 那张是 52dp），130%、200% 字号时副标题被切掉一截。现在至少 48dp（52dp），标题和副标题高了就跟着长。两边的返回和按钮放在这个高度里、不把栏撑高：经典外观返回的 `‹` 是 24sp，100% 时本来就比 48dp 高一点，原来被栏压着，要是让它也撑栏，100% 时栏会高 7px（420dpi）。`NavBar` 两边用 `matchParentSize`，终端页的栏用 `height(IntrinsicSize.Min)`，返回加 `besideTitle`（不报高度）。模拟器 420dpi 两种外观：100% 时群页、终端页的栏和改前逐像素一样；130%、200% 群页的头像和那句、终端页的 `Needs You` 那行都完整，名字太长时照旧省略号
  - 两边让位（lead #3395、#3400）：字大或屏窄时标题原来按两边各 96dp 居中，200% 时 `Cancel` 压住 `src` 和 `Add to Reply`，终端页的状态只剩 `Nee`。现在标题按两边实际宽度留空：放得下就居中，否则往窄的一边挪，再放不下就省略号（Kit 的 `BarMiddle`，测试 `BarMiddleTests` 5 条）。终端页的栏从宽到窄三种：名字加 Git 和 `‹ Terminals`；名字和 Git 放不下时 Git 让位；名字或状态整句放不下时返回只留箭头（读屏仍念 Terminals）；还放不下才切名字（lead #3417：名字比返回键上的字要紧）。群页同理：群名整个或标题下那行最窄的写法放不下时返回只留箭头，之后才切群名，那行不丢时间（`RoomTitleFaces` 告诉栏它最窄、最宽各多宽，标题用 `asksWholeWidth` 报整个的宽度）。文件页和 Add to Reply：标题居中会碰到两边时挪到按钮下面单独一行。两种返回都排进去、只放用到的那个，读屏只有一个。模拟器 420dpi 两种外观：100% 时群页、终端页、文件页和 Add to Reply 的栏和改前逐像素一样；320dp 下 100%、130%、200% 都截了图：终端页 100% Git 让位、130% 和 200% 只留箭头，名字和状态都整句；演示数据临时换成长名字（没提交）：终端名在 411dp 100% 时就只留箭头、名字整个，320dp 才切名字；群名在 411dp 100% 时 `Rooms` 还在，130% 只留箭头、群名整个，320dp 130% 才切群名；群页 200% 只留箭头、`5h后解散` 完整；文件页像素外观 100% 起、经典 130% 起标题在按钮下面，Add to Reply 200% 时在下面
  - 话题页的栏（lead #3422，审计 #3421 的图）：320dp、200% 时 `‹ 登录`、`话题`、`取消关注`、`结束` 叠在一起，新版里 `话题` 没了，两边的字下半截被切。现在照终端页的顺序从宽到窄：返回带字；返回只留箭头；还放不下时 `取消关注`（`关注`）和 `结束`（`重新打开`）收进右边的 `⋯` 菜单，`话题` 始终整个（`BarFrame` 的 `narrowTrailing`，Kit 的 `BarMiddle.way`）。`⋯` 读作 More，两项也挂在它的读屏动作上，菜单里两行各是按钮。栏高：至少 48dp，标题或两边哪个高就跟着长（终端页的栏同一条）。经典外观返回的 `‹` 只按它到基线的高度算：箭头在基线上面，它那一行往下还空着一大段（100% 时连上下留白比 48dp 高一点，130% 再多 6dp，以前一直压在栏里也没切到箭头），所以它在 100% 和 130% 不撑高栏，到 200% 箭头本身要被切时才撑高。`BarMiddleTests` 加 1 条。模拟器 420dpi 两种外观：100% 时群页、终端页、文件页、话题页、话题列表、资料页、Clash 规则、许可证和成员页的栏与改前逐像素一样；演示的群名 `登录` 在 320dp 200% 只留箭头就放得下；演示数据临时换成 8 个字的群名并打开已结的话题（`取消关注`、`重新打开`，没提交）：411dp 100%、130% 带字，200% 只留箭头，320dp 100% 起只留箭头，320dp 200% 收成 `⋯`，点开两行都在、读屏树里各是一个按钮；130% 时只有话题页和话题列表的栏高 1.9dp（两边的中文字连上下留白 49.9dp），别的页不变；200% 时栏比原来高，`‹` 和两边的字不再被切
- **话题页的头像和名字开成员卡**（2026-12-16，审计 #3305，lead #3306，和 iPhone 一样）：话题页主帖和回复的头像、名字原来是点了没反应的按钮。现在和群页一样：点别人的打开成员页里他的卡，点自己的打开 Name & Avatar；卡上的 Mention 把 `@名字 ` 接在话题框末尾并让框拿到焦点（群页的 Mention 照旧接在群的框里，两处同一条规则：Kit 的 `RoomMentions.added`，不点名你自己，前面没空格或换行就补一个空格；测试 `RoomMentionsTests` 2 条，改掉其中任何一处都挂）。消息旁的头像读屏读作说话人的名字（像素外观的头像原来没有名字）
  - 模拟器（演示话题页）：经典外观点回复的头像开 @daemon 的卡，Mention 后话题框是 `@daemon ` 且拿到焦点；点自己的头像开 Name & Avatar；点名字开卡；像素外观点主帖的头像开 @web 的卡，头像按钮各有名字
- **终端重启到新版**（2026-12-22，用户 #4059，lead #4085；服务端见 terminal-v0「agent 更新后重启到新版本」）：agent 自己更新后，还开着的终端跑的是旧版。
  - 终端列表：跑旧版的终端名字下面多一行 `Old Version` 和 `Restart on New Version`；等空下来再重启的是 `Restarts when idle` 和 `Cancel`（取消等待）。这一行单独放在名字下面，名字不被挤掉，屏窄字大时按钮换行不截。长按终端的菜单里也有 `Restart on New Version`（等待中是 `Cancel Restart`）。树上面一行 `N terminals run an older version` 加 `Restart All on New Version`（只有 1 个时是 `Restart on New Version`）；搜索和多选时不显示
  - 点了先问 Mac（`POST /terminals/restart` 不带 `confirmed`），确认框写明哪些马上重启、哪些等空下来、哪些不动及原因（原因是 Mac 给的英文），再带 `confirmed` 和这些终端的 id 重启；没有可重启的只说为什么。失败的逐个列出，成功的列表刷新后换成新终端。界面字是英文（lead #4062）
  - 审计 #4112：① `Restart All` 原来不带 id 问 Mac，Mac 会把已在排队的也列进来，确认时再交一遍；排队的那个刚按了 `Cancel`，这一批又会把它排上。现在只问列表数到的那些（在跑、旧版、不在排队，`toRestart`），Mac 的清单也只留问到的（`RestartPlan.within`），确认只送这些。② 确认框正文不滚动，清单每类只列 5 个，失败的字不限长，长了会把按钮挤出去。现在两种外观的确认框正文都能滚动、按钮一直在（`PixelBox`，正文放得下时和原来逐像素一样），清单和失败都完整列出
  - 审计 #4116：预览用的是当时那台 Mac 的连接，确认时却重取当前连接，中途切了 Mac 会把 A 的清单发给 B。现在问到的清单记着问的是哪台（连接和 `model.session`，kit 的 `RestartAsked`、`RestartFlow`）：切换后回来的清单、提示、结果都丢掉，开着的框也收起，确认时再核一次，不是同一台就什么都不发
  - Kit：`TerminalInfo` 读 `outdated`、`restartPending`（旧 Mac 没有就是 false）；`TerminalRestart.kt` 的 `restartPlan`、`restartTerminals`、`cancelRestart`、`toRestart`、`RestartPlan.within`、`RestartFlow` 和 `RestartWords`。测试 `TerminalRestartTests` 6 条（字段、请求和回答照服务端的样子、只问数到的且只确认问到的、长清单连跳过原因和多条失败完整、问 A 的清单切到 B 后确认 B 零请求、确认框和失败的文字）
  - 模拟器（演示 `terminalsoutdated`、`terminalrestart`、`terminalrestartmenu`、`terminalrestartlong`、`terminalrestartfailed`，两种外观）：411dp 100%，320dp 130%、200%；没有旧版标记的行和改前逐像素比过，只有动画处不同。**没验证**：连真 Mac 点一次重启（要一个真的旧版终端）
- **设置 › Rooms on Mac**（2026-12-22，用户 #4150，lead #4153；照 iPhone 的 `RoomsSettingsSection`）：安卓原来没有群聊在 Mac 上的设置，Safeguard Rewind（用户 #2286）当时只做了 iPhone 和 Mac。现在设置里 Rooms 下面多一节 Rooms on Mac：`Safeguard Rewind`（点进去 After Stop / On Fallback，各带一句英文说明，设置里不再加中文：用户 #4061、lead #4169）和 `Wait for Unsent Text` 开关，开关下面按开关说 `Messages wait while an agent's input box has text you haven't sent.` 或 `Messages are typed in right away, and text you haven't sent goes out with them. An unsent / command still holds them.`（lead #4160：没发的是 / 开头的命令时关着也等）。一台 Mac 一份，管它所有的群
  - 接口：`GET /rooms/settings` 读（单独读，不和别的读合并）；改哪个只 `PUT` 哪个字段（`{"holdForDraft": false}` 或 `{"safeguardRewind": "fallback"}`），不把整份写回。老 Mac 没有这个接口（404）整节不显示；有接口没有 `holdForDraft` 只不显示开关
  - `RoomSettingsHolder`（app，放在 `AppModel` 上，页面重建也还在）：一台 Mac 一次只改一项，改的过程中两项都不能点；回来的结果只在问的那一轮（`model.session`）、而且之后没再问过这台时才收；回到这台 Mac 再读时先等还在路上的那次改完
  - Kit：`RoomSettings.kt`（`RoomSettings`、`Change`、`roomSettings`、`setRoomSetting`）。测试 `RoomSettingsTests` 3 条（读、老 Mac 没有开关、只发改的那项、404、文字），app 的 `RoomSettingsHolderTest` 3 条（一次一项、切 Mac 不显示别台的结果、再读等改完、失败照说）
  - 模拟器（演示 `roomsettings`、`roomsettingsoff`、`roomsettingsold`、`safeguardrewind`，两种外观）：点开关，下面的话跟着换；进 Safeguard Rewind 选 On Fallback，返回后那一行跟着变。**没验证**：连真 Mac 改（服务端 `holdForDraft` 还没写）
- **桌面小组件 Channels**（2026-11-27，用户 #763：安卓小组件也做一下；对照 iPhone 的同名小组件，§5）：
  - 显示与 iPhone 相同：每个频道一行——频道名（调度台前面一个 `◆`，像素外观普通频道前 `#`，暂停的后面 `‖`）、最后一句是谁说的和它的第一行、多久以前、没看的条数（点名你的琥珀色）、等你处理的件数；头上是等你的总数。点某一行打开那个房间（`agentswitch://room/<id>`），点别处打开 Rooms 列表（`agentswitch://rooms`）。
  - 尺寸：可以随意拉伸，放下时 4×2。窄的（宽不到 180 dp）只放一个频道、给它三行字；宽的按高度放得下几行就几行（一行约 52 dp），最多 8 行（`channelsRows`，有测试）。
  - 设置：放下时不必设，默认全部按最近；长按 › 重新配置（`ChannelsSetupActivity`）可选 `All, Most Recent First` / `Only Mentions` / `Chosen Channels`（自选时按点选的顺序）。每个小组件各记各的。
  - 外观：跟着应用的外观（Pixel / Classic），改外观时小组件立即重画；浅色深色跟系统——颜色是“日 / 夜”一对，由桌面按系统的深浅挑，所以切深浅不用应用参与。像素的浅色用 ui-v0 §9.3 的新色板。
  - 数据从哪来：小组件不连 Mac。它和应用在同一个进程里，应用每次从 Mac 读到频道列表有变化，就把一份快照写进应用自己的文件（`files/channels-widget.json`，`widget/ChannelsFeed.kt`；格式是 `kit/widget/ChannelsSnapshot.kt`，有测试），再让小组件重画。快照只有画出来要用的：频道名、条数、最后一句的说话人和第一行、时间；没有地址和令牌。换 Mac、移除 Mac、Mac 没有聊天室时快照删掉。示例屏幕的数据不写。
  - 多久刷新：应用开着时跟着 Rooms 的读取（在 Rooms 页 3 秒一次，在别的页 20 秒一次）。应用不在时用 WorkManager 每 15 分钟一次（系统允许的最短间隔；省电时系统会推迟）：起应用自己的连接、读一次频道列表、有变化就写；连不上就停在最后一次，各行的“多久以前”照样往前走。只有放了至少一个小组件时才排这个任务，最后一个移走时取消。
  - 演示：`--es uiDemoScreen widget [--es appearance classic]` 把小组件自己的 RemoteViews 按窄、中、大三种尺寸画在一页上（示例数据，深浅跟系统）；调试版 `--ez pinChannelsWidget true` 请桌面加一个（系统弹「添加到主屏幕」）。
  - 看过的：小米 2112123AC（Android 16）上的演示页，两种外观、深浅都看过（2026-11-27）。**没验证**：后台 15 分钟刷新。
- **没做的**（iPhone 版有的，或这里该有的）：锁屏小组件（Android 没有对应的东西）。Android 16 的“实时更新”（状态栏上的小条，三星的 Now Bar）：常驻通知可以申请升成它，没有做。文字里链接的长按菜单（点链接能打开，长按出的 Copy / 在手机浏览器打开没有接上）。Dispatch 卡片上的文件行点开的是任务页，不是文件。终端与会话页的 `Show in Files` 去的是 Files 标签页，不是盖在当前页上的那一层（`MacFilesOverSheet` 写了没接）。Files 没有下拉刷新（每 3 秒自己重读）。终端屏幕的双指缩放没法用 adb 试，没验证。代码压缩（包现在约 40 MB）。上游 `99d2cfb` 之后 iPhone 端的改动（如果有）还没有跟。

## 6. 威胁模型的变化

| 变化 | 风险 | 对策 |
|---|---|---|
| 远程端口开在局域网 | 同网段设备探测、嗅探 | TLS + 钉指纹；设备令牌；只收私有网段和 Tailscale 来源；配对码一次性、限次、限时 |
| 二维码泄露 | 5 分钟内被他人抢先配对 | 一次性；配对成功后 Mac 应用显示新设备并可一键吊销 |
| 手机丢失 | 用手机发任务 | Face ID 解锁开关（目前只是界面锁，令牌未与生物识别绑定）；Mac 上吊销令牌 |
| 本机网页 | 跨站提交任务、DNS 重绑定读配对码 | 本地监听只认本机 Host/Origin，写操作必须是 JSON |
| 本机其他程序（2026-09-25 加） | 同一用户下的程序（沙盒应用、执行器自己）调本机端口：改审批策略、配对新设备、建任务 | 本机端口要令牌（`$AGENTSWITCH_HOME/local-token`，0600，daemon 首次启动生成；Mac 应用与命令行读它带 `Authorization: Bearer`）；执行器禁读这个文件，自己没法调本机接口放宽约束（AgentSwitch 自己的终端里的 agent 可以读，2026-09-30 用户决定：终端和普通终端一样用，terminal-v0 §3）；网页控制台由 Mac 应用要一个一次性、60 秒有效的登录链接，换成 HttpOnly + SameSite=Strict 的会话 cookie（链接里不带令牌，daemon 重启后要重新从菜单栏打开）；`/healthz` 与控制台静态页不需要令牌。**已知缺口**：同一用户下不受沙盒限制的程序能读这个文件，这层防不住有意为之的本机恶意程序 |
| 令牌被盗 | 用任务文件接口读 Mac 上的任意文件（gate 私钥） | 工作目录按真实路径拒绝禁区及其上级；文件接口只给 `in/`、`out/` |
| 令牌被盗（2026-09-25 起更要紧） | 用户决定把 Mac 的文件夹对任务开放（读写任何非禁区的目录、手机可指定工作目录），持令牌者能让执行器读改这些文件、把内容带给模型服务商 | 禁区（凭据、AgentSwitch 自己的数据与配置）照旧挡住；删除、git push、付款/发消息照旧要本人批；Mac 上吊销即止。**建议**：令牌绑定 Face ID（未做） |
| 令牌被盗（2026-09-24 起） | 改写 `CONTEXT.md`：在路由器提示词里长期埋指令，或把某个站点的网址改成别处，之后只写站点名的任务，其凭据会被 sealer 绑定到那个网址（比单发任务多一层：改的是以后的任务） | 远程写都进 daemon 日志（带设备号）；`CONTEXT.md` 每次保存前的版本留在 `context-history/`（20 份），在 Mac 上可比对、拷回；Mac 上吊销即止。**已知缺口**：网址被改时 Mac 不主动提醒 |
| 受保护目录在 shell 命令里没拦住（2026-09-24 发现并修） | 应用的数据目录带空格（`Application Support`）；执行器写 `Application\ Support/…` 或加引号时，Claude 的检查按空白切词、OpenCode 的规则按原样匹配，都认不出，执行器用 shell 读到了 `tasks/`、`CONTEXT.md` | 命令先按 shell 规则解析（引号、反斜杠转义、续行、`~` 与 `$HOME` 展开）再判断路径，同时在去掉引号和转义的整条命令里找禁区根目录，`sh -c "…"`、`python3 -c` 字符串、`--cacert=…` 里的路径也认得出；OpenCode 的拒绝规则加上转义、`~`、`$HOME`、`${HOME}` 写法和数据目录的尾部（`/.secret-gate`、`Support/AgentSwitch`，引号在斜杠哪边都算），`cd` 和 shell 的 `workdir` 由 `external_directory` 拒绝（工作目录、上传目录和技能目录仍是询问）；Claude 的 Grep 以包含凭据目录的上级为搜索范围时拒绝。**已知缺口**：这些都是字符串匹配，`cd` 之后的相对路径、通配（`Application*`）、变量（`D=~/.secret-gate; cat $D/…`）、`find ~ -exec` 拦不住；OpenCode 丢掉带 `$` 的 `cd` 参数，`cd "$HOME/.secret-gate" && cat keys/…` 过得去；Codex 没有按路径的限制 |
| 执行器读凭据文件（2026-09-24 发现并修） | Claude 的读工具（Read/Glob/Grep/LS）原来不受路径限制，能读 `~/.secret-gate` 的私钥（可解所有密文）和远程接口的 TLS 私钥 | 受保护路径新增 `readDenied`：gate 目录、浏览器会话槽位、`remote/`；Claude 读工具按真实路径拒绝，OpenCode 加读拒绝；Codex 无按路径读限制，仍是缺口 |
| 令牌被盗（2026-09-24 起） | 删掉任务与线程，连同其战绩、路由日志和来源于它们的记忆行，抹掉自己发过的任务 | 删除请求本身进 daemon 日志（设备号 + 任务或线程 id）；界面删除前确认 |
| 公钥在手机上 | 无（公钥可公开） | 密文仍只能在 Mac 的 gate 解开，且受 host 绑定 |
| 应用内置运行时 | 运行时过旧、供应链 | 构建脚本固定版本并每次校验 SHA-256；Python 依赖按哈希安装；升级即重新打包 |
| 同一应用开两份 | 互相杀对方的 daemon | 单实例锁；遗留进程按 pid + 启动时间 + runtime 真实路径识别 |
| 配对链接进剪贴板 | 经通用剪贴板同步到其他设备 | 只存本机、Transient/Concealed、过期清除 |
| 同用户进程 | 改写应用的 runtime 路径、冒充 8080 上的 gate | Release 版不认 runtime 路径覆盖；gate 复用仍只看探测结果（已知缺口） |
| 手机发来的任务 | 用到 ssh-agent 里的密钥 | 保留（`git push` 需要，且属于人工审批类别）；可用 `ssh-add -c` 要求每次确认 |

## 7. 分工与验证（计划）

- daemon 远程接口：单元与集成测试（真实 TLS 监听、错令牌 401、来源网段过滤、配对一次性、路由白名单）。
- iPhone：`AgentSwitchKit` 单元测试；Swift 造的密文由 Python gate 解开的跨语言测试；模拟器构建。
- Mac 应用：`swift test` 覆盖纯逻辑；构建出 `.app`，用临时 `AGENTSWITCH_HOME` 和非默认端口实际启动，用脚本模拟手机完成配对、钉指纹、建任务（echo 执行器）。
- 本轮不做：推送、发布签名与公证、App Store 上架。（多台 Mac 已于 2026-09-27 做了，见 §5。）

## 8. 实现与验证记录（2026-09-24）

| 部分 | 位置 | 验证 |
|---|---|---|
| daemon 远程接口 | `packages/daemon/src/remote/`，`src/api/models.ts`，`npm run build` | vitest 920 项全过：真实 HTTPS 监听、配对正常与重用/过期/错 5 次、限流、吊销立即 401 并断开事件流、路由白名单、TLS 上的 SSE、指纹与 `openssl` 一致、构建后按 .app 布局实际启动 |
| iPhone 应用骨架 | `packages/ios-app`（`AgentSwitchKit` + `App/`） | `swift test` 73 项（3 项为按需开启的跨语言检查）；`scripts/crypto-crosscheck.sh` 证明 Swift 造的密文由 Python gate 解开且载荷字节一致；iPhone 17（iOS 26.4）模拟器构建并启动 |
| Mac 应用与打包 | `packages/mac-app`（`AgentSwitchMacCore` + 应用），`scripts/build-app.sh` | `swift test` 71 项；打出 `AgentSwitch.app`；冒烟 26 项（内置 gate + daemon，echo 执行器）与直接启动 .app 的 24 项全过；SIGTERM 干净退出、崩溃后遗留子进程被清理 |
| 端到端 | `packages/ios-app/scripts/e2e-live.sh` | 用 iPhone 应用自己的客户端代码连打包后的运行时（临时目录、非默认端口）：错指纹拒绝、钉指纹配对、`/me`、用二维码带来的公钥在“手机”端造密文、建任务并跟事件流到 `done`、任务里查不到明文、陌生令牌被拒 |

顺带修正：gate 的 label、host、scope 等校验改用整串匹配（原来 `$` 会放过结尾换行），端口只接受 ASCII 数字。

**已知未完成**：Mac 端 Bonjour 在正式 bundle id 下需要用户在系统设置里授权“本地网络”；设置窗口截图里选中标签的文字没被截进去，推测是截图方式（`cacheDisplay`）画不出 macOS 26 的玻璃效果，需在真实窗口里确认；iPhone 端不能选线程（设计如此，只能删）、没有推送（自动播报等推送）；真机安装需要 Apple 开发者账号签名。

**安全审查（2026-09-24）。** 接入后对远程访问做了一轮审查并修复：
- 高：持设备令牌可经任务文件接口读出 Mac 上任意文件（含 gate 私钥）——工作目录检查原本不拒绝禁区的上级目录、也不解析真实路径。现在按真实路径和设备号+inode 拒绝禁区、其内部和任何上级目录；文件接口只给 `in/`、`out/` 和保留的产物；远程不能指定工作目录和 `ephemeral`。
- 高：本地 127.0.0.1 接口不检查 Host 和 Origin，任意网页都能跨站提交任务（还能设成自动审批），DNS 重绑定能读配对码（开发用 daemon 原本就有此问题）。现在本地入口只认本机 Host/Origin，写操作必须是 JSON。
- 中：同一应用开两份会互相杀 daemon（单实例锁 + 精确识别遗留进程）；远程能把任务审批改成全自动、能把线程改成立即过期（远程拒绝 `approval`，线程只能改标题）。
- 低：复制的配对链接经通用剪贴板同步、Release 版认 runtime 路径覆盖、远程常开无开关、构建依赖未按哈希校验并带出本机路径，均已修。
- 修复后：daemon vitest 943 项、secret-gate pytest 476 项、iPhone `swift test` 74 项、Mac `swift test` 82 项全过；修复版 `AgentSwitch.app` 冒烟 26/26、端到端通过；开发用 daemon 重启后实测跨站请求和重绑定 Host 均为 403。

**第二轮（2026-09-24，单输入框）**：手机首页改成“日志 + 一个输入框”，线程全自动，高级里删除会话和任务日志；手机可编辑 `CONTEXT.md`，保存时过 sealer；模型目录加 `claude-opus-5-5` 与 `[1m]`。审查后修复：锁屏时的弹出页、发送超时导致重复建任务、安静任务的事件流反复重连（加心跳）、从详情页返回前实时流被重新拉起、远程写和删除不留痕（加日志与 `context-history/`）、lint 对自己的占位符再报警。验证：daemon vitest 全过（含 `contextSave`、远程写日志、远程删除与 `CONTEXT.md`）；iPhone `swift test` 83 项（4 项按需开启）；应用 `xcodebuild` 通过；重新打包的 `AgentSwitch.app` 上 `e2e-live.sh` 通过（含远程写 `CONTEXT.md` 与删除任务，仅在临时运行时里做）；真机 iPhone 17 Pro（iOS 27）安装。

**仍是已知缺口**：iPhone 的 Face ID 锁只是界面锁（令牌未与生物识别绑定）；同一局域网的人可以连发错码作废 Mac 上正在显示的配对码（暴力猜码不可行：每码 5 次、40 位码空间）；本机进程抢先占住网关端口并伪造探测应答会被当成 gate 复用；手机发来的任务能用 ssh-agent。
