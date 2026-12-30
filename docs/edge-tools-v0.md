# 端侧工具与插件抽象层（Edge Capability Layer）v0

草案 · 2026-12-30 · 基线 `v1.7.8`（`7c1726a1`）· 关联调研：`AgentSwitch-iPhone-LAN-6583.md`

---

## §0 背景、范围与验收标准

AgentSwitch 当前已打通多台 Mac / Linux 节点的网状互联（`docs/mesh-v0.md`）以及 iPhone / Android 移动客户端对节点的远程控制（`docs/app-v0.md`），但**手机仍是纯 UI 遥控器，PC 端也缺少统一可扩展的端侧工具抽象**：

- 现有暴露给 Agent 的内置能力（`room_*`、`browser_*`、`passwords`/`password_code`）均以专属路由与硬编码 MCP 桥实现；
- 若要开放 iPhone / Android 的现场局域网能力（如诊断、受控内网 HTTP/WS、日志回传），或扩展 Mac / Linux 本机端侧工具（快捷指令、剪贴板、系统探测、跨机内网探测），乃至未来接入第三方硬件/业务插件，按功能逐一硬编码会迅速失控（审批分散、权限语义漂移、工具数量撑爆模型上下文）。

本设计定义一个**跨设备、可插件化的统一端侧能力层（Edge Capability Layer）**：把本机 PC、远端配对节点、配对手机（iPhone / Android）及未来本地插件全部统一为同构的 **Capability Provider**，共享同一套能力声明、任务状态机、安全审批闸门、脱敏审计与极简 MCP 入口。

### 通用性验收标准

1. **换服务不改端侧包**：固定 iPhone / Android / Mac 客户端二进制，接入一个端侧从未专门适配过的内网或现场服务；只要通信方式、认证模型与允许动作已在能力层受支持，只调整桌面 Agent 的解析与业务规则即可完成任务。
2. **加设备与加插件不改核心路由**：新增一种设备平台（如 Android / Linux 嵌入式节点）或一个本地插件，只需实现统一 `EdgeProvider` 协议并声明 `CapabilityManifest`，即可自动复用 Daemon 的路由、审批、取消、脱敏、审计与 MCP 暴露，不新增硬编码业务路由。
3. **不破坏现有安全与外部终端边界**：不修改用户全局 CLI 配置（复用现有 `terminals/roomKitClient.ts` stdio 桥），不弱化 `packages/secret-gate/BOUNDARY.md` 定义的凭据隔离与脱敏承诺。

---

## §1 总体架构与四层抽象

```
Six Agent CLIs (Claude Code / Codex / OpenCode / pi / Grok / agy)
        │  stdio MCP (existing roomKitClient.ts + per-terminal hook token)
        ▼
┌──────────────────────────────────────────────────────────────────────┐
│  Layer 4 · Agent MCP Bridge (edge_list / edge_describe /             │
│            edge_invoke / edge_job)                                   │
├──────────────────────────────────────────────────────────────────────┤
│  Layer 3 · Edge Engine (Daemon)                                      │
│            EdgeRegistry · Policy & Approval Gate · EdgeJobQueue      │
│            Redactor & Audit (SQLite: edge_grants / edge_jobs / audit)│
├──────────────────────────────────────────────────────────────────────┤
│  Layer 2 · Capability Manifest (declarative id, schema, risk, TTL)   │
├──────────────────────────────────────────────────────────────────────┤
│  Layer 1 · Unified EdgeProvider Transport                            │
│    ├─ local        本机 Mac / Linux 内置 Provider（进程内调用）       │
│    ├─ mesh-peer    已配对 PC 节点（正向 pinned-cert HTTPS 转发）      │
│    ├─ reverse-sse  iPhone / Android（反向 SSE 下发 + APNs 唤醒 + POST）│
│    └─ plugin       本地受控插件进程（stdio / 0600 Unix Socket RPC）   │
└──────────────────────────────────────────────────────────────────────┘
```

### 1.1 Layer 1：统一执行端（`EdgeProvider`）

所有执行端在 Daemon 内注册为统一的 `EdgeProvider` 记录，上层调度与 MCP 桥不感知其底层传输方向：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `providerId` | `string` | 全局唯一且稳定的执行端标识：`local`、`node:<nodeId>`、`device:<deviceId>`、`plugin:<nodeId>:<pluginId>` |
| `kind` | `"local" \| "node" \| "mobile" \| "plugin"` | 执行端大类 |
| `platform` | `"macos" \| "linux" \| "ios" \| "android" \| "plugin"` | 实际运行平台 |
| `name` | `string` | 面向用户的可读名称（来自 `nodes.self().name`、`Device.name` 或插件清单） |
| `transport` | `"inproc" \| "mesh_https" \| "reverse_sse" \| "local_rpc"` | 通信方式 |
| `availability` | `ProviderHealth` | 三路独立健康态（见 §1.3），绝不把「上次在线」当成「当前可执行」 |
| `capabilities` | `CapabilityManifest[]` | 当前版本声明的完整能力清单 |
| `manifestHash` | `string` | 清单 SHA-256，变更时向终端推送 MCP `notifications/tools/list_changed` 或刷新缓存 |

