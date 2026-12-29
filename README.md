# AgentSwitch

**简体中文** · [English](README.en.md)

面向 **Claude Code、Codex、OpenCode、pi、Grok、Antigravity** 六大原生 AI 编程 CLI 的跨端工作台，支持 **macOS、iPhone、Android 与 Linux CLI（无头服务器 `x86_64` / `aarch64`）**——原生托管终端、外部终端无感零干扰、多账号 Profile 隔离、网关实时脱敏、跨节点群聊编排与多机互联。

<p align="center">
  <img src="docs/readme/mac-terminals.png" width="100%" alt="AgentSwitch Mac 主窗口：按目录分组管理六大 Agent 会话，简略视图展示子代理、上下文与额度、任务列表、实时浏览器标签和代码改动">
</p>

## 终端 —— 原生管理 CLI，零侵入不改你的本机环境

- **原生 CLI 托管与双视图（原始终端 / 简略视图）**：直接运行六大 Agent 自己的原生 CLI，配合 `pty-hold` 持久化 PTY（Daemon 重启/升级不断连）。随时在原生 VT100 终端（`SwiftTerm`）与**简略视图**之间切换，后者以对话流呈现回答、子代理下钻弹窗、上下文与 5h/7d 额度、任务清单、实时浏览器画面与每轮代码 Diff。
- **外部终端正常使用、零干扰**：AgentSwitch **绝不修改你的 shell 配置或全局 `~/.claude/settings.json`**。支持单次启动参数的 CLI 按终端临时注入 Hook 与 MCP 桥接（Codex 仅登记 hook 信任哈希与独立配置层）；需配置文件的 CLI（`grok`、`agy`）仅写入带 AgentSwitch 终端环境变量门控的专用条目，在外部终端自动静默空转、零干扰。会话文件仍保存在各 Agent 自己的原生目录里，随时退出 AgentSwitch 直接回到自己的命令行继续。正在 `ChatGPT.app`、`iTerm2`、`VS Code` 等外部程序中运行的会话，在 AgentSwitch 中点开即可进入**只读实时观看**，外部放锁后自动亮起一键 **Take Over** 无缝接管，也可随时 **Fork** 分支；本机 Codex 会话还支持一键 **Hand off to ChatGPT**（等待放锁后直达 `codex://threads/<id>`）。
- **多账号 Profile 隔离**：同一 Agent 可建多个相互隔离的 Profile——独立配置与会话目录、独立代理或 Clash 节点组、独立浏览器 Profile、自定义 API Key 供应方、在线切换配置（`Continue As` 可选上下文迁移）以及按 Profile 管理 MCP / Skill / Plugin。
- **网关实时脱敏（`secret-gate`）**：本地 MITM 网关在模型流量离开本机前实时拦截替换——将自定义敏感词、正则表达式、系统用户名和主机名替换为确定性占位符，并在流式回复中透明还原。模型服务商全程看不到真实敏感信息，Agent 正常工作且无需改任何本机配置，支持按终端开关查看脱敏前后（Before / After）审计日志。

<p align="center">
  <img src="docs/readme/mac-profiles.png" width="84%" alt="设置 › Agents & Profiles：同一 Agent 多账号隔离，支持独立目录、代理、扩展同步与 CLI 版本管理">
</p>
<p align="center">
  <img src="docs/readme/mac-redaction.png" width="84%" alt="设置 › Redaction：模型流量实时脱敏开关、明文与正则规则及脱敏前后审计日志">
</p>

## Channels —— 跨 Agent、跨节点协作群聊

