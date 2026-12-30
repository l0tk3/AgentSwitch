# 端侧工具与插件抽象层（Edge Capability Layer）v0

草案 v0.3 · 2026-12-30 · 基线 `v1.7.8`（`7c1726a1`）· 关联群聊调研附件：`AgentSwitch-iPhone-LAN-6583.md`（未入仓库 `docs/`）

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
| `pairingEpoch` | `string` | 节点/设备当前配对代次（重配或撤配即变，旧授权、旧连接与本地缓存立即隔离作废） |
| `availability` | `ProviderHealth` | 四维独立健康态（见 §1.3） |
| `capabilities` | `CapabilityManifest[]` | 当前版本声明的静态能力清单 + 运行态可用性（`available` / `needs_user_action` / `unavailable`） |
| `manifestHash` | `string` | **仅覆盖静态能力契约**的规范化 SHA-256（不含锁屏、权限、网络等动态状态），纳入 `edge_grants` 与审批快照 |

#### 节点与设备拓扑命名规则（严格 1-hop，防 ID 冲突与环路）

- `packages/daemon/src/remote/deviceStore.ts:53` 生成的 `deviceId` 仅在单台宿主上局部唯一（同一手机配两台 Mac 会得到两个不同 `deviceId`）；`packages/daemon/src/nodes/book.ts:27` 中 `Peer.id` 为节点证书指纹前 12 位。
- 对齐 `packages/daemon/src/api/nodes.ts:1-3` 非传递原则，**跨节点 Edge 严格限制为 1-hop（禁止 A→B→C 转发与环路）**：
  - 本机 PC 内置 Provider：`local`；
  - 直连本机的已配对手机：`device:<deviceId>`（**跨节点不透传对方手机**）；
  - 1-hop 双向配对节点 B 的 PC 内置 Provider：在节点 A 聚合为 `node:<B.id>`；
  - 本机插件：`plugin:local:<pluginId>`；1-hop 节点 B 的已开放插件：在节点 A 聚合为 `plugin:<B.id>:<pluginId>`。

#### 移动端反向控制通道（`reverse_sse`）、快照衔接与本地分区

现有 AgentSwitch 协议（`packages/daemon/src/remote/app.ts`、`packages/ios-app/Sources/AgentSwitchKit/API/HTTPTransport.swift:90` 的 `PinnedSessionTransport`、`packages/android-app/kit/.../api/HTTPTransport.kt`）全部为 **Phone → Daemon 单向出站 HTTPS（固定服务端证书 + 设备 Bearer 令牌）**，手机无固定监听端口，无法被桌面主动拨号。移动端通道按以下四条契约实现：

1. **双端无推送前台基线 + 同版本快照衔接 SSE（消除拉单与建流空档）**：
   - 手机解锁进入前台后调用 `POST /edge/providers/register` 上报静态清单与动态运行态，再调用 `GET /edge/jobs/pending` 原子获取 `{ snapshot, cursor: S, jobs }`（与 SQLite 同一事务快照版本绑定），随后立即以 **`GET /edge/stream?after=S`** 建立 SSE 补发 `S` 之后的全部新增、取消与状态变更事件；
   - 若服务端日志已滚出、游标 `S` 过期或出现断档，客户端**先建立 SSE 缓冲新事件，再全量拉取最新快照并逐一核对本机全部未结 `jobId`**（确认已取消、已过期、结果已收或未知），**对账完成前严禁启动任何本机旧单**。
2. **认证心跳（禁止以 `/healthz` 或 `: ping` 注释判 `backhaulReady`）**：
   - `remote/app.ts:95,124` 的 `/healthz` 位于设备鉴权之前；现有 `api/terminals.ts:1148` 的 `: ping\n\n` 注释行会被两端解析器直接丢弃（`SSEParser.swift:61`、`SSEParser.kt:54`）。`backhaulReady` 必须由绑定 `(nodeId, deviceId, pairingEpoch, connectionEpoch)` 的认证往返确认（显式 `event: heartbeat` + 认证 `POST /edge/heartbeat` 回执），超期自动降为 `unknown`，旧连接代次绝不延续新连接。
3. **严格区分「收到待审通知」与「一次性开工许可」（防 SSE 半帧与失步误开工）**：
   - 基线 `SSEParser.swift`（`7c1726a1`）实测 34 处分片中有 26 处在事件未完整交付时即前移 `lastId`（`SSEParser.kt:52–54,72–81` 同理），故绝不把解析器 `lastId` 视为已收单；
   - 严格区分四步：① **通知落盘回执（`POST /edge/jobs/:id/notice-ack`）**：手机完整接收并原子持久化待审通知后才回执，**仅表示通知已达、绝不授予执行权**；② **前台审批提交（`POST /edge/jobs/:id/approval`）**：提交冻结审批快照，由 Daemon 执行条件 CAS 成功落库（写入 `approval_digest`、推进 `dispatch_epoch` 并置 `exec_lease_issued = 1`）后签发**一次性开工许可 `exec_lease`（绑定 `jobId + approvalDigest + pairingEpoch + dispatchEpoch + leaseExpiresAt`，且 `leaseExpiresAt <= min(job.deadline_at, grant.expires_at)`）**；③ 手机仅在收到服务端签发的有效 `exec_lease`、且实际开工前再次核对 `leaseExpiresAt` 未过期及无已知取消后，方可本地持久化去重并开工（若本地点了同意但审批 `POST` 丢失，或 Daemon 启动恢复/到期把未发许可的 `pending_approval`/`queued` 置为 `expired`，手机无有效 `exec_lease` 绝不凭旧通知回执开工；若许可已发但未确认停止或响应丢包，服务端与重连后只经 `reconciling` 对账，不误置 `expired`）；④ 结果经服务端持久化确认（`delivery_acked`）后才清理本地暂存。