**为什么移动端必须采用反向控制通道（`reverse_sse`）？**

现有 AgentSwitch 协议（`packages/daemon/src/remote/app.ts` + `packages/ios-app/.../PinnedSessionTransport.swift` + `packages/android-app/.../HTTPTransport.kt`）全部是 **Phone → Daemon 单向出站连接**，手机没有固定监听端口，也无法绕过 NAT / 蜂窝网络被桌面主动拨号。因此移动端 Provider 复用现有双向认证固定证书 HTTPS 连接：

1. 手机前台上线后调用 `POST /edge/providers/register` 上报本机能力清单与三路链路状态；
2. 手机建立长连 `GET /edge/stream`（复用现有 SSE 心跳与断线重连策略，`30s` 静默超时、`10s` 心跳）接收 Daemon 下发的任务指令与取消信号；
3. 若目标手机当前处于后台/未连 SSE，Daemon 可通过现有推送通道（`packages/daemon/src/push/pusher.ts`）发送一条需用户点开前台确认的唤醒通知（仅携带脱敏任务摘要与 `jobId`，不含敏感参数），用户切到前台后由 App 拉取待确认任务；
4. 手机在审批、进度变更、完成或失败时通过 `POST /edge/jobs/:id/{approval,progress,result}` 幂等回传。

对 Android，可复用现有 `FollowService.kt` 前台服务支撑受控短时任务；对 iOS，首版严格遵循前台执行与 `BGContinuedProcessingTask`（iOS 26+，需用户前台发起并持续上报真实完成进度），不假设锁屏常驻。

### 1.2 Layer 2：自描述能力清单（`CapabilityManifest`）

每个内置能力或插件能力必须以声明式清单注册，Daemon 据此自动完成参数校验、风险分级、审批文案生成与文档暴露：

```json
{
  "id": "mobile.net.http",
  "version": "1",
  "title": "Scoped HTTP Request",
  "summary": "Perform one authorized HTTP(S) request to a user-approved LAN service.",
  "risk": "scoped_read",
  "modes": ["oneshot"],
  "cancelable": true,
  "supportsStream": false,
  "targetSpec": {
    "required": true,
    "kind": "origin",
    "identityPinning": ["tls_sha256", "service_id"]
  },
  "authModes": ["none", "vault_bearer", "vault_basic"],
  "limits": {
    "maxTimeoutSec": 30,
    "maxRequestBytes": 65536,
    "maxResponseBytes": 524288
  },
  "paramsSchema": { "...JSON Schema Draft 2020-12..." },
  "resultSchema": { "...JSON Schema Draft 2020-12..." },
  "approvalTemplate": {
    "action": "Send {{method}} request to {{target.origin}}{{path}}",
    "fields": ["target.origin", "method", "path", "authMode", "ttlSec"]
  }
}
```

**命名空间约定**：

- `pc.*`：Mac / Linux 通用 PC 端侧能力（如 `pc.system.info`、`pc.net.diag`、`pc.net.http`、`pc.clipboard.read`、`pc.mac.shortcuts`）；
- `mobile.*`：iPhone / Android 同构移动能力（如 `mobile.net.path`、`mobile.net.diag`、`mobile.net.http`、`mobile.net.subscribe`、`mobile.file.transfer`）；
- `plugin.<vendor>.<name>`：外部或用户自装本地插件能力（严禁抢占 `pc.*`、`mobile.*`、`system.*` 保留前缀）。

### 1.3 Layer 3：任务状态机、三路状态与送达分离

#### 三路独立健康态（承接现场网络调研）

无论 PC 还是手机，任务详情与 `edge_list` 均分开回报三项状态，禁止混为一谈：

| 状态项 | 判定依据 | 禁止的误判 |
| --- | --- | --- |
| `backhaulReady` | Provider 与 Daemon 间的认证链路近期完成有效应答（SSE 心跳或正向 `/healthz`） | 仅凭有蜂窝/Wi-Fi 图标就认为回程可达 |
| `executorReady` | Provider 处于可接单态（手机前台或受控活动态、插件进程存活、必要系统权限已授予） | 凭锁屏 Live Activity 或上次在线时间认为可执行 |
| `targetReachable` | 选定现场目标完成最近一次身份核验并给出有效协议响应（可选，仅目标型能力） | 仅凭在同一 Wi-Fi 或 Bonjour 列表非空认定目标可用 |