- **Channel 编排逻辑**：将任意组合的活跃会话（覆盖全部六大 Agent）拉进同一个频道，通过内置 MCP 工具（`room_post`、`room_read`、`room_info`、`room_topics`、`room_update`、`room_admin`）协同工作：`@成员` 异步唤醒空闲会话并可靠追踪送达；**Topics（话题 `#seq`）** 隔离支线讨论；**Tasks（任务清单）** 明确认领归属；**勿扰模式（Reduce Interruptions）** 让成员仅在重大决策或阻塞时打扰你；**Dispatch（调度台）** 作为常驻协调员自动开群拉会话；**Rewind（回退）** 同步回滚群消息与 Agent 会话记录/文件；**Stage（舞台）** 在频道内直接投屏实时终端与浏览器画面。
- **跨节点联邦群聊**：直接把任意已配对 Mac 或 Linux 服务器上的活跃会话拉进当前频道。基于主节点权威联邦协议（SQLite Outbox/Inbox、幂等操作号、租约纪元、附件自动同步与弱网恢复），跨节点成员同样支持实时查看 Thinking/Record 与重试、切换模型与思考强度、跳转对端终端、`Continue As`、Stage 投屏及多群活跃归属隔离。
- **附件共享、加密密码本与群 Notes**：消息拖拽发图/文件并直接浏览编辑群共享目录（跨节点自动同步）；内置加密**密码本（Password Vault）**支持全局或按频道隔离保存账号密码，Agent 通过 `secret-gate` 自动填充登录、全程接触不到明文；支持持久置顶的**群 Notes**、按频道叠加的独立脱敏词表、自定义头像以及整群归档导出/导入。

<p align="center">
  <img src="docs/readme/mac-rooms.png" width="100%" alt="Mac 群聊频道：多 Agent 与跨节点远端成员协作、共享附件、话题、任务与实时协调">
</p>

## 多 Node 互联与 Linux CLI —— Mac、Linux、iPhone 与 Android

- **Mac ↔ Mac ↔ Linux 节点互联**：多台 Mac 与 Linux 节点通过双向认证的固定证书 HTTPS 互联（局域网或 Tailnet）。在 Mac 主窗口一键切换节点，像操作本机一样使用远端机器的终端、文件、浏览器、密码本、设置与群聊，并支持在设置中远程更新节点版本。
- **原生 Linux CLI（无头服务器开箱即用）**：支持 `x86_64` 与 `aarch64`（glibc + `systemd` 用户服务），通过 `agentswitch-install.sh` 一键拉取预编译运行时并校验 `SHA256SUMS.txt`，无需桌面环境，配合 `pty-hold` 服务重启/升级不断连（详见 [`packages/linux/README.md`](packages/linux/README.md)）：
  - `agentswitch config`：全屏终端 TUI 设置界面（支持 5 种语言），覆盖 Agents / Profiles、节点配对、端口与环境检查，并支持 `--on <node>` 远端查看
  - `agentswitch pair` / `nodes` / `devices`：终端输出二维码与配对链接，管理多机互联与手机授权
  - `agentswitch profiles` / `gate` / `doctor` / `service` / `node` / `console` / `engine`：命令行管理多账号 Profile、独立系统账户脱敏网关（`agentswitch-gate`）、环境体检、服务启停、一次性网页控制台链接与浏览器引擎更新
- **iPhone 与 Android 移动端**：扫码配对一次即可访问所有已互联节点——随时审批权限卡片、在简略视图与群聊中查看回复、只读实时跟看外部占用会话并一键接管或 Fork，以及远程查看共享浏览器。

<p align="center">
  <img src="docs/readme/nodes.svg" width="100%" alt="多节点互联架构：MacBook、Mac Studio 与 Linux CLI 节点固定证书 HTTPS 互联、跨节点联邦群聊及 iPhone/Android 访问">
</p>
<p align="center">
  <img src="docs/readme/phone-simple.png" width="42%" alt="iPhone 端简略视图：实时权限审批、任务列表与额度显示">
</p>

## 其他内置能力

- **共享反指纹浏览器**：内置 Camoufox + Playwright，供你与 Agent 共用并支持按 Profile 隔离、正式版/Beta 切换、旧版缓存清理与人工随时接管。
- **Clash 集成**：应用内管理订阅、按模型供应方分流节点组、TUN 模式与手机代理共享。
- **Add-Ons 与 Agent 安装器**：一键安装/升级官方 Agent CLI（实时流式进度），以及跨 Profile 复制同步 MCP / Skill / Plugin。
- **双外观与状态栏灵动岛**：全端支持 `Classic` 与 `Pixel` 双主题及自定义亮/暗调色盘，Mac 端附带菜单栏 Live Activity 胶囊。

<p align="center">
  <img src="docs/readme/mac-terminals-pixel.png" width="100%" alt="Mac 主窗口 Pixel 外观">
