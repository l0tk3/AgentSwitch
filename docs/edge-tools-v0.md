# 端侧工具与插件抽象层（Edge Capability Layer）v0

草案 v0.2 · 2026-12-30 · 基线 `v1.7.8`（`7c1726a1`）· 关联群聊调研附件：`AgentSwitch-iPhone-LAN-6583.md`（未入仓库 `docs/`）

---

## §0 背景、范围与验收标准

AgentSwitch 当前已打通多台 Mac / Linux 节点的网状互联（`docs/mesh-v0.md`）以及 iPhone / Android 移动客户端对节点的远程控制（`docs/app-v0.md`），但**手机仍是纯 UI 遥控器，PC 端也缺少统一可扩展的端侧工具抽象**：

- 现有暴露给 Agent 的内置能力（`room_*`、`browser_*`、`passwords`/`password_code`）均以专属路由与硬编码 MCP 桥实现；
- 若要开放 iPhone / Android 的现场局域网能力（诊断、受控内网 HTTPS/WS、文件回传），或扩展 Mac / Linux 本机端侧工具（快捷指令、剪贴板、系统探测、跨机内网探测），乃至后期接入第三方硬件/业务插件，按功能逐一硬编码会导致审批语义漂移、安全边界割裂以及工具清单撑爆模型上下文。

本设计定义一个**跨设备、可插件化的统一端侧能力层（Edge Capability Layer）**：把本机 PC、远端配对节点（1-hop）、配对手机（iPhone / Android）及后期本地插件统一为同构的 **Capability Provider**，共享同一套能力声明、任务状态机、安全审批闸门、执行端+服务端双重脱敏审计与极简 4 元工具 MCP 入口。

### 通用性验收标准

1. **换服务不改端侧包**：固定 iPhone / Android / Mac 客户端二进制，接入两个端侧从未专门适配过的受控 HTTPS 服务（不同数据格式）；只要通信方式、认证模型与允许动作已在能力层受支持，只调整桌面 Agent 的解析与业务规则即可完成任务。
2. **加设备与加插件不改核心路由**：新增设备平台或受控本地插件，只需实现统一 `EdgeProvider` 契约并声明 `CapabilityManifest`，即可自动复用 Daemon 的策略判定、审批、取消、脱敏、审计与 MCP 暴露。
3. **不破坏现有安全与外部终端边界**：不修改用户全局 CLI 配置（复用现有 `terminals/roomKitClient.ts` stdio 桥），不弱化 `packages/secret-gate/BOUNDARY.md` 与 `packages/daemon/src/core/protected.ts` 守住的隔离承诺。

---

## §1 总体架构与四层抽象

```
Six Agent CLIs (Claude Code / Codex / OpenCode / pi / Grok / agy)
        │  stdio MCP (existing roomKitClient.ts + per-terminal hook token)
        ▼
┌────────────────────────────────────────────────────────────────────────┐
│  Layer 4 · Agent MCP Bridge (4 static meta-tools:                      │
│            edge_list / edge_describe / edge_invoke / edge_job)         │
├────────────────────────────────────────────────────────────────────────┤
│  Layer 3 · Edge Engine (Daemon: packages/daemon/src/edge/)             │
│            EdgeRegistry · Policy & Approval Gate · EdgeJobQueue        │
│            TS EdgeRedactor & Audit (SQLite + protected edge/results)   │
├────────────────────────────────────────────────────────────────────────┤
│  Layer 2 · Capability Manifest (declarative id, schema, risk, limits)  │
├────────────────────────────────────────────────────────────────────────┤
│  Layer 1 · Unified EdgeProvider Transport                              │
│    ├─ local        本机 Mac / Linux 内置 Provider（进程内调用）         │
│    ├─ mesh-peer    1-hop 已配对 PC 节点（正向 pinned-cert HTTPS）       │
│    ├─ reverse-sse  iPhone / Android（认证 SSE 提醒 + 前台拉单 + POST） │
│    └─ plugin       Phase 3 OS 隔离插件进程（stdio / 0600 socket RPC）  │
└────────────────────────────────────────────────────────────────────────┘
```

### 1.1 Layer 1：统一执行端（`EdgeProvider`）与拓扑边界

所有执行端在 Daemon 内注册为统一的 `EdgeProvider` 记录，上层调度与 MCP 桥不感知其底层传输方向：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `providerId` | `string` | 本节点作用域内唯一且稳定的标识（见下方拓扑规则） |
| `kind` | `"local" \| "node" \| "mobile" \| "plugin"` | 执行端大类 |
| `platform` | `"macos" \| "linux" \| "ios" \| "android" \| "plugin"` | 实际运行平台 |
| `name` | `string` | 可读名称（取自 `nodes.info().name`、`Device.name` 或插件清单） |
| `transport` | `"inproc" \| "mesh_https" \| "reverse_sse" \| "local_rpc"` | 通信方式 |
| `pairingEpoch` | `string` | 节点/设备当前配对代次（重配或撤配即变，旧授权与连接立即作废） |
| `availability` | `ProviderHealth` | 独立三路健康态 + 接新单/续跑资格（见 §1.3） |
| `capabilities` | `CapabilityManifest[]` | 当前版本声明的完整能力清单（带逐项运行态可用性交集） |
| `manifestHash` | `string` | 清单规范化 SHA-256，纳入 `edge_grants` 与审批摘要 |

#### 节点与设备拓扑命名规则（严格 1-hop，防 ID 冲突与环路）

- `packages/daemon/src/remote/deviceStore.ts:53` 生成的 `deviceId` 仅在单台宿主上局部唯一（同一手机配两台 Mac 会得到两个不同 `deviceId`）；`packages/daemon/src/nodes/book.ts:27` 中 `Peer.id` 为节点证书指纹前 12 位。
- 对齐 `packages/daemon/src/api/nodes.ts:1-3` 非传递原则，**跨节点 Edge 严格限制为 1-hop（禁止 A→B→C 转发与环路）**：
  - 本机 PC 内置 Provider：`local`；
  - 直连本机的已配对手机：`device:<deviceId>`（**跨节点不透传对方手机**，若需操作节点 B 所连手机，须在节点 B 发起）；
  - 1-hop 双向配对节点 B 的 PC 内置 Provider：在节点 A 聚合为 `node:<B.id>`；
  - 本机插件：`plugin:local:<pluginId>`；1-hop 节点 B 的已开放插件：在节点 A 聚合为 `plugin:<B.id>:<pluginId>`。

#### 移动端反向控制通道（`reverse_sse`）与无推送基线

现有 AgentSwitch 协议（`packages/daemon/src/remote/app.ts`、`packages/ios-app/Sources/AgentSwitchKit/API/HTTPTransport.swift:90` 的 `PinnedSessionTransport`、`packages/android-app/kit/.../api/HTTPTransport.kt`）全部为 **Phone → Daemon 单向出站 HTTPS（固定服务端证书 + 设备 Bearer 令牌）**，手机无固定监听端口，无法被桌面主动拨号。移动端通道按以下原则设计：