#### `EdgeJob` 状态机（严格分离「执行态」与「送达态」）

```
pending_approval ──(denied / approval expired)──▶ denied / expired
       │ (approved on target device)
       ▼
    queued ──(dispatched & acked)──▶ accepted ──▶ running
                                                    ├──▶ succeeded
                                                    ├──▶ failed
                                                    ├──▶ canceled
                                                    └──▶ interrupted (suspend / link drop)
```

- **幂等键与防盲目重做**：每次调用带不可变 `jobId` 与 `idempotencyKey`。Daemon 与执行端分别记录：
  - `executionState`：现场真实执行阶段 + `lastCompletedStep`（最后已确认完成步）；
  - `deliveryState`：`pending` / `delivered` / `acked`（结果是否已回传并入库）。
- **恢复规则**：若现场已执行完成（`executionState = succeeded`）但回程断线导致 `deliveryState = pending`，手机恢复连接后**只补交已缓存结果，绝不重新执行**；若因挂起/断网导致结果未知（`interrupted`），明确标记未知并交由调用方或用户先查状态，对 `mutating` 操作禁止自动重试。

### 1.4 Layer 4：极简 Agent MCP 入口（挂入现有 `roomKitClient.ts`）

AgentSwitch 已通过 `packages/daemon/src/terminals/roomKitClient.ts` 为全部六大 CLI（Claude Code、Codex、OpenCode、pi、Grok、Antigravity）提供统一 stdio MCP 桥，按每个终端独立签发的 `AGENTSWITCH_TERMINAL_HOOK_TOKEN` 鉴权（无需改外部终端配置）。

若把所有设备与插件的几十个能力直接平铺成几十个 MCP tool，会迅速撑爆模型上下文并降低工具选择准确率。因此对模型只暴露 **4 个稳定元工具**（仅在至少存在 1 个启用中的 Edge Provider 时列出，零额外噪声）：

| MCP 工具 | 用途 | 关键参数 |
| --- | --- | --- |
| `edge_list` | 列出当前节点及配对设备/插件的在线状态、三路健康态与能力摘要（不含完整 Schema） | `kind?`, `platform?`, `namespace?` |
| `edge_describe` | 按需获取指定 `providerId` + `capabilityId` 的完整 `paramsSchema`、限制与风险等级 | `providerId`, `capabilityId` |
| `edge_invoke` | 向**显式指定**的 `providerId` 发起一次端侧调用，同步等待短任务完成或返回 `jobId` | `providerId`, `capabilityId`, `target?`, `params`, `timeoutSec?`, `idempotencyKey`, `waitSec?` |
| `edge_job` | 查询进行中任务进度、读取分片结果，或请求取消任务 | `jobId`, `action: "status" \| "cancel"` |

**调用归属绑定**：Daemon 从 `AGENTSWITCH_TERMINAL_HOOK_TOKEN` 解析真实发起方 `requester`（`terminalId`、所属 `profile`、若处于群聊则关联 `roomId` 与 `seat.handle`），**不信任模型在参数里自报身份**。结果仅返回给原发起会话；若在群聊中触发，默认只回传脱敏摘要，不把配对材料或原始抓包直接广播给全群。

---

## §2 安全模型、防 SSRF 与插件信任边界

将手机或远程 PC 暴露为模型可调的端侧执行器，本质上赋予了 Agent **从用户受信任设备向内网、本机系统与外设发起操作的能力**。安全边界必须由 **Daemon 策略引擎 + 执行端本地校验** 双重强制，绝不依赖提示词或模型自律。

### 2.1 强制调用与选机规则

1. **禁止隐式选机**：`edge_invoke` 必须显式给出 `providerId`，Daemon 严禁按「最近活跃手机」「最后发言设备」或「唯一在线节点」代填目标设备。
2. **禁止默认放开手机角色**：现有 `DeviceStore` 已区分 `role: "node" | "phone"`（`packages/daemon/src/remote/deviceStore.ts:10`）。只有用户在设备设置中显式开启「允许作为端侧执行器（Edge Executor）」开关的已配对设备，才允许注册 Provider 并接收任务。
3. **跨节点转发尊重节点主权**：节点 A 的 Agent 调用节点 B（或连在节点 B 上的插件）时，审批与范围限制由**实际执行所在节点 B** 校验与落盘，节点 A 不能越权关闭节点 B 的审批。

### 2.2 三级风险分级与前台审批闸门