</p>
<p align="center">
  <img src="docs/readme/phone-simple-pixel.png" width="42%" alt="iPhone 端 Pixel 外观">
</p>

## 架构总览

```
iPhone · Android ──HTTPS, 固定证书────────────▶ ┐
Mac 应用 ─────────HTTP, 127.0.0.1─────────────▶ agentswitchd ──▶ 六大原生 CLI（不干扰外部终端）
其他 Mac / Linux CLI ◀── 双向配对 ────────────▶ ┘   ├─ 持久化终端（pty-hold）与多 Profile 隔离
                                                    ├─ 跨节点联邦 Channels、Dispatch 与密码本
                                                    ├─ secret-gate 实时脱敏网关
                                                    └─ 共享浏览器、Clash 与网页控制台
```

已配对的移动端与远端节点仅可访问明确白名单路由（`packages/daemon/src/remote/routes.ts`）。

## 包结构

| 目录 | 说明 |
|---|---|
| `packages/daemon` | TypeScript 后台服务（`agentswitchd`）、CLI `bin/agentswitch` 与终端 TUI（`agentswitch config`） |
| `packages/mac-app` | macOS 应用（SwiftUI，macOS 14+），内置 Node、Python、Daemon 与 `secret-gate` |
| `packages/ios-app` | iPhone 应用（SwiftUI，iOS 17+） |
| `packages/android-app` | Android 应用（Kotlin、Jetpack Compose，Android 10+） |
| `packages/secret-gate` | Python 模型流量实时脱敏网关与浏览器凭据填充网关 |
| `packages/linux` | Linux CLI 无头节点运行时与安装器（`x86_64` / `aarch64`，`systemd` 用户服务） |

## 安装、构建与测试

### Linux CLI 快速安装（无需克隆仓库）

```bash
curl -fLO https://github.com/l0tk3/AgentSwitch/releases/latest/download/agentswitch-install.sh
bash agentswitch-install.sh          # 安装最新正式版并启动 systemd 用户服务
agentswitch doctor                   # 检查环境与已登录的 Agent CLI
agentswitch config                   # 打开全屏终端 TUI 设置界面
agentswitch pair                     # 输出配对二维码（手机）与链接（Mac / 其他节点）
```

### 从源码构建与测试

源码构建需 Apple Silicon Mac、macOS 14+、Xcode 与 [xcodegen](https://github.com/yonaskolb/XcodeGen)；Android 端需 JDK 17 与 Android SDK。

```bash
# 构建
cd packages/mac-app && scripts/build-app.sh                  # → build/AgentSwitch.app
cd packages/ios-app && scripts/build-sim.sh                  # iOS 模拟器
cd packages/ios-app && TEAM=<team ID> scripts/install-device.sh
cd packages/android-app && ./gradlew :app:assembleRelease    # → app/build/outputs/apk/release/
packages/linux/scripts/install.sh                            # 从源码构建并安装 Linux CLI 节点

# 测试（全部隔离，不调用真实模型 API）
cd packages/daemon      && npm install && npm test
cd packages/mac-app     && swift test
cd packages/ios-app     && swift test
cd packages/android-app && ./gradlew :kit:test :app:testDebugUnitTest
cd packages/secret-gate && .venv/bin/pytest
```

预览图均基于中性合成数据离线渲染：Mac `-designPreview <dir>`，iPhone `-uiDemo YES -uiDemoScreen <name>`，Android `--ez uiDemo true --es uiDemoScreen <name>`。

## 发布与文档

版本号统一维护在 `VERSION`，由 `node packages/daemon/scripts/check-version.mjs` 校验全仓一致。CI（`.github/workflows/ci.yml`）在每次推送运行全量测试与构建；推送 `vX.Y.Z` tag 自动发布 GitHub Release（`-beta.N` 标记为预发布），包含已签名并经 Apple 公证的 Apple Silicon Mac ZIP、Linux `x86_64` / `aarch64` 运行包、`agentswitch-install.sh` 与 `SHA256SUMS.txt`。

详细设计文档见 `docs/`（索引见 `CLAUDE.md`，建议从 `docs/design-v0.md` 读起）。