1. **双端无推送基线（必须始终可用）**：iPhone 与 Android 解锁并进入前台后，主动调用 `POST /edge/providers/register` 上报本机能力与运行态，并调用 **`GET /edge/jobs/pending`** 拉取属于当前配对设备的待确认/待对账任务；离线或未拉单的请求在排队至 `deadline_at` 后自动 `expired`。
2. **认证反向 SSE 作为实时提醒通道（非唯一收单凭证）**：前台在线期间建立 `GET /edge/stream` 接收带递增序号的事件（新任务提醒、取消请求、带序号认证心跳）。
   - **禁止以 `/healthz` 或 `: ping` 注释判 `backhaulReady`**：`remote/app.ts:95,124` 的 `/healthz` 位于设备鉴权之前；现有 `api/terminals.ts:1148` 发送的 `: ping\n\n` 注释行会被两端解析器直接丢弃（`SSEParser.swift:61`、`SSEParser.kt:54`）。`backhaulReady` 必须由绑定 `(nodeId, deviceId, connectionEpoch)` 的认证往返确认（如显式 `event: heartbeat` + 客户端认证 `POST /edge/heartbeat` 回执），超期自动降级为 `unknown`，旧连接代次的回执绝不可延续新连接。
   - **禁止把 SSE 解析器 `lastId` 当作已收单**：对 `7c1726a1` 基线 `SSEParser.swift` 的分片实验已证实，单条事件 34 个字节切分点中有 26 处在事件尚未完整交付时 `lastId` 就已前移（`SSEParser.kt:52–54,72–81` 同理）。因此必须严格分离四个阶段：① 解析器已读 `id`；② **手机原子持久化完整任务后才发 `POST /edge/jobs/:id/ack`（收单确认）**；③ 用户前台审批通过后开工；④ 结果经服务端持久化确认后才清理本地暂存。断流重连时一律调用 `GET /edge/jobs/pending` 按设备连续落盘游标与待批/已取消/过期/已执行/待上传状态完整对账，不信任 `Last-Event-ID` 单独做去重。
3. **可选推送提醒（严格按平台区分，通知本身绝不授权）**：
   - **iOS**：现有 `packages/daemon/src/push/pusher.ts` 仅支持 iOS APNs Relay（基于 `LiveSnapshot` 轮询）。扩展单设备定向提醒时，载荷必须同时携带 `nodeFingerprint`、`route: "edge_job"` 与 `jobId`（适配 `Notifier.swift:131–141`，不再丢弃无房/无终端的通知），并修正 `AppModel.swift:243–255` 在来源校验时的边界——点开后**必须核对来源配对节点指纹、当前设备身份、任务状态与期限，绝不自动改投当前活跃的其他节点**。
   - **Android**：现有 `FollowService.kt:111–126,195–232` 依赖通知许可与已有终端活动，且无 FCM 唤醒链路，**不得承担离线接新单**；Android 以解锁前台拉单为基线，仅对用户已在前台启动的具体运行中 `jobId` 按 Android 前台服务类型与系统限制评估续跑。

### 1.2 Layer 2：自描述能力清单（`CapabilityManifest`）

每个内置能力或插件能力以声明式清单注册，Daemon 据此执行参数 Schema 校验、风险下限核验、审批卡必显项渲染与 `edge_describe` 暴露：

```json
{
  "id": "mobile.net.http",
  "version": "1",
  "title": "Scoped HTTPS Request",
  "summary": "Perform one authorized HTTPS request to a user-approved LAN service.",
  "riskFloor": "scoped_read",
  "modes": ["oneshot"],
  "cancelable": true,
  "supportsStream": false,
  "targetSpec": {
    "required": true,
    "kind": "origin",
    "schemes": ["https"],
    "identityPinning": ["tls_sha256"]
  },
  "authModes": ["none", "local_device_secret"],
  "limits": {
    "maxTimeoutSec": 30,
    "maxRequestBytes": 65536,
    "maxResponseBytes": 524288
  },
  "runtimeAvailability": {
    "status": "available",
    "missing": []
  },
  "paramsSchema": { "...JSON Schema Draft 2020-12（仅收结构化 origin + 相对 path）..." },
  "resultSchema": { "...JSON Schema Draft 2020-12..." },
  "approvalTemplate": {
    "action": "Send {{method}} request to {{target.origin}}{{path}}",
    "extraFields": ["path"]
  }
}
```

- **能力可用性交集**：相同能力 ID 在不同平台/系统/权限下可有不同可用性；客户端按 **构建支持 ∩ 系统版本 ∩ 运行态/权限 ∩ 用户授权** 计算 `runtimeAvailability`（`available` / `unavailable` + 明确缺失项），缺失即标不可用并拒绝调用。
- **审批必显项不可隐藏**：`approvalTemplate` 仅可附加只读说明，**绝不允许隐藏**系统强制展示的必显字段（`providerId`、`capabilityId`、`risk`、`targetOrigin`、`targetIdentity`、`method`、`authMode`、`ttl`、`requester`）。
- **命名空间约定**：`pc.*`（Mac/Linux 内置）、`mobile.*`（iPhone/Android 内置）、`plugin.<vendor>.<name>`（外部插件，禁止抢占 `pc.*`/`mobile.*`/`system.*`）。

### 1.3 Layer 3：三路独立状态、新单/续跑分离与 `EdgeJob` 状态机

#### 四维独立可观测状态（绝不混为一谈）

| 状态项 | 判定依据 | 禁止的误判 |
| --- | --- | --- |
| `backhaulReady` | 绑定 `(nodeId, deviceId, connectionEpoch)` 的认证心跳/往返仍在有效期内，超时即标 `unknown` | 不可用未鉴权 `/healthz`、SSE `: ping` 注释或蜂窝信号图标判定 |
| `canAcceptNewJob` | 手机处于前台、**设备与 App 均已解锁**（核对 iOS `AppLock.swift:206–218` / Android `AppModel.kt:118–127`）、所需系统权限与用户执行器开关均允许 | 不可将「前台但 App 仍锁着」或「后台有存量任务在跑」视为可接新单 |
| `activeJobs` | 正在执行的存量 `jobId` 列表及其续跑资格（如 iOS 26+ `BGContinuedProcessingTask` 仅限用户前台发起且有真实进度的具体 `jobId`） | 不可因锁屏或 Live Activity 存活推定任务一定还在执行 |
| `targetReachable` | 严格按 `(nodeId, deviceId, targetOrigin, networkEpoch, checkedAt)` 记录最近一次核验；未选定目标时显示 `not_applicable`，过期/换网即标 `unverified` | 注册时不可替未来任意目标报可达；不可复用另一任务的最近结果；`mobile.net.path` 严禁隐式发起现场探测 |

#### `EdgeJob` 状态机（严格分离执行态、送达态与待核对态）