复用现有 `TerminalPermissionCard` 交互样式（遵循 `docs/design-rules.md` 与 `docs/ui-v0.md` §7），但**审批动作必须在执行设备或拥有者前台完成**：

| 风险级别 | 定义 | 默认审批策略 | 可授权范围（`edge_grants`） |
| --- | --- | --- | --- |
| `observe` | 纯本机状态元信息（如链路类型、硬件摘要、已声明服务列表），不访问外部目标、不读用户私密内容 | 需开启该能力总开关；可配置免单次确认 | 按 `providerId + capabilityId` |
| `scoped_read` | 对指定外部/内网目标执行经协议语义确认的只读操作（如 `GET`/`HEAD`、`net.diag`、受控只读订阅） | 首次访问新目标必弹前台审批卡，展示目标地址、身份指纹、允许方法、有效期 | 绑定 `providerId + capabilityId + targetOrigin + targetIdentity + methods + expiresAt` |
| `mutating` | 任何有副作用操作（写请求 `POST/PUT/DELETE`、写剪贴板、触发快捷指令、设备控制）或无法验证只读性的通道 | **默认每次前台确认**；仅允许用户显式勾选短窗复用（如 10 分钟同目标同动作） | 同上 + 强制短 TTL，重启/换网即失效 |

**两条硬性安全铁律**：

- **只读承诺必须可验证**：若某传输层只盲转发加密字节流（如裸 TCP 隧道），执行端无法验证协议动作是否只读，**禁止标为 `scoped_read`**，必须按 `mutating` 处理，或要求目标服务端提供只读凭据。
- **同 IP 换现场防串权**：两处局域网可能共用 `192.168.1.1` / `10.0.0.1`。授权记录强制绑定目标身份（HTTPS 证书 SHA-256 指纹，或应用层核验的稳定服务 ID）；一旦执行端检测到**换网、重连、证书变更或身份不符**，立即吊销/暂停现有授权并要求用户重新确认，绝不沿用旧授权。

### 2.3 防 SSRF 与网络执行端红线

所有网络类能力（`pc.net.*`、`mobile.net.*`）在执行端本地必须强制实施（与 `packages/secret-gate/BOUNDARY.md` 同级严格）：

1. **禁止访问 AgentSwitch 自身端口与本机敏感回环**：拒绝目标命中当前节点及已知配对节点的 Daemon 本地端口（`4711`）、OpenCode 端口（`4712`）、远程监听端口（`4713`）、`secret-gate` 端口（`8080`）及本机 Unix Socket。
2. **禁止自动跟随未授权重定向**：默认关闭 HTTP 自动重定向（对齐 `CertificatePin.swift` 与 `HTTPTransport.kt`）；若收到 `3xx`，仅返回状态码与脱敏后的 `Location` host，跨 `origin` 或跨协议跳转必须由调用方重新发起并重新过授权校验。
3. **协议与端口白名单**：HTTP 能力仅允许 `http://` 与 `https://`，一律拒绝 `file://`、`data:`、`javascript:`、`gopher:`、`agentswitch://` 等 scheme；非标准/特权端口须在审批卡高亮展示。
4. **硬上限与失败即扣下（Fail-Closed）**：单次请求体、响应体、订阅时长、事件条数、文件大小均受 `Manifest.limits` 与 Daemon 全局硬顶双重约束；超限或脱敏器报错时整段扣下并返回明确原因，绝不截断后原样放行可能被切开的密文。

### 2.4 凭据注入与响应脱敏（对齐 `secret-gate`）

- 目标服务需要 Bearer Token / Basic Auth / Cookie 时，复用现有 `Password Vault`（`packages/daemon/src/vault/passwords.ts`）与 `secret-gate` 密文绑定模型（`enc:v1:` 绑定精确 `host:port` 与用途）：
  - **PC 端**：经 `secret-gate` 本地网关或受控 `secret_http` 注入，响应经 `redact.Redactor` 脱敏后再交回模型；
  - **移动端**：优先使用目标服务签发给手机本机的受限只读凭据（存 Keychain `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` / Android Keystore AES-256-GCM，锁屏不可读时明确暂停并提示解锁），绝不把明文密码塞进任务参数或聊天流；若需桌面 Vault 下发，仅限用户审批的短效受限范围，且响应回到 Daemon 后统一过 `Redactor` 再返回 Agent。
- 审计日志（`edge_audit`）只记录 `jobId`、`requester`、`providerId`、`capabilityId`、目标 `origin`、耗时、结果码与拒绝原因，**永不记录请求头 Authorization、Cookie 或明文响应体**。

### 2.5 插件安全边界（Plugin Sandbox）