4. **手机本地存储强分区 + 平台推送边界**：
   - `PairedMacs.swift:22–27` 与 `PairedMacs.kt:25–33` 在同证书指纹重配时会原位替换节点条目（`ServerProfile` 已存完整指纹与 `deviceId`）。因此手机本地游标、待审通知、审批状态、去重表与待上传结果必须按 **`(fullNodeFingerprint, deviceId, pairingEpoch)`** 严格分区（`connectionEpoch` 仅管当前流）：切节点 `A → B → A` 时不把 A 的数据发给 B，切回同一配对可补交；同一节点撤配再重配时 `pairingEpoch` 变化，新配对绝不继承旧单；
   - **iOS APNs**：现有 `packages/daemon/src/push/pusher.ts` 仅支持 iOS APNs Relay。扩展定向唤醒通知时须携带 `nodeFingerprint`、`route: "edge_job"` 与 `jobId`（适配 `Notifier.swift:131–141`，并收紧 `AppModel.swift:243–255`），点开后重新核对来源节点指纹、配对代次、任务状态与期限，绝不改投当前活跃的其他节点；通知本身绝不授权；
   - **Android**：现有 `FollowService.kt:111–126,195–232` 依赖通知许可与已有终端活动，无离线唤醒链路，**不得承担离线接新单**；双端均以解锁前台拉单为基线。

### 1.2 Layer 2：自描述能力清单（`CapabilityManifest`）与首次授权引导