```
pending_approval ──(denied / expired / revoked)──▶ denied / expired
       │ (atomic CAS: approved + valid grant/one-time token)
       ▼
    queued ──(atomic CAS claim + persisted ack)──▶ accepted ──▶ running
                                                                   ├──▶ succeeded
                                                                   ├──▶ failed
                                                                   ├──▶ canceled (confirmed stopped)
                                                                   ├──▶ reconciling (lock / SSE drop / cancel timeout)
                                                                   │       ├──(evidence received)──▶ succeeded / failed / canceled / interrupted
                                                                   │       └──(crash / unverified)──▶ unknown
                                                                   └──▶ interrupted (confirmed aborted by executor)
```

- **锁屏/失联/取消超时绝不伪报终态**：
  - 锁屏、SSE 失联或系统挂起时，Daemon 先标 **`reconciling`（待核对）**，仅在收到执行端明确证据后才落为 `interrupted` / `succeeded` / `failed` / `canceled`；
  - 取消指令在离线或超时未收到执行端停止回执时，标 **`cancel_pending` / `unknown`**，**绝不直接写 `canceled`**（防止用户/模型误以为现场动作已撤回）。
- **幂等与防并发双派（SQLite 强约束）**：
  - 幂等键按 **`UNIQUE(requester_scope, idempotency_key)`** 隔离不同终端与会话：同键同规范化 `request_digest` 返回原任务；同键但参数/目标/执行端变化直接返回 **`409 Conflict`**；
  - 所有状态迁移采用短事务条件更新（`WHERE id = ? AND execution_state = ? AND dispatch_epoch = ? AND deadline_at > ?`），确保两条并发 SSE 连接只有抢到 1 行的连接可派发；
  - 执行端在产生任何外部副作用前须先本地持久化去重记录；结果与待回传记录同事务落盘；Daemon 持久化结果后返回 `delivery_acked`；重复回包绝不覆盖终态；
  - 若在「副作用已发出」与「结果本地落盘」之间崩溃，恢复后一律记 **`unknown`**，先向目标核实，禁止对有副作用或未知只读性操作盲目重做；
  - **待执行参数不长期落明文盘**：Phase 1 未执行任务的参数仅保存在受控内存队列中，Daemon 重启后无法恢复完整参数的未执行任务（`pending_approval` / `queued`）一律显式置 **`expired`**，绝不用 `params_digest` 猜测恢复参数。

### 1.4 Layer 4：极简 Agent MCP 桥（对齐 `roomKitClient.ts` / `api/rooms.ts` / `rooms/kit.ts`）

- **常驻 4 元工具（解决 `LISTS_ONCE` 冲突）**：`packages/daemon/src/api/rooms.ts:99` 中 `LISTS_ONCE = new Set(["codex", "opencode", "grok", "agy"])`——6 大 CLI 中有 4 家仅在启动时调一次 `tools/list` 并忽略 `notifications/tools/list_changed`。因此对齐 `packages/daemon/src/vault/passwordTools.ts:59` 约定：只要 Daemon 启用 Edge 子系统（本机 `pc.*` 或任意执行器开关开启），即常驻暴露 4 个静态元工具，不再因 `manifestHash` 变更反复推 `list_changed`；仅在 Edge 子系统总开关 `0↔1` 切换时递增 `kit.version()`（`rooms/kit.ts:426`），确保 `packages/daemon/src/terminals/piExtension.ts:129-135` 正常注册。
- **修复 `RoomKit` 单扩展槽与 `hasRemote` 劫持冲突**：
  - 现有终端 MCP 入口在 `packages/daemon/src/api/rooms.ts:1647`（`/terminals/room`），且 `rooms/kit.ts:402,541` 的单一 `o.extra` 已被 `daemon.ts:541` 的 `passwordTools` 占用；同时 `api/rooms.ts:1682-1724` 在终端处于跨节点群聊（`hasRemote === true`）时会拦截非特判工具名。
  - Phase 1 落地时将 `RoomKit` 扩展重构为 **`extras: readonly KitExtra[]`**，并严格限定 `hasRemote` 群聊路由仅拦截 `room_*` 前缀工具（或为 `edge_*` 增设独立 `/terminals/edge` 并同步放行 `packages/daemon/src/api/localAuth.ts:80-100`）。
- **严格约束 `waitSec` 小于 `roomKitClient.ts` 60s 硬限时**：`packages/daemon/src/terminals/roomKitClient.ts:25` 的 `CALL_WAIT_MS = 60_000`。因此 `edge_invoke.waitSec` 默认 `10s`、硬上限 **`<= 25s`**；若任务处于 `pending_approval` 或长时 `running` 超出 `waitSec`，立即返回结构化 `{ jobId, executionState, deliveryState, hint }` 由模型改走 `edge_job` 轮询或取消，绝不把人工审批卡死在单次 stdio RPC 内。

| MCP 工具 | 用途 | 关键参数 |
| --- | --- | --- |
| `edge_list` | 列出当前节点、1-hop 配对节点、本机已授权手机及插件的在线态、四维健康态与能力摘要 | `kind?`, `platform?`, `namespace?` |
| `edge_describe` | 按需拉取指定 `providerId` + `capabilityId` 的完整 `paramsSchema`、风险下限、限制与运行态可用性 | `providerId`, `capabilityId` |
| `edge_invoke` | 向**显式指定**的 `providerId` 发起端侧调用（`waitSec <= 25`） | `providerId`, `capabilityId`, `target?`, `params`, `timeoutSec?`, `idempotencyKey`, `waitSec?` |
| `edge_job` | 查询任务进度、按分页拉取脱敏分片结果，或请求取消 | `jobId`, `action: "status" \| "result" \| "cancel"`, `cursor?`, `maxBytes?` |

- **多群终端归属绑定（解决 `api/rooms.ts:1677` 多群歧义）**：同一终端可同时在多个群聊内，`AGENTSWITCH_TERMINAL_HOOK_TOKEN` 不能唯一推出 `roomId`。调用方身份绑定 **`(terminalId, sessionEpoch)`** 作为 `requester_scope`；若调用声明关联某群聊，须经 Daemon 核验 `(host, roomId, member, leaseEpoch)` 归属一致；存在多群歧义时**绝不借用任何群授权**；终端切换/重启会话（`sessionEpoch` 变化）后，旧会话产生的任务结果不可再被新会话读取。

---

## §2 安全模型、防 SSRF 与插件信任边界

安全边界必须由 **Daemon 策略引擎 + 最终拨号/执行端本地校验** 双重强制，绝不依赖提示词、模型自律或单一传输层假设。

### 2.1 路由 × 角色 × 资源归属矩阵

`packages/daemon/src/remote/routes.ts:325` 仅校验 `method + path`，且 `packages/daemon/src/remote/deviceStore.ts:15` 允许历史配对记录的 `role` 缺失（`undefined`）。Edge 路由严格执行下表，**历史缺 `role` 设备默认拒绝并提示重新配对**，且所有远程调用均从认证上下文（`core/caller.ts`）提取真实 `deviceId` / 节点证书指纹，绝不信任请求体自报 ID：