本地插件面向未来用户或团队自扩展，必须遵循最小权限与显式信任原则（对齐 `docs/gate-service-v0.md` 与 `addons` 安装模型）：

1. **显式安装与完整性校验**：插件只能由用户在设置或 CLI（`agentswitch plugins add`）显式启用，不允许 Agent 自行注册、修改或加载插件；启动前校验可执行入口与 `manifest.json` 权限（必须归当前用户所有、非 group/world writable）及记录的 SHA-256，篡改即拒绝启动。
2. **权限声明上限（Capability Ceiling）**：插件安装时用户批准其允许的能力命名空间与最高风险级；插件运行时若试图上报未批准的新 `capabilityId` 或把 `mutating` 降报为 `observe`（对网络/写类型由 Daemon 规则强制兜底），直接拒绝注册。
3. **进程环境与故障隔离**：启动插件子进程时剥离 `AGENTSWITCH_LOCAL_TOKEN`、`AGENTSWITCH_TERMINAL_HOOK_TOKEN`、代理凭据及网关私钥路径；插件仅通过独立 stdio/0600 socket 通信；超时强杀、崩溃熔断（连续崩溃自动禁用），绝不阻塞或拖垮 Daemon 主进程。

---

## §3 首期内置能力蓝图（PC 端侧 + 移动端）

遵循「先做高价值、跨场景、零特批审批障碍的通用能力」原则，将能力拆为 PC 端与移动端两套对称内置 Provider，均跑在同一套 `EdgeProvider` 契约之上。

### 3.1 PC 端侧内置 Provider（Mac & Linux）

PC 端除了复用终端命令行外，跨节点协同与桌面系统能力此前缺少受控、可审计、跨平台统一接口。首期与二期规划如下：

| 能力 ID | 适用平台 | 风险级 | 能力说明 | 分期 |
| --- | --- | --- | --- | --- |
| `pc.system.info` | Mac / Linux | `observe` | 返回脱敏后的本机概览：OS/架构、网络接口与私网段、磁盘余量、关键运行时健康态（不泄露环境变量与私密路径） | Phase 1 |
| `pc.net.diag` | Mac / Linux | `scoped_read` | 从指定节点所在网络做 DNS 解析、TCP 建连、TLS 证书指纹与分阶段耗时诊断（跨机房/跨网段排障极实用） | Phase 1 |
| `pc.net.http` | Mac / Linux | `scoped_read` / `mutating` | 从指定节点发起受控 HTTP(S) 请求（如让公司内网 Linux 节点或另一台 Mac 查所在网段内部 API），遵循 §2.3 防 SSRF 与 §2.4 凭据脱敏 | Phase 1 |
| `pc.clipboard.read` / `write` | Mac（Linux 可选） | `scoped_read` / `mutating` | 带显式确认的本机/跨机剪贴板读取或写入（读结果走脱敏检查） | Phase 2 |
| `pc.mac.shortcuts` | Mac | `mutating` | 仅限用户白名单内的 macOS Shortcuts 快捷指令触发（枚举白名单只读，执行须审批） | Phase 2 |
| `pc.mac.notify` | Mac | `observe` | 向指定 Mac 发送系统通知（带来源会话标识，支持限流） | Phase 2 |
| `pc.capture.screen` | Mac | `scoped_read` | 带显式前台确认的受控窗口/屏幕截图（仅用于非浏览器桌面调试，网页继续强制走共享浏览器） | Phase 2 |

> **说明**：涉及文件读写、终端执行、共享浏览器的场景继续走现有成熟专有子系统（`files-v0.md`、`terminal-v0.md`、`browser-v0.md`），不重复造轮子。

### 3.2 移动端内置 Provider（iPhone & Android 同构契约）

承接 `AgentSwitch-iPhone-LAN-6583.md` 的七类行为拆解，结合 Apple 审核与后台限制做务实裁剪，且 **iPhone 与 Android 共用同一套能力 ID 与 Schema**：