每个内置能力或插件能力以声明式清单注册，其中静态契约由 `manifestHash` 锁定，动态运行态单独上报：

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
    "status": "needs_user_action",
    "reason": "local_network_or_target_approval_required"
  },
  "paramsSchema": { "...JSON Schema Draft 2020-12（仅收结构化 origin + 相对 path）..." },
  "resultSchema": { "...JSON Schema Draft 2020-12..." },
  "approvalTemplate": {
    "action": "Send {{method}} request to {{target.origin}}{{path}}",
    "extraFields": ["impactSummary"]
  }
}
```

- **三态运行可用性（解决首次申请死锁与 Apple TN3179 边界）**：
  - `available`：构建、OS、权限与范围均就绪；
  - `needs_user_action`：构建与 OS 支持，但系统权限未决定（如 Apple TN3179 下 iOS 无法通用查询本地网络权限状态）或首次目标待用户审批——**允许提交至 `pending_approval` 并在手机前台触发系统权限/审批引导，绝不直接放行业务动作**；
  - `unavailable`：构建不支持、系统限制、Bonjour 未声明或已被明确拒绝——直接拒绝调用并说明缺失项（单凭网络超时标 `unknown`，仅在有明确拒绝证据时标 `permission_denied`）。
- **审批必显项不可隐藏**：`approvalTemplate` 仅可附加脱敏说明，界面**强制展示**：`providerId`、`capabilityId`、`effectiveRisk`、`targetOrigin`、`targetIdentity`、`method`、**规范化动作路径与脱敏影响摘要**、具体 `credentialRef`（无则显式 `none`）、`ttl` 与 `requester`。
- **命名空间约定**：`pc.*`、`mobile.*`、`plugin.<vendor>.<name>`（严禁插件抢占 `pc.*`/`mobile.*`/`system.*`）。

### 1.3 Layer 3：四维独立状态、拆分 CAS 迁移表与持久化取消标志

#### 四维独立可观测状态

| 状态项 | 判定依据 | 禁止的误判 |
| --- | --- | --- |
| `backhaulReady` | 绑定 `(nodeId, deviceId, pairingEpoch, connectionEpoch)` 的认证往返仍在有效期内，超时降为 `unknown` | 禁用未鉴权 `/healthz`、SSE `: ping` 注释或信号图标 |
| `canAcceptNewJob` | 手机处于前台、**设备与 App 均已解锁**（核对 iOS `AppLock.swift:206–218` / Android `AppModel.kt:118–127`）且用户执行器开关开启 | 不可把「前台但 App 已锁」或「后台有存量任务在跑」视为可接新单 |
| `activeJobs` | 正在执行的存量 `jobId` 及其续跑资格（iOS 26+ `BGContinuedProcessingTask` 仅限用户前台发起且有真实进度的具体 `jobId`） | 不可因锁屏或 Live Activity 存活推定任务仍在跑 |
| `targetReachable` | 按 `(nodeId, deviceId, targetOrigin, networkEpoch, checkedAt)` 记录最近核验；未指定目标显示 `not_applicable`，过期/换网标 `unverified` | 注册时不可替未来任意目标报可达；不可复用另一任务的最近结果；`mobile.net.path` 严禁隐式探测 |

#### `EdgeJob` 状态机与分场景 CAS 迁移表

`execution_state` 枚举：`pending_approval` | `queued` | `accepted` | `running` | `reconciling` | `succeeded` | `failed` | `denied` | `canceled` | `expired` | `interrupted` | `unknown`。取消意图由独立持久化列 **`cancel_requested_at INTEGER`** 表达，与 `execution_state` 正交。

| 迁移 | 强制 CAS 条件（短事务内执行） | 关键语义 |
| --- | --- | --- |
| `pending_approval → queued`（管理审批/入队） | `execution_state='pending_approval' AND deadline_at > now AND cancel_requested_at IS NULL AND pairing_epoch=?` + 校验冻结审批快照与授权 | 写入 `approval_digest`、原子消费一次性审批令牌并递增 `dispatch_epoch`（`exec_lease_issued` 保持 `0`） |
| `queued → accepted`（或手机自批直达 `pending_approval → accepted`） | `execution_state='queued' AND deadline_at > now AND cancel_requested_at IS NULL AND exec_lease_issued=0 AND approval_digest IS NOT NULL AND dispatch_epoch=? AND pairing_epoch=?` | 仅抢到 1 行（`[1,0]`）的执行连接置 `exec_lease_issued=1` 并签发一次性 `exec_lease`（`leaseExpiresAt <= min(deadline_at, grant.expires_at)`）允许开工；执行端实际开工前须再核有效期与已知取消；手机经 `/approval` 自批可在单事务内完成快照写入、`dispatch_epoch+1` 与 `exec_lease_issued=1` |
| `accepted → running`（记录已开工证据） | `execution_state='accepted' AND exec_lease_issued=1 AND dispatch_epoch=? AND pairing_epoch=?` | **仅记录执行端回传的已开工事实，绝不据此签发或授予执行权**；已发许可未确认停止前只走 `reconciling` 对账 |
| `pending_approval / queued → expired`（定时到期） | `execution_state IN ('pending_approval','queued') AND deadline_at <= now AND exec_lease_issued=0` | 确认未签发执行权且到期后转终态 `expired` |
| `pending_approval / queued → expired`（Daemon 启动恢复） | `execution_state IN ('pending_approval','queued') AND exec_lease_issued=0`（**不查 `deadline_at <= now`**） | **在接流量、放开领单前执行**：对确认内存参数不可恢复的未发许可任务原子置 `expired`；已发许可（`exec_lease_issued=1`）绝不误置 `expired`，启动后仅转 `reconciling` 对账 |
| `accepted / running → reconciling`（锁屏/失联/许可丢包/取消超时） | `execution_state IN ('accepted','running') AND dispatch_epoch=?`（**不查 `deadline_at > now`**） | 挂起、断流、许可响应丢包或取消待确认先转待核对，不武断落终态 |
| `accepted / running / reconciling → succeeded / failed / canceled / interrupted / unknown`（终态收敛） | `execution_state IN ('accepted','running','reconciling') AND dispatch_epoch=? AND pairing_epoch=?`（**不查 `deadline_at > now`**） | 允许在 `deadline` 前已完成但因断网迟到的证据正常入库并返 `delivery_acked`；绝不再开工、不延长授权 |
| 已处于终态收到重复回包 | `execution_state IN (terminal_states)` | 仅返回幂等 `delivery_acked`，**严禁改写终态与结果** |

- **幂等与防并发双派**：`UNIQUE(requester_scope, idempotency_key)` 隔离不同发起方；同键同规范化 `request_digest` 返原任务，同键异参/异目标/异执行端返 **`409 Conflict`**；结果保留期（`result_expires_at`）独立于执行 `deadline_at`；副作用与本地结果落盘之间崩溃一律记 **`unknown`**。

### 1.4 Layer 4：极简 Agent MCP 桥（对齐 `roomKitClient.ts` / `api/rooms.ts` / `rooms/kit.ts`）

- **常驻 4 元工具（适配 `LISTS_ONCE`）**：`packages/daemon/src/api/rooms.ts:99` 的 `LISTS_ONCE = new Set(["codex", "opencode", "grok", "agy"])` 忽略 `notifications/tools/list_changed`。对齐 `packages/daemon/src/vault/passwordTools.ts:59` 约定：只要 Daemon 启用 Edge 子系统即常驻露出 4 个静态元工具，不随 `manifestHash` 推送 `list_changed`；仅在子系统 `0↔1` 开关变化时递增 `kit.version()`（`rooms/kit.ts:426`），保证 `packages/daemon/src/terminals/piExtension.ts:129-135` 正常注册。
- **修复 `RoomKit` 单扩展槽与 `hasRemote` 劫持**：现有 `/terminals/room` 位于 `packages/daemon/src/api/rooms.ts:1647`，`rooms/kit.ts:402,541` 的单一 `o.extra` 已被 `daemon.ts:541` 的 `passwordTools` 占用，且 `api/rooms.ts:1682-1724` 在 `hasRemote === true` 时拦截非特判工具。Phase 1 将 `RoomKit` 扩展槽重构为 **`extras: readonly KitExtra[]`** 并限定 `hasRemote` 仅拦截 `room_*` 工具（或增设 `/terminals/edge` 并同步放行 `packages/daemon/src/api/localAuth.ts:80-100`）。
- **硬控 `waitSec <= 25s`**：严格低于 `packages/daemon/src/terminals/roomKitClient.ts:25` 的 `CALL_WAIT_MS = 60_000`；超出 `waitSec` 或处于 `pending_approval` 立刻返回 `{ jobId, executionState, deliveryState, cancelRequested, hint }`，由模型改走 `edge_job` 轮询或取消。

| MCP 工具 | 用途 | 关键参数 |
| --- | --- | --- |
| `edge_list` | 列出本机、1-hop 配对节点、本机已授权手机及插件的四维状态与能力摘要 | `kind?`, `platform?`, `namespace?` |
| `edge_describe` | 按需获取指定 `providerId` + `capabilityId` 的完整静态 Schema、风险下限、限制与三态运行可用性 | `providerId`, `capabilityId` |
| `edge_invoke` | 向**显式指定**的 `providerId` 发起端侧调用（`waitSec` 默认 `10s`，上限 `<= 25s`） | `providerId`, `capabilityId`, `target?`, `params`, `timeoutSec?`, `idempotencyKey`, `waitSec?` |
| `edge_job` | 查询进度、分页读取脱敏分片结果，或设置取消请求（`cancel_requested_at`） | `jobId`, `action: "status" \| "result" \| "cancel"`, `cursor?`, `maxBytes?` |

- **严格 `requester_scope` 绑定（多群与跨节点隔离）**：
  - 本机终端发起：`local:terminal:<terminalId>:<sessionEpoch>`；若显式声明关联某群聊，核验 `(host, roomId, member, leaseEpoch)` 一致后**仅作为附加约束**追加（`+room:<host>:<roomId>:<member>:<leaseEpoch>`），**始终绑定终端+会话代次**，多群歧义时绝不借用任何群授权，换会话后旧结果不可读；
  - 跨节点节点 A 发起到节点 B：节点 B 强制以可信来源节点完整指纹与配对代次做前缀 **`node:<originNodeFp>:<pairingEpoch>:terminal:<terminalId>:<sessionEpoch>`**，确保节点 A 与节点 C 的同终端号/同幂等键完全隔离、互不可读不可撤。

---

## §2 安全模型、防 SSRF 与插件信任边界

安全边界由 **Daemon 策略引擎 + 最终拨号/执行端本地校验** 双重强制，绝不依赖提示词、模型自律或单一传输层假设。

### 2.1 路由 × 角色 × 资源归属矩阵

`packages/daemon/src/remote/routes.ts:325` 仅校验 `method + path`，`packages/daemon/src/core/caller.ts` 仅携带 `(deviceId, platform, role)`（**不含证书指纹**），且 `deviceStore.ts:15` 允许历史记录缺 `role`。Edge 路由一律执行下表，**历史缺 `role` 设备默认拒绝并引导重新配对**，节点调用禁止退回 `fromNode` 旧平台兜底：

| 路由 | 允许调用方 | 强制鉴权与资源归属校验 | 归属表 / 白名单 |
| --- | --- | --- | --- |
| `GET /edge/providers`、`GET /edge/grants`、`DELETE /edge/grants/:id`、`PATCH /edge/devices/:id`、`GET /edge/admin/pending`、`POST /edge/admin/jobs/:id/decision` | **仅本机管理端**（`127.0.0.1` + `localAuth` + 本机用户显式确认） | 本机 Mac UI / 无头 Linux `agentswitch edge approve` / 本机一次性 Web Console 专用；**绝不加入 `REMOTE_ROUTES`**；**严禁用 hook 令牌、普通 Mesh 代理（`api/nodes.ts:4–7`）或手机令牌访问或代批**；`/edge/admin/pending` 仅返回本机生成的最小脱敏摘要，不含参数包/结果引用/凭据 | 仅本地 `app` |
| `POST /edge/providers/register`、`POST /edge/heartbeat`、`GET /edge/stream`、`GET /edge/jobs/pending` | `caller.role === "phone"` 且 `edge_enabled === 1` | 仅可操作认证上下文派生出的**自身 `device:<caller.deviceId>`**；设备撤配后立即断开 SSE 并作废待开工任务 | `REMOTE_ROUTES` |
| `POST /edge/jobs/:id/{notice-ack,approval,progress,result}` | `caller.role === "phone"` 且 `edge_enabled === 1` | 核验 `job.provider_id === "device:" + caller.deviceId`、`pairing_epoch` 与 `dispatch_epoch`；`approval` 核验冻结审批快照并原子消费一次性令牌；撤配后旧卡重放一律拒绝 | `REMOTE_ROUTES` |
| `GET /edge/mesh/providers`、`POST /edge/mesh/jobs`、`GET /edge/mesh/jobs/:id`、`POST /edge/mesh/jobs/:id/cancel` | `caller.role === "node"`（**硬校验，不兜底**） | 经本机 `nodes/book.ts:128` `book.byInbound(caller.deviceId)` 取双向配对 `Peer` 的完整指纹，并用同一已认证 `caller.deviceId` 查本机 `edge_device_settings` 取当前 `pairingEpoch`，共同作为 `requester_scope` 前缀；A 仅可查/提交/取消自身任务，**绝不可看 B 的审批队列、不可改 B 授权、不可代 B 审批** | `REMOTE_ROUTES` |
| `POST /terminals/edge`（或扩展 `/terminals/room`） | 本机终端 MCP 桥 | 校验 per-terminal `AGENTSWITCH_TERMINAL_HOOK_TOKEN`，强制绑定 `(terminalId, sessionEpoch)` | 仅本地 `localAuth` 豁免 |

- **无头节点审批边界（v0 最小安全闭环）**：节点 B（含无头 Linux）上的任务只能由节点 B **本机**经 `localAuth` 管理通道（Mac 前台、Linux `agentswitch edge approve` CLI/TUI、本机 `agentswitch console`）由本地拥有者显式审批；v0 禁用任何普通 Mesh 代理代批与未定义的远端管理端代批——若节点 B 无可用本地审批人，返回 `approval_unavailable` 或限时待审至到期，绝不自动批准。

### 2.2 三级风险分级、冻结审批快照与身份防串权

| 风险级别 | 定义 | 默认审批策略 | 授权 / 冻结审批快照绑定项 |
| --- | --- | --- | --- |
| `observe` | 纯本机状态元信息（候选接口、硬件摘要），不碰外部目标、不读私密内容 | 需开启能力总开关；可按能力免单次确认 | `requester_scope + provider_id + pairing_epoch + capability_id + manifest_hash` |
| `scoped_read` | 对**可验证身份**的指定目标执行**协议语义确认的只读操作**（`net.diag`、已验只读 `GET`/`HEAD`、文件下载） | 首次必弹前台审批卡；未知服务 `GET` 显式标注「只读性未验证」 | 完整冻结快照：`requester_scope + pairing_epoch + network_epoch + provider_id + capability_id + manifest_hash + effective_risk + target_origin + target_identity + canonical_action_path + params_digest + credential_ref + credential_version + expires_at` |
| `mutating` | 任何写操作（`POST`/`PUT`/`DELETE`、上传文件/媒体、写剪贴板、触发快捷指令、设备控制）或无法验证只读性的通道 | **默认每次前台一次性确认**；仅允许显式短窗复用（≤10 分钟），重启/换网即失效 | 同上 + 强制短 TTL + 一次性令牌原子消费并在开工前重算比对 |

**四条安全铁律**：

1. **只读不可伪装**：盲转发加密字节流与未知语义服务不得伪称只读；文件下载（`scoped_read`）与向外上传（`mutating`）拆分能力与审批。
2. **自报 `service_id` 不作认证**：长期或带凭据授权要求 **HTTPS 证书 SHA-256 锚定（`tls_sha256`）** 或密码学身份；无身份验证的明文 HTTP 现场服务仅允许前台、单次、无凭据诊断（`credential_ref = "none"`），禁止持久授权与凭据注入。
3. **换网 / 重连 / 撤权 / 换账号立即失效**：换网、网络代次变化、证书变更、撤配或凭据版本变化（同站换账号/换密钥）均立刻作废旧授权并中止旧连接，开工与注入前必须重算审批快照比对。
4. **固定安全错误码防日志泄露**：`packages/daemon/src/remote/app.ts:176` 会记录远程响应 JSON 的 `error` 字符串，所有 `/edge/*` 远程错误响应仅返回固定枚举码（如 `edge_denied`、`edge_expired`、`edge_ssrf_blocked`、`edge_withheld`、`approval_unavailable`），绝不拼接 URL、主机名、参数或上游原文。

### 2.3 防 SSRF 与最终拨号者强约束

所有网络类能力（`net.diag`、`net.http`、`net.subscribe`、`file.download`/`upload`）不论在 PC、手机还是任何本地网关/代理，均在**最终拨号者**强制执行——**无法全部落实的平台传输（如始终自动跟随重定向的 iOS 后台 `URLSession`）一律禁用**：

1. **结构化输入与规范化**：仅收结构化 `origin` + 相对 `path`；规范化主机、端口与 IPv4/IPv6（展开 IPv4-mapped IPv6 如 `::ffff:127.0.0.1`，拒绝八进制/十六进制/缩写 IP、`user@host` 等歧义形式）。
2. **执行网络全量 DNS 预检（抗 DNS Rebinding & 混合双栈）**：在目标执行网络上解析全部 `A`/`AAAA`；**只要混入任意 1 个禁止地址，整次请求立即拒绝**。禁止集合包括：回环（`127.0.0.0/8`、`::1`）、本机全部活跃接口地址、未指定（`0.0.0.0/8`、`::`）、多播（`224.0.0.0/4`、`ff00::/8`）、链路本地与云元数据（`169.254.0.0/16`、`fe80::/10`、`fd00:ec2::254`），以及**运行时动态收集的全部本机/配对控制端口**（`daemon.ts:129,147,394`、`clash/phoneListener.ts:11` `4714`、`vault/modelGate.ts` 动态 `freePort()`、`keeper/plan.ts:13` 自定义端口、`nodes/book.ts` 配对端口）；现场私网仅放行本次明确批准的目标。
3. **固定已核 IP 拨号 + 发包前二次核验**：直连已核准解析 IP，保留原主机名作 TLS SNI、证书校验与 `Host` 头；建立连接后、写任何应用数据前再次核验实际对端 IP/端口。
4. **禁止一切隐式改道**：禁用**全部自动重定向（含同源与跨源）**、透明代理、未校验的重解析、自动重试及跨目标连接复用；**Android 现场网络**把 DNS、Socket 与连接池绑定到同一选定 `android.net.Network` 对象，该网络丢失立即停止，**严禁沿用 `HTTPTransport.kt:280–295` 默认网络回退与 `:408–433` GET/HEAD 自动重试**。

### 2.4 凭据注入与双层脱敏（对齐 Daemon 实码与 `secret-gate`）

实码核对：`redact.Redactor` 在 Python `packages/secret-gate/secret_gate/redact.py:83`，Daemon TS 内无内建 `Redactor`，且现有 `secret_http` 未实现固定拨号 IP 与网络代次校验。冻结如下契约：

1. **固定槽位凭据注入**：凭据仅可在已过 §2.3 校验与 TLS 核验的连接内按固定槽位（`Authorization: Bearer` / `Basic`）注入，禁任意自定义凭据头、禁共享 Cookie、禁 URL 携密文、**严禁任何插件拿到明文**；每个凭据绑定具体 `credential_ref + credential_version`（换账号或旋转密钥即失效旧授权）。
   - **移动端现场凭据**：优先使用目标服务签发给手机的受限只读凭据；iOS 用 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`；Android **不可沿用未设解锁条件的 `KeystoreTokenVault.kt:67–71`**，须独立配置 `KeyGenParameterSpec` 解锁要求（如 `setUnlockedDeviceRequired(true)`），锁屏不可读时暂停并提示解锁；
   - **PC 端凭据**：Phase 1 对接本机 `PasswordBook`（按 `host:port` + 条目 ID/版本绑定，仅在校验过的 TLS 拨号连接内按需解封单条注入，绝不解封整本）；未来接入 `secret-gate` 服务账户隔离须先补齐固定拨号 IP 与网络代次 IPC，不可用时 fail-closed 拒绝带凭据任务。
2. **执行端先本地投影脱敏 + Daemon TS `EdgeRedactor` 纵深兜底**：
   - 手机本地凭据仅手机知晓：**执行端在缓存、上传、推送、写日志之前**必须按 `resultSchema` 允许字段投影，并按当次注入凭据在受信边界内派生的匹配规则脱敏响应头、正文、分片拼接边界、进度与异常；**带凭据的不可检二进制默认扣下（`edge_withheld`）**；
   - Daemon 在 `packages/daemon/src/edge/redact.ts` 实现独立 TS **`EdgeRedactor`**，消费 `RedactionStore` 词表/正则以及**当次任务在受信边界内注入凭据派生的多编码/大小写/4 字符片段规则**（绝不拿 `PasswordBook` 密文本身去匹配明文，也不解封整本密码本），遇超限或脱敏异常 fail-closed 扣下。

### 2.5 插件信任边界与 OS 级隔离（Phase 3 前不开放第三方插件）

**明确红线：`0600` 权限与环境变量删项不是沙箱。** Phase 1–2 仅允许内置 `pc.*`/`mobile.*`；Phase 3 开放本地插件须全部满足以下 OS 级约束，任一宿主无法保障即禁用插件：

1. **不可换整包与零 TOCTOU**：仅允许用户通过设置或 `agentswitch plugins add` 安装至固定可信目录（纳入 `packages/daemon/src/core/protected.ts:47` 的 `terminalProtected()` 与 `defaultProtected().readDenied`）；哈希校验覆盖可执行入口、解释器与全部依赖；启动时**逐级拒符号链接（`O_NOFOLLOW`/`lstat`）**，校验与执行同一不可换对象；任何变更须重批。
2. **OS 级低权沙箱**：独立低权限 OS 隔离环境，默认**无网络、无宿主文件/令牌读写、关闭全部继承句柄**，出网仅走 Daemon 受控代理（全走 §2.3）。
3. **风险只升不降**：绑定 `(pluginId, capabilityId, version, manifestHash, approvalRiskFloor)`，严禁插件降报风险或篡改审批必显项。
4. **RPC 守卫**：逐帧校验 `(processEpoch, jobOwnership)`、帧/总量字节上限与**硬绝对截止时间 `deadlineMs`**（`job/progress` 不可无限续命）；取消超时未收敛强杀子进程并记 **`unknown`**（绝不误报 `canceled`），连续崩溃熔断禁用。

---

## §3 内置能力蓝图（PC 端侧 + 移动端）

### 3.1 PC 端侧内置 Provider（Mac & Linux）

| 能力 ID | 适用平台 | 风险级 | 能力说明 | 分期 |
| --- | --- | --- | --- | --- |
| `pc.system.info` | Mac / Linux | `observe` | 脱敏本机概览：OS/架构、网络接口与私网段、磁盘余量、关键运行时健康态 | Phase 1 |
| `pc.net.diag` | Mac / Linux | `scoped_read` | 按 §2.3 执行 DNS、TCP、TLS 证书指纹与分阶段耗时诊断 | Phase 1 |
| `pc.net.http` | Mac / Linux | `scoped_read` / `mutating` | 按 §2.3/§2.4 发起受控 HTTPS/HTTP 请求；禁全部自动重定向与跨目标复用 | Phase 1 |
| `pc.clipboard.read` / `write` | Mac（Linux 可选） | `scoped_read` / `mutating` | 带本机前台确认的剪贴板读写（读取过 `EdgeRedactor`） | Phase 2 |
| `pc.mac.shortcuts` | Mac | `mutating` | 仅限用户白名单内 macOS Shortcuts 触发（枚举 `observe`，执行须审批） | Phase 2 |
| `pc.mac.notify` | Mac | `observe` | 向指定 Mac 发系统通知（带来源会话标识与限流） | Phase 2 |
| `pc.capture.screen` | Mac | `scoped_read` | 带前台确认的受控窗口/屏幕截图（非浏览器调试用） | Phase 2 |

### 3.2 移动端内置 Provider（iPhone & Android 同构契约）

| 能力 ID | 风险级 | 能力说明与平台边界 | 分期 |
| --- | --- | --- | --- |
| `mobile.net.path` | `observe` | 仅上报已有观测（`NWPath` / `ConnectivityManager` 候选接口、变化时间、AS 回程状态），**严禁隐式探测** | Phase 1 |
| `mobile.net.diag` | `scoped_read` | 对用户指定地址（或有限已声明 Bonjour 类型，保留手动入口）按 §2.3 分阶段回报 DNS/TCP/TLS 指纹与耗时；复用连接缺失握手不填 0 | Phase 1 |
| `mobile.net.http` | `scoped_read` / `mutating` | 对已授权 HTTPS 服务（明文默认关闭，仅限无凭据单次诊断）执行单次请求，执行端先本地投影脱敏，**禁用一切自动重定向**（禁用 iOS 后台 `URLSession`） | Phase 1 |
| `mobile.net.subscribe` | `scoped_read` | 限时（≤120s）WS/SSE 订阅，按真实完成条数报进度，受条数/字节/绝对时限约束；未知总量事件流不承诺后台常驻 | Phase 2 |
| `mobile.file.download` / `mobile.file.upload` | `scoped_read` / **`mutating`** | 下载与上传独立能力与审批：下载限大小与 SHA-256；向外上传按 `mutating` 单独确认 | Phase 2 |
| `mobile.job.offline_bundle` | `scoped_read` | **严格区分「联网时签发的限时只读计划」与「到现场核验目标后本机重批的本次授权」**：两者均有效才可执行，禁止沿用旧网络代次授权（需实时撤销的任务禁离线）；切热点照常触发换网失效，提供本地停止按钮，离线取消标 `cancel_requested_at` 待确认，回网后仅对账补交；**离线许可契约未落实前该能力保持 `unavailable`** | Phase 2 |

**平台权限与清单策略**：

- **iOS**：更新 `packages/ios-app/App/Info.plist:48–58` `NSLocalNetworkUsageDescription` 覆盖现场服务；缺声明的 Bonjour 类型自动裁为 `unavailable`；不申请 `com.apple.developer.networking.multicast`、不做周边 Wi-Fi 扫描、不做锁屏常驻 `NWListener` 入站回调。
- **Android**：`targetSdk = 36` 默认禁明文，Phase 1 用两套受控 HTTPS 服务验收且**不提前申请 `ACCESS_LOCAL_NETWORK`**；为 Android 17（`targetSdk >= 37`）预留运行时授权分支，拒绝/撤销时同步回归原 AS 节点连接。

---

## §4 插件扩展协议（Plugin Provider v0，Phase 3 开放）

### 4.1 目录布局与声明文件

```
$AGENTSWITCH_HOME/plugins/       # 纳入 core/protected.ts 禁读/禁写保护
  registry.json                  # 已批准插件、开关、整包 SHA-256 与 approvalRiskFloor
  <plugin-id>/
    manifest.json                # 静态能力清单与权限声明
    bundle/                      # 不可变入口与解释器依赖（逐级拒符号链接）
```

### 4.2 进程间 JSON-RPC 2.0 协议（NDJSON over stdio / 0600 Unix Socket）

| 方向 | 方法 | 说明 |
| --- | --- | --- |
| Daemon → Plugin | `initialize` | 传协议版本、独立 `0700` 沙箱目录、`processEpoch`；核对静态 `manifestHash` |
| Daemon → Plugin | `health/ping` | 周期探活，校验 `processEpoch` |
| Daemon → Plugin | `job/start` | 传 `jobId`、`processEpoch`、`capabilityId`、已校验 `params`、硬绝对 `deadlineMs`（**不含明文凭据**） |
| Plugin → Daemon | `job/progress` | 校验 `(processEpoch, jobOwnership)` 后更新进度（**不可延长 `deadlineMs`**） |
| Daemon → Plugin | `job/cancel` | 请求取消指定 `jobId`；宽限期（5s）未收敛强杀子进程并把任务标 **`unknown`**（绝不误报 `canceled`） |
| Plugin → Daemon | `job/complete` | 校验 `(processEpoch, jobOwnership)` + 帧/字节上限 + `EdgeRedactor` 脱敏后落库并回传 |
| Daemon → Plugin | `shutdown` | 优雅退出 |

### 4.3 跨节点 1-hop 插件透传

节点 B 上已批准并显式允许 Mesh 暴露的插件注册在节点 B `EdgeRegistry`；节点 A 经 1-hop `GET /edge/mesh/providers` 聚合为 `plugin:<B.id>:<pluginId>`，审批与执行全部发生在节点 B 本机。

---

## §5 现有模块对接与数据模型

### 5.1 仓库模块锚点与增量改动点

| 模块 | 现有文件 | 增量职责 |
| --- | --- | --- |
| Daemon 核心 | 新增 `packages/daemon/src/edge/`（`types.ts`、`registry.ts`、`policy.ts`、`ssrf.ts`、`redact.ts`、`jobs.ts`、`store.ts`、`pcProvider.ts`、`pluginHost.ts`） | Provider 注册表、四维状态、策略与冻结审批快照、最终拨号 SSRF 守卫、TS `EdgeRedactor`、分场景 CAS 状态机与 PC 内置能力 |
| Daemon HTTP 与远端白名单 | `packages/daemon/src/api/edge.ts`、`packages/daemon/src/remote/routes.ts`、`packages/daemon/src/remote/app.ts`、`packages/daemon/src/api/localAuth.ts`、`packages/daemon/src/nodes/book.ts:128` | 按 §2.1 矩阵拆分本机管理/审批路由与最小远端白名单；强制 `Device.role` 与 `byInbound` 完整指纹校验；远端仅返固定安全错误码 |
| 受保护目录 | `packages/daemon/src/core/protected.ts:47` | 将 `$AGENTSWITCH_HOME/plugins/` 与 `$AGENTSWITCH_HOME/edge/` 加入 `terminalProtected()` 与 `defaultProtected().readDenied` |
| Agent MCP 桥 | `packages/daemon/src/api/rooms.ts:99,1647,1682-1724`、`packages/daemon/src/rooms/kit.ts:402,426,541`、`packages/daemon/src/terminals/roomKitClient.ts:25`、`packages/daemon/src/terminals/piExtension.ts:129-135` | `RoomKit` 改 `extras[]`；`hasRemote` 仅拦 `room_*`；常驻 4 元工具适配 `LISTS_ONCE`；`waitSec <= 25s`；支持 `edge_job` 分片分页 |
| 推送与唤醒 | `packages/daemon/src/push/pusher.ts`、`packages/ios-app/App/Sources/Live/Notifier.swift:131-141`、`packages/ios-app/App/Sources/AppModel.swift:243-255` | 双端无推送前台拉单基线；iOS 新增带 `nodeFingerprint` + `edge_job` 路由的可选唤醒通知并核验来源节点 |
| 凭据与安全边界 | `packages/daemon/src/vault/passwords.ts`、`packages/daemon/src/vault/words.ts`、`packages/secret-gate/BOUNDARY.md` | TS `EdgeRedactor` 按当次注入值派生规则+词表；Phase 1 同步更新 `BOUNDARY.md` 与边界测试 |
| Mac & 无头 Linux | `packages/mac-app/Sources/AgentSwitchMac/`、`packages/daemon/src/cli.ts`、`packages/daemon/src/tui/` | Mac `Edge Tools` 设置与本机前台审批卡（遵循 `docs/design-rules.md`）；无头 Linux 提供 `agentswitch edge approve/grants` 与本机 `agentswitch console` 审批 |
| iOS 客户端 | `packages/ios-app/Sources/AgentSwitchKit/Edge/`、`App/Sources/Edge/`、`App/Info.plist:48-58` | 独立现场网络栈（与 `HTTPTransport.swift` / `EndpointSelector.swift` / `CertificatePin.swift` 隔离）、`(fullNodeFingerprint, deviceId, pairingEpoch)` 本地分区、`pending` 快照游标衔接 SSE、AppLock 校验、本地投影脱敏 |
| Android 客户端 | `packages/android-app/kit/.../edge/`、`app/.../edge/` | 与 iOS 同构移植；现场 DNS/Socket/连接池绑定单 `Network`（禁 `HTTPTransport.kt:280–295,408–433` 回退重试）；现场凭据独立 Keystore 解锁策略；`targetSdk 36/37` 分支 |

### 5.2 SQLite 数据表草案（置于现有 `agentswitch.db`）

```sql
-- 已配对设备与入站节点的端侧执行器开关、配对代次与连续事件游标（以已认证 device_id 为键，默认关闭）
CREATE TABLE IF NOT EXISTS edge_device_settings (
  device_id TEXT PRIMARY KEY,
  edge_enabled INTEGER NOT NULL DEFAULT 0,
  pairing_epoch TEXT NOT NULL,
  event_seq INTEGER NOT NULL DEFAULT 0,
  last_acked_event_seq INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);

-- 范围化授权表（完整绑定主体、配对/网络代次、清单、目标身份、动作、凭据引用与版本）
CREATE TABLE IF NOT EXISTS edge_grants (
  id TEXT PRIMARY KEY,
  requester_scope TEXT NOT NULL,       -- [node:<fp>:<pe>:]terminal:<tid>:<se>[+room:<host>:<rid>:<m>:<le>]
  provider_id TEXT NOT NULL,
  pairing_epoch TEXT NOT NULL,
  network_epoch TEXT,
  capability_id TEXT NOT NULL,
  manifest_hash TEXT NOT NULL,
  effective_risk TEXT NOT NULL,        -- observe | scoped_read | mutating
  target_origin TEXT,
  target_identity TEXT,                -- 如 tls_sha256:<hex>（不接受自报明文 service_id）
  allowed_methods TEXT,                -- JSON 数组，如 ["GET","HEAD"]
  action_path_scope TEXT,              -- 规范化动作路径前缀/模板
  params_scope_digest TEXT,
  credential_ref TEXT NOT NULL,        -- none | local:<ref> | vault:<id>
  credential_version TEXT NOT NULL,    -- none | <version/keyHash>
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  revoked_at INTEGER
);

-- 端侧任务主表（组合幂等键 + 分场景 CAS + 独立取消标志 + 独立结果保留期）
CREATE TABLE IF NOT EXISTS edge_jobs (
  id TEXT PRIMARY KEY,
  requester_scope TEXT NOT NULL,
  idempotency_key TEXT NOT NULL,
  request_digest TEXT NOT NULL,        -- 调用入参规范化摘要（用于同键异参 409 Conflict 判重）
  approval_digest TEXT,                -- 冻结审批快照规范摘要（审批落库时写入，覆盖主体/代次/目标身份/清单/风险/动作路径/参数/凭据引用+版本）
  provider_id TEXT NOT NULL,
  pairing_epoch TEXT NOT NULL,
  dispatch_epoch INTEGER NOT NULL DEFAULT 0,
  exec_lease_issued INTEGER NOT NULL DEFAULT 0,
  capability_id TEXT NOT NULL,
  manifest_hash TEXT NOT NULL,
  requester_terminal_id TEXT NOT NULL,
  requester_session_epoch TEXT NOT NULL,
  requester_room_id TEXT,
  requester_handle TEXT,
  target_origin TEXT,
  execution_state TEXT NOT NULL,       -- pending_approval|queued|accepted|running|reconciling|succeeded|failed|denied|canceled|expired|interrupted|unknown
  delivery_state TEXT NOT NULL,        -- pending|delivered|acked
  cancel_requested_at INTEGER,         -- 独立持久化取消请求时间（正交于 execution_state）
  last_completed_step TEXT,
  result_path TEXT,                    -- 受保护 edge/results/ 下相对路径
  result_expires_at INTEGER,           -- 独立于 execution deadline_at 的结果保留截止时间
  result_summary TEXT,
  error_code TEXT,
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
  actor TEXT NOT NULL,
  event TEXT NOT NULL,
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
| **Phase 1（骨架 + 最小闭环）** | ① Daemon `src/edge/`（SSRF 守卫、TS `EdgeRedactor`、分场景 CAS、`core/protected.ts`）+ `/edge/*` + `RoomKit` `extras[]` 4 元工具；② PC 内置 Provider（`pc.system.info`/`pc.net.diag`/`pc.net.http`）与 Mac/无头 Linux 本机审批；③ iOS & Android 内置 Provider（`mobile.net.path`/`mobile.net.diag`/`mobile.net.http`）与前台审批卡；④ 同步更新 `BOUNDARY.md` | 下表 A/B 全部 Phase 1 安全、并发、PC 与真机用例全绿 |
| **Phase 2（增强交互与 PC 特色能力）** | ① 移动端 `mobile.net.subscribe`、`mobile.file.download`/`upload`、`mobile.job.offline_bundle`（只读计划+现场重核重批）；② Mac `pc.mac.shortcuts`、`pc.clipboard.*`、`pc.mac.notify`、`pc.capture.screen`；③ 1-hop `mesh-peer` Provider 聚合 | 真机换网/离线热点重核/上传审批与 1-hop 跨节点验收全绿 |
| **Phase 3（OS 隔离本地插件生态）** | OS 级低权 `PluginHost`（整包校验+逐级拒符号链接）、`agentswitch plugins` CLI/UI 与 1-hop 插件透传 | 篡改/TOCTOU/降报/越权/崩溃/无限续命测试全绿 |

### 6.2 综合验收矩阵

#### A. 安全、并发、PC 端侧与插件验收

| 类别 | 验收场景 | 通过标准 |
| --- | --- | --- |
| **防 SSRF 与最终拨号** | DNS 重绑定换答、混合双栈（公网 + `::ffff:127.0.0.1`）、自定义/动态控制端口（含 `4714` 与 `modelGate` 随机端口）、同源与跨源 `302` 重定向 | **被禁止的目标收到 0 请求**；固定 DNS 后仅已核准地址可收到请求；`302` 原站最多 1 次、跳转目标 0 次 |
| **角色、跨节点与审批主权** | 缺 `role` 设备调用 `/edge/*`；节点 A 与 C 同终端号/同幂等键互访；节点 A 试图看 B 审批队列或用节点令牌代批；撤配后旧审批卡重放；同群换会话查旧结果 | A/C 互不冲突且互读/撤拒；节点令牌看不到 B 审批队列且不可批准；撤配后旧卡重放失败；同群换会话不继承授权也不读旧结果 |
| **冻结审批快照与凭据** | 同站换账号（`credential_version` 变更）、同 IP 换现场、改动动作路径/参数；响应头/正文/压缩超限/跨片边界/异常回显密码；带凭据不可检二进制 | 任一快照字段变更旧批立即失效；执行端先脱敏/扣下 + Daemon `EdgeRedactor` 兜底；缓存/上传/推送/日志（含 `remote/app.ts:176`）零明文泄露 |
| **分场景 CAS 与时序** | 两终端同 `idempotency_key`；同主体异参；双并发 SSE 抢 `queued`；`t=99` 完成 `t=101` 迟到回传（`deadline=100`）；`t=100` 到期转 `expired`；未到期（`t=95 < 100`）重启丢参数时启动恢复 CAS；`cancel_requested_at` 落盘后 Daemon 重启；本地点同意但审批 POST 丢失后尝试凭旧通知回执开工 | 异主体不冲突、同主体异参 `409`；抢单 `[1,0]`；迟到证据成功落库并 ACK、到期转 `expired`；重启未到期时未发许可任务原子转 `expired` 领单 `0` 行、已发许可者保留对账不误过期；重启后取消标志仍阻领单；无 `exec_lease` 绝不开工；终态重复回包不改写 |
| **PC 与无头 Linux** | Mac 与无头 Linux 执行 `pc.system.info`/`pc.net.diag`/`pc.net.http`，经 Mac 弹窗 / `agentswitch edge approve` 审批；在 `LISTS_ONCE` CLI（Codex/OpenCode/Grok/agy）、`pi` 与跨节点群聊调用 4 元工具 | 审批严格在本机 `localAuth` 完成，无可用审批人返 `approval_unavailable` 或待审到期；6 家 CLI 全部正常调用 |
| **插件沙箱（Phase 3）** | 校验后换文件/符号链接、降报风险、上报未批能力、进度无限续命、取消超时/崩溃 | 全部拒绝或按硬绝对 `deadlineMs` 强杀标 `unknown`（绝不误报 `canceled`），不影响 Daemon 其余业务 |

#### B. 移动端真机与协议验收（分开记录 iPhone 与 Android；iOS 后台测试须脱离 Xcode 调试器）

| 阶段 | 操作 | 通过条件 |
| --- | --- | --- |
| 1 | 固定两端构建，接入两个受控 HTTPS 服务，换数据格式 | 仅调整桌面解析；缺声明的发现类型标 `unavailable`，不新增隐式探测 |
| 1 | iOS 回程可用但局域网权限未决定时首次从手机前台申请、拒绝、允许、撤销；Android `targetSdk 36` 与 `targetSdk >= 37` 分支分别覆盖 | 未决定时标 `needs_user_action` 走前台引导；仅在明确拒绝证据下报 `permission_denied`，单凭超时标 `unknown`；另回归原 AS 连接 |
| 1 | 枚举拉取 `pending` 快照与 SSE 建流相对「新增 B、取消 A」的全部 6 种时序；SSE 下行存活但无法 POST；旧连接迟到回复；半帧断流 | 6 种时序下按游标 `S` 与 `stream(after=S)` 全部一致零漏单、已取消 A 绝不开工；回程过期降 `unknown`；新连接拒旧代次 |
| 1 | 无通知权限、Android 无终端运行、iPhone 当前看节点 B 时收到节点 A 待办提示；切 `A → B → A` 与 A 撤配重配 | 前台可查原节点待办，绝不误投 B；`A → B → A` 同配对可补交，A 撤配重配因 `pairingEpoch` 变化绝不继承旧单 |
| 1 | 手机前台但 App 已锁；锁屏时比较已有连接与需重读凭据的新连接 | 不接新单、不泄露详情；解锁前不可读的资料不降级；锁屏本身先标 `reconciling` 不决定任务终态 |
| 1 | 同接口同 IP 换现场且证书改变；VPN 重叠、访客隔离网与无外网热点加蜂窝 | 目标、回程、接单资格独立报告；现场链路断开后不切默认网继续旧请求 |
| 1 | 任务已送到目标时杀进程；结果已落盘但回传确认丢失 | 前者标 `unknown` 先核实，后者只补回传；取消与超时都不伪报现场已撤回 |
| 2 | 切热点测试离线只读计划：计划到期、离线撤销与用户本机停止 | 联网限时只读计划与现场核验本机重批均有效才执行（禁沿用旧网络授权），过期不执行；`cancel_requested_at` 待确认与已停止有区分，恢复后仅对账补交；离线许可契约未落实前该能力保持 `unavailable` |
| 2 | 无事件订阅超时、下载与外发上传审批分离、同源及跨源重定向 | 限时可结束；上传按 `mutating` 单独确认；不自动跟随任何跳转，无法落实的传输禁用 |