| 路由 | 允许调用方 | 强制鉴权与资源归属校验 | 归属表 / 白名单 |
| --- | --- | --- | --- |
| `GET /edge/providers`、`GET /edge/grants`、`DELETE /edge/grants/:id`、`PATCH /edge/devices/:id` | 本机管理界面 / CLI（`127.0.0.1`） | 本地管理专用；**绝不加入 `REMOTE_ROUTES`**（跨节点与手机不可改本机授权或代批） | 仅本地 `app` |
| `POST /edge/providers/register`、`POST /edge/heartbeat`、`GET /edge/stream`、`GET /edge/jobs/pending` | `role === "phone"` 且 `edge_enabled === 1` | 仅可注册/心跳/监听/拉取**自身 `device:<caller.deviceId>`**；设备撤配后立即断开 SSE 并作废全部待执行任务 | `REMOTE_ROUTES` |
| `POST /edge/jobs/:id/{ack,approval,progress,result}` | `role === "phone"` 且 `edge_enabled === 1` | 核验 `job.provider_id === "device:" + caller.deviceId`、`pairing_epoch` 与 `dispatch_epoch` 一致；手机审批须带一次性审批令牌绑定 `(jobId, requestDigest, pairingEpoch, execEpoch, deadline)` | `REMOTE_ROUTES` |
| `GET /edge/mesh/providers`、`POST /edge/mesh/jobs`、`GET /edge/mesh/jobs/:id`、`POST /edge/mesh/jobs/:id/cancel` | `role === "node"`（双向配对 + 完整证书指纹校验） | 节点 A 仅可查看 B 显式开放的 1-hop `local`/`plugin` 能力，并仅可提交、查询、取消**属于节点 A 自己的任务**；**严禁改 B 的 `edge_grants` 或代 B 审批** | `REMOTE_ROUTES` |
| `POST /terminals/edge`（或扩展 `/terminals/room`） | 本机终端 MCP 桥 | 校验 per-terminal `AGENTSWITCH_TERMINAL_HOOK_TOKEN`，强制绑定 `(terminalId, sessionEpoch)`；`REMOTE_ROUTES` 禁入 | 仅本地 `localAuth` 豁免 |

- **禁止隐式选机**：`edge_invoke` 必须显式指定 `providerId`，禁止按最近活跃/最后发言自动代选。
- **跨节点与无头 Linux 审批主权**：节点 B（含无头 Linux 节点）上的任务审批只能由**节点 B 的本地拥有者**完成——桌面 Mac 弹前台审批卡，无头 Linux 通过以下显式本地/拥有者通道审批：① 本机终端 `agentswitch edge approve` CLI/TUI；② 一次性本机 Web Console（`agentswitch console`）；③ 已显式授权管理该节点的拥有者管理端——**节点 A 的 Agent 绝无权越过节点 B 审批**。

### 2.2 三级风险分级、审批绑定与身份防串权

| 风险级别 | 定义 | 默认审批策略 | 授权绑定项（`edge_grants`） |
| --- | --- | --- | --- |
| `observe` | 纯本机状态元信息（如链路候选接口、硬件摘要），不碰外部目标、不读用户私密数据 | 需开启该能力总开关；可按能力免单次确认 | `requester_scope + provider_id + pairing_epoch + capability_id + manifest_hash` |
| `scoped_read` | 对**可验证身份**的指定目标执行**协议语义确认的只读操作**（如 `net.diag`、已验证只读服务 `GET`/`HEAD`、文件下载） | 首次必弹前台审批卡；明确区分「已知只读接口」与「未知服务 GET（无法保证无副作用）」 | 绑定 `requester_scope + pairing_epoch + network_epoch + provider_id + manifest_hash + capability_id + target_origin + target_identity + allowed_methods + params_scope_digest + credential_scope + expires_at` |
| `mutating` | 任何写操作（`POST`/`PUT`/`DELETE`、上传文件/媒体、写剪贴板、触发快捷指令、设备控制）或无法验证只读性的通道 | **默认每次前台一次性确认**；仅允许显式短窗复用（如 ≤10 分钟），重启/换网即失效 | 同上 + 强制短 TTL |

**四条不可妥协的安全铁律**：

1. **只读不可伪装**：对盲转发加密字节流或未知语义服务，不得假装「只读」；未知 HTTP 服务的 `GET` 在审批卡显式标注「目标只读性未验证」；文件下载与向外上传分离，**上传一律归 `mutating` 单独审批**。
2. **自报 `service_id` 不作认证**：仅以服务端自报的明文字段/mDNS 名称不足以证明设备身份。Phase 1 长期或带凭据授权要求 **HTTPS 证书 SHA-256 锚定（`tls_sha256`）** 或经密码学核验的身份；**无法验证身份的明文 HTTP 现场服务，仅允许前台、单次、无凭据诊断**，禁止签发持久 `edge_grants`、禁止注入任何凭据。
3. **换网 / 重连 / 撤权立即失效并中止**：执行端监测到换网、网络代次变化、证书变更、连接重建或用户撤权时，**先作废旧 `edge_grants`、中止旧任务与旧连接池**，在实际开工与凭据注入前须再次核验全部绑定项。
4. **错误码防日志泄露**：`packages/daemon/src/remote/app.ts:176` 会将远程响应 JSON 的 `error` 字段写入 Daemon 日志，因此所有 `/edge/*` 远程边界错误响应仅返回**固定安全错误码**（如 `edge_denied`、`edge_expired`、`edge_ssrf_blocked`、`edge_withheld`），绝不把 URL、主机名、参数或上游报错原文拼入 JSON `error`。

### 2.3 防 SSRF 与最终拨号者强约束

所有网络类能力（`net.diag`、`net.http`、`net.subscribe`、`file.transfer`）不论在 PC 还是手机（含任何本地网关/代理），均必须在**最终拨号者**处强制实施以下检查——**做不到任何一条的平台传输（例如无法关闭重定向的 iOS 后台 `URLSession`）一律禁用**：