| 能力 ID | 风险级 | 能力说明与平台边界 | 分期 |
| --- | --- | --- | --- |
| `mobile.net.path` | `observe` | 上报 `NWPath` / `ConnectivityManager` 候选接口类型、变化时间、以及两条链路（AS 回程与最近现场探针）的各自状态；明确标注接口类型不等于每包出口 | Phase 1 |
| `mobile.net.diag` | `scoped_read` | 对用户指定地址（或有限已声明 Bonjour 类型，保留手动输入入口）分阶段回报 DNS、TCP、TLS 证书指纹与 HTTP 响应耗时；连接复用时缺失握手不填 0 | Phase 1 |
| `mobile.net.http` | `scoped_read` / `mutating` | 对已授权现场服务执行单次 HTTP(S) 请求，返回约定字段或受限体积二进制（如设备状态 JSON / 静态抓拍）；禁用跨 host 自动重定向；目标证书/身份变化立即暂停重审 | Phase 1 |
| `mobile.net.subscribe` | `scoped_read` | 限时（如 ≤120s）WebSocket / SSE 事件订阅，按真实完成事件数上报进度，受最大条数与带宽上限约束；App 挂起/断网明确标 `interrupted` | Phase 2 |
| `mobile.file.transfer` | `scoped_read` | 拉取现场服务日志片段或受限大小文件，或上传用户显式选定的媒体片段，支持进度、取消与 SHA-256 完整性校验 | Phase 2 |
| `mobile.job.offline_bundle` | `scoped_read` / `mutating` | 针对**无互联网设备热点**（连上热点后 AS 回程可能断开）：桌面提前下发经用户批准的有限步骤只读/诊断任务包 → 手机切热点本地执行 → 恢复联网后回交结果 | Phase 2 |

**明确首版不做项（避免陷入审核与不可靠深坑）**：

- 需要 Apple 专项审批的 `com.apple.developer.networking.multicast`（任意 Bonjour 浏览、IP 广播/组播）与周边 Wi-Fi 扫描；
- 依赖锁屏常驻的入站 `NWListener` 回调监听（普通 iOS App 挂起即失效，若真需全天候现场守候应部署轻量 Linux 节点）；
- 裸 TCP/UDP 任意字节隧道转发。

---

## §4 插件扩展协议（Plugin Provider v0）

为支撑后期接入自定义 PC 工具、企业内网适配器或专用外设驱动，定义轻量、语言无关的 **Plugin Provider v0** 协议（Phase 3 开放给第三方，Phase 1 起 Daemon 内部 Provider 接口即按此契约建模，避免后期重写）。

### 4.1 目录布局与声明文件

```
$AGENTSWITCH_HOME/plugins/
  registry.json                  # 用户已批准插件列表、开关、SHA-256 与权限上限（0600）
  <plugin-id>/
    manifest.json                # 插件元数据、入口命令、能力清单与所需权限声明
    bin/<entry>                  # 可执行文件（或解释脚本）
```

`manifest.json` 核心字段：

```json
{
  "schemaVersion": 1,
  "id": "acme.lab-bench",
  "name": "Lab Bench Probe",
  "version": "0.1.0",
  "transport": "stdio",
  "command": ["./bin/lab-bench-plugin"],
  "maxRisk": "scoped_read",
  "capabilities": [
    {
      "id": "plugin.acme.lab_read",
      "version": "1",
      "title": "Read Lab Instrument Status",
      "risk": "scoped_read",
      "cancelable": true,
      "paramsSchema": { "type": "object", "properties": { "unit": { "type": "string" } }, "required": ["unit"] },
      "resultSchema": { "type": "object" }
    }
  ]
}
```

### 4.2 进程间 JSON-RPC 2.0 协议

采用换行分隔 JSON-RPC 2.0（NDJSON）经 `stdio`（或 `0600` Unix Domain Socket，适用于常驻守护型插件）：

| 方向 | 方法 | 说明 |
| --- | --- | --- |
| Daemon → Plugin | `initialize` | 传递协议版本、插件工作目录（独立 `0700` 临时目录）、日志级别；Plugin 返回自身 `manifest` 供比对 |
| Daemon → Plugin | `health/ping` | 周期探活，返回 `executorReady` 与可选子资源状态 |
| Daemon → Plugin | `job/start` | 传入 `jobId`、`capabilityId`、已校验通过的 `params`、`deadlineMs`、以及经 Daemon 授权的只读范围信息（不含未授权凭据） |
| Plugin → Daemon | `job/progress` | 上报 `step`、`completed`、`total`、`message`（供 UI 展示与超时续期参考） |
| Daemon → Plugin | `job/cancel` | 通知取消指定 `jobId`；宽限期（默认 5s）未收敛则记录 `canceled` 并必要时重启插件进程 |
| Plugin → Daemon | `job/complete` | 返回 `ok: true, result` 或 `ok: false, error: { code, message, retryable }`；Daemon 统一过体积校验与 `Redactor` 后再落库与回传 |
| Daemon → Plugin | `shutdown` | 优雅退出 |

### 4.3 跨节点插件透传（与现有 Mesh 融合）

若插件安装在远端节点 B（如机房 Linux 服务器或实验室 Mac），只需注册到节点 B 自己的 `EdgeRegistry`；节点 A 经现有双向认证节点网状协议（`nodes/dial.ts`）聚合远端节点已开放的 Provider 摘要（`providerId = "plugin:<nodeB>:<pluginId>"`），调用时经节点 B 的审批与安全策略执行，无需在每台客户端重复安装插件。

---

## §5 现有模块对接与数据模型

### 5.1 仓库模块锚点与增量改动点

| 模块 | 现有文件 | 增量职责 |
| --- | --- | --- |
| Daemon 核心 | 新增 `packages/daemon/src/edge/`（`types.ts`、`registry.ts`、`policy.ts`、`jobs.ts`、`store.ts`、`pcProvider.ts`、`pluginHost.ts`） | Provider 注册表、三路状态、授权与审批判定、`EdgeJob` 状态机、PC 内置能力与后续插件宿主 |
| Daemon HTTP 与远程白名单 | `packages/daemon/src/api/edge.ts`、`packages/daemon/src/remote/routes.ts`、`packages/daemon/src/remote/app.ts` | 新增 `/edge/providers`、`/edge/providers/register`、`/edge/stream`、`/edge/jobs`、`/edge/jobs/:id/{approval,progress,result,cancel}`、`/edge/grants`；远程白名单严格按 `Device.role` 校验（手机仅可注册自身 `device:<caller.deviceId>` 并读写归属自身 `jobId`，绝不跨设备越权） |
| Daemon 推送唤醒 | `packages/daemon/src/push/pusher.ts` | 复用现有推送渠道，在手机离线/后台且任务需前台确认时下发轻量唤醒通知 |
| Agent MCP 桥 | `packages/daemon/src/terminals/roomKitClient.ts`、`packages/daemon/src/api/terminals.ts` | 在现有终端 MCP 桥内并列暴露 `edge_list`/`edge_describe`/`edge_invoke`/`edge_job`，共用 `AGENTSWITCH_TERMINAL_HOOK_TOKEN` 绑定真实发起终端与群聊归属 |
| 凭据与安全边界 | `packages/daemon/src/vault/passwords.ts`、`packages/secret-gate/BOUNDARY.md` | 复用密文绑定与 `Redactor`；落地 Phase 1 时同步把 `edge` 入口写入 `BOUNDARY.md` 与对应测试 |
| Mac 客户端 | `packages/mac-app/Sources/AgentSwitchMac/` | 设置页增加 `Edge Tools`（本机 PC 能力开关、已配对执行器列表、活跃授权 `edge_grants` 一键撤销）；前台审批弹窗复用 `TerminalApprovalCard` 体系（严格遵循 `docs/design-rules.md`） |
| iOS 客户端 | `packages/ios-app/Sources/AgentSwitchKit/Edge/`、`App/Sources/Edge/`、`App/Info.plist` | 新增独立现场网络模块（**严格与 `EndpointSelector`/`CertificatePin` 的 AS 节点连接隔离**），实现 `EdgeProviderClient`（注册 + SSE 收单 + 本地能力执行 + 审批卡 + Keychain 锁屏感知） |
| Android 客户端 | `packages/android-app/kit/.../edge/`、`app/.../edge/` | 与 iOS `AgentSwitchKit/Edge` 逐文件同构移植，复用 `FollowService.kt` 支撑受控任务与审批通知 |

### 5.2 SQLite 数据表草案（置于现有 `agentswitch.db`）

```sql
-- 用户授予端侧执行器的范围化权限（重启保留，换网/指纹变化由执行端校验触发失效）
CREATE TABLE IF NOT EXISTS edge_grants (
  id TEXT PRIMARY KEY,
  provider_id TEXT NOT NULL,
  capability_id TEXT NOT NULL,
  target_origin TEXT,              -- 如 https://192.168.1.50:8123，observe 类可为 NULL
  target_identity TEXT,            -- 如 tls_sha256:<hex> 或 service_id:<id>
  allowed_methods TEXT,            -- JSON 数组，如 ["GET","HEAD"]
  max_risk TEXT NOT NULL,          -- observe | scoped_read | mutating
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  revoked_at INTEGER
);

-- 端侧任务主表（严格分离 execution_state 与 delivery_state）
CREATE TABLE IF NOT EXISTS edge_jobs (
  id TEXT PRIMARY KEY,
  idempotency_key TEXT NOT NULL UNIQUE,
  provider_id TEXT NOT NULL,
  capability_id TEXT NOT NULL,
  requester_terminal_id TEXT NOT NULL,
  requester_room_id TEXT,
  requester_handle TEXT,
  target_origin TEXT,
  params_digest TEXT NOT NULL,     -- 参数摘要，不落敏感明文
  execution_state TEXT NOT NULL,   -- pending_approval|queued|accepted|running|succeeded|failed|denied|canceled|expired|interrupted
  delivery_state TEXT NOT NULL,    -- pending|delivered|acked
  last_completed_step TEXT,
  result_summary TEXT,             -- 脱敏后摘要或受限结果引用
  error_code TEXT,
  error_message TEXT,              -- 脱敏后错误说明
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  deadline_at INTEGER NOT NULL
);

-- 不可变审计日志（零明文凭据）
CREATE TABLE IF NOT EXISTS edge_audit (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts INTEGER NOT NULL,
  job_id TEXT,
  actor TEXT NOT NULL,             -- terminal:<id> | user | device:<id> | plugin:<id>
  event TEXT NOT NULL,             -- invoked|approved|denied|grant_revoked|completed|failed|withheld|policy_blocked
  provider_id TEXT NOT NULL,
  capability_id TEXT NOT NULL,
  target_origin TEXT,
  detail TEXT                      -- 仅脱敏短说明/错误码
);
```