1. **结构化输入与规范化**：仅接收结构化 `origin`（`scheme` + `host` + 可选显式 `port`）与相对 `path`；统一解析并规范化主机名、端口、IPv4 与 IPv6（**必须展开 IPv4-mapped IPv6 如 `::ffff:127.0.0.1`、拒绝八进制/十六进制/缩写 IP、用户信息 `user@host` 等歧义形式**）。
2. **执行网络全量 DNS 预检（抗 DNS Rebinding & 混合双栈）**：在目标执行网络上解析全部 `A` 与 `AAAA` 记录；**只要返回地址中混入任意 1 个禁止地址，整次请求立即拒绝**。禁止地址集合包括：
   - 回环地址（`127.0.0.0/8`、`::1`）、本机全部活跃接口地址、未指定地址（`0.0.0.0/8`、`::`）、多播（`224.0.0.0/4`、`ff00::/8`）、链路本地与云元数据（`169.254.0.0/16`、`fe80::/10`、`fd00:ec2::254`）；
   - **运行时动态控制服务端口黑名单**（禁止仅静态列默认端口）：从运行时配置（`daemon.ts:129,147,394`、`clash/phoneListener.ts:11`、`vault/modelGate.ts` 动态 `freePort()`、`keeper/plan.ts:13`）与 `nodes/book.ts` 配对表动态收集全部本机及对端控制端口（`4711`/`4712`/`4713`/`4714`/`8080` 及自定义/随机端口），凡命中一律硬拒绝；
   - 现场私网地址（`10/8`、`172.16/12`、`192.168/16`、`fc00::/7`）默认拒绝，**仅对本次已明确审批的目标 origin 放行**。
3. **固定已核 IP 拨号 + 发包前二次核验**：直接向已核验的解析 IP 建连，同时保留原始主机名用于 TLS SNI、证书主机名校验与 `Host` 头；建立连接后、发送任何应用层字节前再次核验实际对端 IP 与端口。
4. **禁止一切隐式改道**：
   - **禁止全部自动重定向（含同源与跨源）**：收到 `3xx` 仅返回状态码与脱敏 `Location` 摘要，不自动跟随；
   - **禁止透明系统代理、未校验的重解析、自动重试及跨目标连接池复用**；
   - **Android 现场网络隔离**：现场 DNS、Socket 与连接池必须绑定到**同一个已选定 `android.net.Network` 对象**；一旦该 `Network` 丢失立刻停止，**严禁沿用 `HTTPTransport.kt:280–295` 的默认网络回退与 `HTTPTransport.kt:408–433` 的 GET/HEAD 自动重试**。

### 2.4 凭据注入与双层脱敏（对齐 Daemon 实码与 `secret-gate`）

实码核对：`redact.Redactor` 位于 Python `packages/secret-gate/secret_gate/redact.py:83`，Daemon（TypeScript）进程内当前只有 `vault/words.ts`（`RedactionStore`）与 `vault/passwords.ts`（`PasswordBook`，本地 AES-GCM 存储，不签发 `enc:v1:`），且现有 `secret_http` 尚未支持固定拨号 IP 与网络代次校验，**不得假设其自动继承 §2.3**。因此冻结双层架构：

1. **凭据归属与注入边界**：
   - 凭据仅可在**已完成 §2.3 校验与 TLS 证书核验的连接内**按固定槽位（`Authorization: Bearer` / `Basic`）注入，禁止注入任意自定义凭据头、禁止跨任务共享 Cookie、禁止把密文放入 URL/Query、**严禁把明文凭据交给任何插件进程**；
   - **移动端现场凭据**：优先使用目标服务签发给手机本机的受限只读凭据，独立存储并设定解锁策略——iOS 沿用 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`；Android **不可直接沿用未设解锁条件的 `KeystoreTokenVault.kt:67–71`**，必须为现场凭据单独配置 `KeyGenParameterSpec` 解锁要求（如 `setUnlockedDeviceRequired(true)`），锁屏不可读时暂停并提示解锁；
   - **PC 端 `vault_*` 凭据**：Phase 1 明确对接本机 `PasswordBook`（经受控 `pcProvider` 按 `host:port` 绑定并在校验过的 TLS 拨号连接内注入）；若未来接入 `secret-gate` 服务账户隔离，须经显式 IPC 扩展固定拨号 IP 与网络代次后方可启用，不可用时一律 fail-closed 拒绝带凭据任务。
2. **执行端本地先投影脱敏 + Daemon TS `EdgeRedactor` 纵深兜底**：
   - 手机本机凭据只有手机知道，等回到 Daemon 才脱敏为时已晚！**执行端在缓存、上传、推送或写日志之前**，必须先按 `resultSchema` 允许字段投影，并对响应头、正文、分片拼接边界、进度文案与异常信息完成本地脱敏；**携带凭据请求返回的不可检二进制响应默认整段扣下（`edge_withheld`）**；
   - Daemon 侧在 `packages/daemon/src/edge/redact.ts` 实现独立的 TypeScript **`EdgeRedactor`**（消费 `RedactionStore` 红线词/正则 + `PasswordBook` 密文值 + 多编码/大小写/4 字符片段变体，遇超限或脱敏异常 fail-closed 整段扣下），在落盘结果与返回给 Agent 前做第二道防线。

### 2.5 插件信任边界与 OS 级隔离（Phase 3 前不开放第三方插件）

**明确红线：文件 `0600` 权限与环境变量剥离不是沙箱。** Phase 1–2 仅允许仓内内置编译的 `pc.*`/`mobile.*` Provider；Phase 3 开放本地插件前必须全部满足以下硬件/OS 级条件，**任一宿主无法保障隔离时自动禁用插件加载**：

1. **不可篡改包与零 TOCTOU**：插件只允许由用户通过设置或 `agentswitch plugins add` 安装到固定可信目录（纳入 `packages/daemon/src/core/protected.ts:47` 的 `terminalProtected()` 与 `defaultProtected().readDenied`，防止终端 Agent 读写篡改）；安装记录覆盖整包（含可执行入口、解释器与全部依赖）的 SHA-256；启动时**逐级拒绝符号链接（`O_NOFOLLOW`/`lstat`）**，通过文件描述符级校验确保「校验的对象与执行的对象完全同一且不可替换」；任何哈希或清单变更均须用户重新批准。
2. **OS 级低权限隔离**：插件进程运行在独立低权限 OS 隔离环境（macOS Seatbelt/独立角色沙箱或 Linux `systemd`/命名空间/非特权用户隔离），默认**无网络、无宿主文件读/写权限、无代理凭据/Daemon 令牌、关闭全部继承文件描述符**；需要出网时仅允许经 Daemon 受控策略代理（过 §2.3 全部检查）。
3. **风险下限与只升不降**：`registry.json` 绑定 `(pluginId, capabilityId, version, manifestHash, approvalRiskFloor)`，运行时风险只能由策略抬高，**绝不能由插件降报**；拒绝未登记能力与篡改必显项的 `approvalTemplate`。
4. **RPC 强守卫**：每个 RPC 帧校验 `(processEpoch, jobOwnership)`；实施单帧字节上限、总输出上限与**硬绝对截止时间 `deadlineMs`**（`job/progress` 仅更新进度展示，**绝不能无限续期绝对截止时间**）；取消超时未收敛时强杀子进程并把任务记为 **`unknown`**（绝不误报 `canceled`），连续崩溃触发熔断自动禁用。

---

## §3 内置能力蓝图（PC 端侧 + 移动端）

### 3.1 PC 端侧内置 Provider（Mac & Linux）

| 能力 ID | 适用平台 | 风险级 | 能力说明 | 分期 |
| --- | --- | --- | --- | --- |
| `pc.system.info` | Mac / Linux | `observe` | 返回脱敏后的本机概览：OS/架构、网络接口与私网段、磁盘余量、关键运行时健康态（不泄露环境变量与私密路径） | Phase 1 |
| `pc.net.diag` | Mac / Linux | `scoped_read` | 从指定节点所在网络按 §2.3 执行 DNS、TCP、TLS 证书指纹与分阶段耗时诊断 | Phase 1 |
| `pc.net.http` | Mac / Linux | `scoped_read` / `mutating` | 从指定节点按 §2.3/§2.4 发起受控 HTTPS/HTTP 请求（跨机房/跨网段排障）；禁自动重定向与跨目标复用 | Phase 1 |
| `pc.clipboard.read` / `write` | Mac（Linux 可选） | `scoped_read` / `mutating` | 带前台确认的剪贴板读写（读取结果过 `EdgeRedactor`） | Phase 2 |
| `pc.mac.shortcuts` | Mac | `mutating` | 仅限用户白名单内的 macOS Shortcuts 触发（枚举白名单 `observe`，执行须审批） | Phase 2 |
| `pc.mac.notify` | Mac | `observe` | 向指定 Mac 发送系统通知（带来源会话标识与限流） | Phase 2 |
| `pc.capture.screen` | Mac | `scoped_read` | 带显式前台确认的受控窗口/屏幕截图（非浏览器调试用，网页继续走共享浏览器） | Phase 2 |

### 3.2 移动端内置 Provider（iPhone & Android 同构契约）

iPhone 与 Android 共用同一套能力 ID，但运行时各自按构建/OS/权限取交集回报 `runtimeAvailability`：

| 能力 ID | 风险级 | 能力说明与平台边界 | 分期 |
| --- | --- | --- | --- |
| `mobile.net.path` | `observe` | 仅上报已有观测（`NWPath` / `ConnectivityManager` 候选接口、变化时间、AS 回程状态），**严禁隐式发起任何现场探测** | Phase 1 |
| `mobile.net.diag` | `scoped_read` | 对用户指定目标（或有限已声明 Bonjour 类型，保留手动入口）按 §2.3 分阶段回报 DNS、TCP、TLS 指纹与响应耗时；复用连接缺失握手不填 0 | Phase 1 |
| `mobile.net.http` | `scoped_read` / `mutating` | 对已授权 HTTPS 服务（明文默认关闭，仅限无凭据单次诊断）执行单次请求，执行端本地投影脱敏，**禁用一切自动重定向**（含同源/跨源；禁用 iOS 后台 `URLSession`） | Phase 1 |
| `mobile.net.subscribe` | `scoped_read` | 限时（≤120s）WS/SSE 订阅，按真实完成条数报进度，受条数/字节/绝对时限约束；未知总量事件流不承诺后台常驻 | Phase 2 |
| `mobile.file.download` / `mobile.file.upload` | `scoped_read` / **`mutating`** | **下载与上传拆分为独立能力与审批**：下载限大小与 SHA-256 校验；向外上传用户选定文件/媒体按 `mutating` 单独审批 | Phase 2 |
| `mobile.job.offline_bundle` | `scoped_read` | **仅预发有时限的只读计划**（不带写操作，需实时撤销的任务禁离线）；切热点按 §2.2 触发换网失效，抵达现场后手机必须重新核验目标并由用户本地确认后才执行，提供本地停止按钮，离线取消标 `cancel_pending`，恢复联网后仅对账补交结果 | Phase 2 |

**平台权限与清单策略**：

- **iOS**：`packages/ios-app/App/Info.plist:48–58` 当前本地网络用途文案仅覆盖寻找 Mac、Bonjour 仅声明 `_agentswitch._tcp`；Phase 1 须更新 `NSLocalNetworkUsageDescription` 覆盖用户授权的现场服务，缺声明的 Bonjour 类型自动裁为 `unavailable` 并保留手动输入入口；首版不申请 `com.apple.developer.networking.multicast`、不做周边 Wi-Fi 扫描、不做锁屏常驻 `NWListener` 入站回调。
- **Android**：当前 `targetSdk = 36` 默认限制明文流量（网络安全配置），Phase 1 使用受控 HTTPS 服务验收且**不在 `targetSdk = 36` 提前申请 `ACCESS_LOCAL_NETWORK`**；为 Android 17（`targetSdk >= 37`）预留通用局域网运行时授权分支，拒绝/撤销授权时同步回归原 AS 节点连接。

---

## §4 插件扩展协议（Plugin Provider v0，Phase 3 开放）

Phase 1 起 Daemon 内部 `EdgeProvider` 接口即按此契约建模，但外部第三方插件在 §2.5 OS 级隔离全部验收通过（Phase 3）前保持关闭。

### 4.1 目录布局与声明文件

```
$AGENTSWITCH_HOME/plugins/       # 纳入 core/protected.ts 禁读/禁写保护
  registry.json                  # 用户已批准插件列表、开关、整包 SHA-256 与 approvalRiskFloor
  <plugin-id>/
    manifest.json                # 插件元数据、入口、能力清单与权限声明
    bundle/                      # 不可变可执行文件与解释器依赖（逐级禁符号链接）