---

## §6 分期实施路线与验收矩阵

### 6.1 分期路线

| 阶段 | 核心交付 | 退出门禁 |
| --- | --- | --- |
| **Phase 0（当前）** | 完成本设计文档 `docs/edge-tools-v0.md` 并经多方（架构、安全、iOS/现场网络）Review 冻结接口契约 | 消除全部架构与安全阻塞项，合入 `main` |
| **Phase 1（骨架 + 最小闭环）** | ① Daemon `src/edge/` + `/edge/*` 路由 + `roomKitClient.ts` 4 元工具；② PC 内置 Provider（`pc.system.info`、`pc.net.diag`、`pc.net.http`）与 Mac 设置/审批 UI；③ iOS & Android 内置 Provider（`mobile.net.path`、`mobile.net.diag`、`mobile.net.http`）与手机前台审批卡；④ 同步更新 `BOUNDARY.md` | 固定手机构建完成两个不同受控服务验收 + 双手机隔离 + 全套防 SSRF / 脱敏 / 取消单测全绿 |
| **Phase 2（增强交互与 PC 特色能力）** | ① 移动端 `mobile.net.subscribe`（限时 WS/SSE）、`mobile.file.transfer`、`mobile.job.offline_bundle`（无外网热点任务包）；② Mac `pc.mac.shortcuts`、`pc.clipboard.*`、`pc.mac.notify`、`pc.capture.screen`；③ 跨节点 `mesh-peer` Provider 聚合 | 真机换网/锁屏恢复/离线热点批处理与 Mac 快捷指令白名单实测通过 |
| **Phase 3（开放本地插件生态）** | `PluginHost`（JSON-RPC over stdio / 0600 socket）、`agentswitch plugins` CLI 与设置管理页、跨节点插件透传与插件 SDK 示例 | 恶意/越权/篡改/崩溃插件隔离测试全绿 |

### 6.2 Phase 1 综合验收矩阵

| 类别 | 验收场景 | 通过标准 |
| --- | --- | --- |
| **通用性** | 固定 iOS/Android 构建，接入两个数据格式完全不同的受控 HTTP 服务 | 仅改桌面 Agent 解析规则即可跑通，移动端零代码改动 |
| **多设备隔离** | 两台手机 + 一台远端 Linux 节点同时在线并处于同一 Channel | 必须显式指定 `providerId`；A 手机审批/执行与 B 手机完全隔离；结果仅回到指定发起会话 |
| **安全与防 SSRF** | 尝试访问 `127.0.0.1:4711/4713/8080`、`file://`、跨 host `302` 重定向、未授权 `POST`、超 512KB 响应、回包回显密码 | 全部在执行端或网关层硬拒绝/扣下，日志与返回中零明文凭据；`edge_audit` 留痕 |
| **身份漂移防串权** | 在两处局域网复用同一 IP（如 `192.168.1.50`）但目标 TLS 证书不同 | 换网或证书指纹变更后旧 `edge_grants` 立即失效，强制重新弹前台审批 |
| **真机权限与断网恢复** | iOS 首次拒绝/允许本地网络权限、切后台/锁屏、无外网热点+蜂窝、执行完成但回程断线 | 三路状态独立准确；锁屏中断明确标 `interrupted`；已执行未送达任务恢复后仅补交结果、不重复执行副作用操作 |
| **PC 端侧能力** | 通过 `edge_invoke` 调本机与远端节点的 `pc.system.info` / `pc.net.diag` / `pc.net.http` | 权限范围由实际执行节点控制，审批卡与结果脱敏与移动端行为完全一致 |
| **插件契约（Phase 3）** | 篡改插件二进制哈希、上报越权 `capabilityId`、插件无限挂起或崩溃 | 篡改拒绝启动、越权拒绝注册、挂起超时强杀、崩溃触发熔断且不影响 Daemon 其余业务 |