```

### 4.2 进程间 JSON-RPC 2.0 协议（NDJSON over stdio / 0600 Unix Socket）

| 方向 | 方法 | 说明 |
| --- | --- | --- |
| Daemon → Plugin | `initialize` | 传递协议版本、独立 `0700` 沙箱工作目录、`processEpoch`；Plugin 返回 `manifest` 与已批准哈希比对 |
| Daemon → Plugin | `health/ping` | 周期探活，校验 `processEpoch` |
| Daemon → Plugin | `job/start` | 传入 `jobId`、`processEpoch`、`capabilityId`、已校验 `params`、硬绝对 `deadlineMs`（**不含明文凭据**） |
| Plugin → Daemon | `job/progress` | 校验 `(processEpoch, jobOwnership)` 后更新进度展示（**不可延长 `deadlineMs`**） |
| Daemon → Plugin | `job/cancel` | 请求取消指定 `jobId`；宽限期（5s）未收敛则强杀子进程并把任务标 **`unknown`**（绝不伪报 `canceled`） |
| Plugin → Daemon | `job/complete` | 校验 `(processEpoch, jobOwnership)` + 帧/字节上限 + `EdgeRedactor` 脱敏后落库并回传 |
| Daemon → Plugin | `shutdown` | 优雅退出 |

### 4.3 跨节点 1-hop 插件透传

节点 B 上已批准并显式允许 Mesh 暴露的插件注册在节点 B `EdgeRegistry`；节点 A 经 1-hop `GET /edge/mesh/providers` 聚合为 `plugin:<B.id>:<pluginId>`，执行与审批全部发生在节点 B，不在节点 A 或手机侧安装插件。

---

## §5 现有模块对接与数据模型

### 5.1 仓库模块锚点与增量改动点

| 模块 | 现有文件 | 增量职责 |
| --- | --- | --- |
| Daemon 核心 | 新增 `packages/daemon/src/edge/`（`types.ts`、`registry.ts`、`policy.ts`、`ssrf.ts`、`redact.ts`、`jobs.ts`、`store.ts`、`pcProvider.ts`、`pluginHost.ts`） | Provider 注册表、四维状态、策略与审批引擎、最终拨号 SSRF 守卫、TS `EdgeRedactor`、CAS 状态机与 PC 内置能力 |
| Daemon HTTP 与远端白名单 | `packages/daemon/src/api/edge.ts`、`packages/daemon/src/remote/routes.ts`、`packages/daemon/src/remote/app.ts`、`packages/daemon/src/api/localAuth.ts` | 按 §2.1 矩阵拆分本地管理路由与最小远端白名单；强制 `Device.role` 与归属校验；远端仅返固定安全错误码 |
| 受保护目录 | `packages/daemon/src/core/protected.ts:47` | 将 `$AGENTSWITCH_HOME/plugins/` 与 `$AGENTSWITCH_HOME/edge/` 加入 `terminalProtected()` 与 `defaultProtected().readDenied` |
| Agent MCP 桥 | `packages/daemon/src/api/rooms.ts:99,1647,1682-1724`、`packages/daemon/src/rooms/kit.ts:402,426,541`、`packages/daemon/src/terminals/roomKitClient.ts:25`、`packages/daemon/src/terminals/piExtension.ts:129-135` | `RoomKit` 扩展槽改为 `extras[]`；`hasRemote` 仅拦 `room_*`；常驻 4 元工具适配 `LISTS_ONCE`；`waitSec <= 25s`；支持 `edge_job` 分片拉取 |
| 推送与唤醒 | `packages/daemon/src/push/pusher.ts`、`packages/ios-app/App/Sources/Live/Notifier.swift:131-141`、`packages/ios-app/App/Sources/AppModel.swift:243-255` | 双端无推送前台拉单基线；iOS 新增带 `nodeFingerprint` + `edge_job` 路由的可选唤醒通知并核验来源节点 |
| 凭据与安全边界 | `packages/daemon/src/vault/passwords.ts`、`packages/daemon/src/vault/words.ts`、`packages/secret-gate/BOUNDARY.md` | TS `EdgeRedactor` 复用词表与密码本；Phase 1 落地同步将 `edge` 入口与测试写入 `BOUNDARY.md` |
| Mac & 无头 Linux | `packages/mac-app/Sources/AgentSwitchMac/`、`packages/daemon/src/cli.ts`、`packages/daemon/src/tui/` | Mac `Edge Tools` 设置页与前台审批卡（遵循 `docs/design-rules.md`）；无头 Linux 增加 `agentswitch edge approve/grants` 与 Web Console 审批入口 |
| iOS 客户端 | `packages/ios-app/Sources/AgentSwitchKit/Edge/`、`App/Sources/Edge/`、`App/Info.plist:48-58` | 独立现场网络栈（与 `HTTPTransport.swift` / `EndpointSelector.swift` / `CertificatePin.swift` 隔离）、持久化先于 ACK、AppLock 解锁校验、本地投影脱敏与审批卡 |
| Android 客户端 | `packages/android-app/kit/.../edge/`、`app/.../edge/` | 与 iOS 同构移植；现场 DNS/Socket/连接池绑定单 `Network` 对象（不复用 `HTTPTransport.kt:280–295,408–433` 回退与重试）；现场凭据独立 Keystore 解锁策略；`targetSdk 36/37` 权限分支 |

### 5.2 SQLite 数据表草案（置于现有 `agentswitch.db`）

```sql
-- 已配对设备的端侧执行器开关与配对代次（与 devices 表 1:1，默认关闭）
CREATE TABLE IF NOT EXISTS edge_device_settings (
  device_id TEXT PRIMARY KEY,
  edge_enabled INTEGER NOT NULL DEFAULT 0,
  pairing_epoch TEXT NOT NULL,
  last_acked_event_seq INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);

-- 范围化授权表（严格绑定发起主体、配对代次、网络代次、清单哈希、动作与凭据范围）
CREATE TABLE IF NOT EXISTS edge_grants (
  id TEXT PRIMARY KEY,
  requester_scope TEXT NOT NULL,       -- terminal:<id>:<sessionEpoch> 或经核验的 room:<host>:<roomId>:<member>:<leaseEpoch>
  provider_id TEXT NOT NULL,
  pairing_epoch TEXT NOT NULL,
  network_epoch TEXT,                  -- 换网即失效
  capability_id TEXT NOT NULL,
  manifest_hash TEXT NOT NULL,
  target_origin TEXT,
  target_identity TEXT,                -- 如 tls_sha256:<hex>（不接受自报明文 service_id）
  allowed_methods TEXT,                -- JSON 数组，如 ["GET","HEAD"]
  params_scope_digest TEXT,            -- 规范化参数约束摘要
  credential_scope TEXT,               -- none | local_device_secret | vault:<id>
  max_risk TEXT NOT NULL,              -- observe | scoped_read | mutating
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  revoked_at INTEGER
);

-- 端侧任务主表（组合幂等键 + CAS 派发代次 + 执行/送达分离）
CREATE TABLE IF NOT EXISTS edge_jobs (
  id TEXT PRIMARY KEY,
  requester_scope TEXT NOT NULL,
  idempotency_key TEXT NOT NULL,
  request_digest TEXT NOT NULL,        -- 规范化 (providerId, capabilityId, target, params) 摘要；同键异摘要返 409
  provider_id TEXT NOT NULL,
  pairing_epoch TEXT NOT NULL,
  dispatch_epoch INTEGER NOT NULL DEFAULT 0,
  capability_id TEXT NOT NULL,
  manifest_hash TEXT NOT NULL,
  requester_terminal_id TEXT NOT NULL,
  requester_session_epoch TEXT NOT NULL,
  requester_room_id TEXT,
  requester_handle TEXT,
  target_origin TEXT,
  execution_state TEXT NOT NULL,       -- pending_approval|queued|accepted|running|reconciling|succeeded|failed|denied|canceled|expired|interrupted|unknown
  delivery_state TEXT NOT NULL,        -- pending|delivered|acked
  last_completed_step TEXT,
  result_path TEXT,                    -- 脱敏结果/分片文件相对路径（位于受保护 edge/results/，带 TTL GC）
  result_summary TEXT,                 -- 脱敏短摘要
  error_code TEXT,                     -- 固定安全错误码
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  deadline_at INTEGER NOT NULL,
  UNIQUE(requester_scope, idempotency_key)
);

-- 不可变审计日志（零明文凭据与敏感响应）
CREATE TABLE IF NOT EXISTS edge_audit (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts INTEGER NOT NULL,
  job_id TEXT,
  actor TEXT NOT NULL,                 -- terminal:<id> | user | device:<id> | node:<id> | plugin:<id>
  event TEXT NOT NULL,                 -- invoked|approved|denied|grant_revoked|acked|completed|failed|withheld|policy_blocked|unknown
  provider_id TEXT NOT NULL,
  capability_id TEXT NOT NULL,
  target_origin TEXT,
  error_code TEXT
);
```

---

## §6 分期实施路线与综合验收矩阵

### 6.1 分期路线

| 阶段 | 核心交付 | 退出门禁 |
| --- | --- | --- |
| **Phase 0（当前）** | 完成 `docs/edge-tools-v0.md` 并经架构、安全对抗与移动现场三方评审收口全部阻断项 | 三方 Review 全部通过后合入 `main` 冻结契约 |
| **Phase 1（骨架 + 最小闭环）** | ① Daemon `src/edge/`（含 SSRF 守卫、TS `EdgeRedactor`、CAS 状态机、`core/protected.ts` 保护）+ `/edge/*` + `RoomKit` `extras[]` 4 元工具；② PC 内置 Provider（`pc.system.info`、`pc.net.diag`、`pc.net.http`）与 Mac / 无头 Linux 审批通道；③ iOS & Android 内置 Provider（`mobile.net.path`、`mobile.net.diag`、`mobile.net.http`）与前台审批卡；④ 同步更新 `BOUNDARY.md` | 全部安全、并发、PC 与下表 Phase 1 移动端真机验收用例全绿 |
| **Phase 2（增强交互与 PC 特色能力）** | ① 移动端 `mobile.net.subscribe`、`mobile.file.download`/`upload`、`mobile.job.offline_bundle`（只读预发计划 + 现场重核重批）；② Mac `pc.mac.shortcuts`、`pc.clipboard.*`、`pc.mac.notify`、`pc.capture.screen`；③ 1-hop `mesh-peer` Provider 聚合 | 真机换网/离线热点重核/上传审批与跨节点 1-hop 验收全绿 |
| **Phase 3（OS 隔离本地插件生态）** | OS 级低权限 `PluginHost`（JSON-RPC over stdio / 0600 socket + 整包校验 + 逐级禁链接）、`agentswitch plugins` CLI 与管理 UI、1-hop 插件透传 | 篡改/TOCTOU/降报/越权/崩溃/无限续命插件隔离测试全绿 |

### 6.2 综合验收矩阵

#### A. 安全、并发、PC 端侧与插件验收

| 类别 | 验收场景 | 通过标准 |
| --- | --- | --- |
| **防 SSRF 与最终拨号** | 构造 DNS 重绑定换答、混合双栈（公网 IPv4 + `::ffff:127.0.0.1`）、自定义/动态控制端口（含 `4714` 与 `modelGate` 随机端口）、同源与跨源 `302` 重定向 | 整次请求拒绝，**禁止目标端收到 0 个请求** |
| **角色归属与多群隔离** | 历史缺 `role` 设备访问 `/edge/*`；手机 A 尝试操作手机 B 的 `jobId`；节点 A 试图改节点 B 授权或代批；同一终端跨多群发请求；切会话后查旧结果 | 全部硬拒绝并返回固定安全错误码；绝不借用群授权或泄露旧会话结果 |
| **凭据与脱敏** | 响应头/正文/压缩超限/跨分片边界/异常文本回显密码；带凭据不可检二进制响应 | 执行端本地先脱敏/扣下，Daemon `EdgeRedactor` 兜底；缓存、上传、推送、日志（含 `remote/app.ts:176`）零明文泄露 |
| **并发与幂等** | 两终端同 `idempotency_key`；同终端同键改参数；双并发 SSE 抢同一 `queued` 任务；撤权撞派发；结果丢 ACK 后重启 | 不同终端互不冲突，同终端异参返 `409`；CAS 更新仅 1 条成功 `[1,0]`；重复回包不改终态；未落盘参数重启置 `expired` |
| **PC 与无头 Linux** | 在 Mac 与无头 Linux 节点执行 `pc.system.info` / `pc.net.diag` / `pc.net.http`，通过 Mac 弹窗 / Linux `agentswitch edge approve` 审批 | 权限与审批完全归属执行节点，4 元工具在 `LISTS_ONCE` CLI（Codex/OpenCode/Grok/agy）及 `pi` 与跨节点群聊下全部正常调用 |
| **插件沙箱（Phase 3）** | 校验后换文件/符号链接逃逸、降报风险、上报未批能力、进度无限续命、崩溃/挂起 | 全部拒绝或按绝对 `deadlineMs` 强杀标 `unknown`（不误报 `canceled`），不影响 Daemon 其余业务 |

#### B. 移动端真机与协议验收（分开记录 iPhone 与 Android；iOS 后台测试须脱离 Xcode 调试器）

| 阶段 | 操作 | 通过条件 |
| --- | --- | --- |
| 1 | 固定两端构建，接入两个受控 HTTPS 服务，换数据格式 | 仅调整桌面解析；缺少声明的发现类型显示不可用，不新增隐式探测 |
| 1 | iOS 首次前台拒绝、允许、撤销；Android 当前 `targetSdk 36` 与未来 `targetSdk >= 37` 分支分别覆盖 | 权限拒绝、未找到服务、目标身份不符和超时能区分；另回归原 AS 连接 |
| 1 | SSE 仍有下行但手机无法 POST、旧连接迟到回复、半帧断流 | 回程过期降 `unknown`，新连接不接受旧代次确认；未落盘事件通过 `/edge/jobs/pending` 补领，不重复开工 |
| 1 | 无通知权限、Android 无终端运行、iPhone 当前看节点 B 时收到节点 A 的待办提示 | 前台可查原节点待办；过期、撤配或错设备均拒绝，绝不误投节点 B |
| 1 | 手机前台但 App 已锁；锁屏时比较已有连接与需重读凭据的新连接 | 不接新单、不泄露详情；解锁前不可读的资料不降级；锁屏本身先标 `reconciling` 不决定任务终态 |
| 1 | 同接口同 IP 换现场且证书改变；另测 VPN 重叠、访客隔离网与无外网热点加蜂窝 | 目标、回程、执行资格独立报告；现场链路断开后不切默认网继续旧请求 |
| 1 | 任务已送到目标时杀进程；另测结果已落盘但回传确认丢失 | 前者标 `unknown` 先核实，后者只补回传；取消与超时都不伪报现场已撤回 |
| 2 | 切热点测试离线只读计划：计划到期、离线撤销与用户本机停止 | 现场重验和重批，过期不执行；取消待确认与已停止有区分，恢复后仅对账补交 |
| 2 | 无事件订阅超时、下载与外发上传审批分离、同源及跨源重定向 | 限时可结束；上传按 `mutating` 单独确认；不自动跟随任何跳转，无法落实的传输禁用 |
