# Changelog

## v1.8.10

- **Grok Full Parity & ACP Support (Daemon, macOS, iOS & Android)**:
  - Adds native Grok ACP mode (`grok agent --no-leader stdio`) in Daemon and macOS `Settings › Agents` (with per-node `AcpRow` state isolation when switching nodes): enforces protected paths across every permission mode (including `bypass` / `--always-approve`) via a per-terminal `0600` `--plugin-dir` `PreToolUse` hook (guarding `hookCwd`, `spawn_subagent` `cwd` including ancestors, omitted-`path` `grep`/`list_dir`, and `use_tool` unwrapping), enforces approval cards in `manual` mode while overriding `always_approve = true` via `GROK_CONFIG`, passes the Chatroom Kit over ACP `mcpServers` without leaking hook tokens into sessions or mutating `GROK_HOME/hooks/agentswitch.json` or `config.toml`, and confirms runtime `/effort` switches via `AcpEffortResult` so unsupported models reject cleanly without mutating stored state.
  - Completes Grok parity across Simple View, live context meter & Grok 1.0.122 working-line progress, Last Turn Changes diff views on macOS/iOS/Android (excluding failed/cancelled edits), Continue As & Batch Continue As with cross-`GROK_HOME` session migration and rollback, shared trusted-folder propagation (preserving explicit `trusted = false` across all TOML key styles), and in-place `/rewind` (`rewind_marker`) sync across paging, cold/hot search, and oversized-line boundaries.
- **Mobile Edge Tools Activity Pill & Recent Activity Log (iOS & Android)**:
  - Adds a privacy-minimized, zero-persistence foreground floating activity pill (Classic & Pixel themes) on iOS and Android displaying live Edge Tools execution, burst coalescing (`×n`), worst-outcome attribution (`BLOCKED > FAILED > SUCCEEDED > CANCELED`) bound to its originating capability, strict 7-capability allowlist sanitization, and immediate clearing on Mac switch, disable, revoke, lock, or backgrounding.
  - Adds an in-memory `Settings › Edge` Recent Activity log (latest 30 entries, newest-first, in-place status upgrade, sanitized detail view, one-tap Clear suppressing late in-flight resurrection) and one-tap jump from the floating pill directly to the log section.
- **Cross-Node Remote Seat Auto-Follow & Session Record Hardening (Daemon, macOS, iOS & Android)**:
  - Cross-node Chat Room remote seats now automatically follow resumed sessions on peer nodes with lease-epoch fencing, multi-hop session ownership verification, persistent `pendingSessionId` across restarts and peer upgrades, and verified old-peer fallback rebinding.
  - Reflects Antigravity (`agy`) in-place `/rewind` accurately in Simple View `readRecord` and `watchRecord` (including rewind-to-0 past 512 KiB), and hardens `earlier()` pagination across macOS, iOS, and Android with monotonic `pageEpoch`/request tokens and `ReadCoalescer` bypass on paginated `before != nil` reads while preserving active-turn in-place tail updates.
- **UI Polish & CI Reliability (macOS, Daemon & Android)**:
  - Eliminates hard holiday sky seams below the garland across macOS Rooms, Simple View, and Settings.
  - Eliminates concurrency timing flakes in Android `EdgeV1bTunnelTests` and batches `agyRewindRecord` test seeding inside a SQLite transaction for reliable CI runs.

## v1.8.9

- **Edge Tunnel Opt-In Cellular & Public Egress (Daemon, iOS & Android)**:
  - Adds a default-OFF Settings toggle (`Allow Jump Tunnels over Public / Cellular Networks`) on iOS and Android with two-layer explicit foreground consent and immediate epoch-based revocation of non-`lan_only` tunnels when turned off (without interrupting existing `lan_only` tunnels).
  - Supports `egressMode` (`lan_only` | `public_only` | `lan_and_public`, defaulting to `lan_only` for full backward compatibility with `v1.8.8`): cellular requests clearly disclose public-egress scope and potential mobile data usage, Wi-Fi requests default to `lan_only` with a per-tunnel default-OFF public opt-in, and both Daemon and mobile clients independently enforce hard ACLs blocking loopback, link-local/cloud metadata, CGNAT (`100.64.0.0/10`), Fake-IP (`198.18.0.0/15`), multicast, phone local IPs across all interfaces, and paired Mac control ports.
  - Surfaces clear, per-tunnel unacknowledged rejection notices (including against older `v1.8.8` Daemons returning HTTP 400 or omitting `egressMode`) across banners and Edge Settings without cross-tunnel mix-ups or post-dismissal resurfacing.
- **Edge Tunnel Compliant Keep-Alive, Live Activity & IP-Literal TLS SNI Fix (iOS & Android)**:
  - **Android**: Adds per-tunnel default-OFF opt-in background/screen-off keep-alive via `FollowService` (`FOREGROUND_SERVICE_CONNECTED_DEVICE` with bounded `PARTIAL_WAKE_LOCK`, zero terminal polling when idle, immediate fail-closed revocation on App Lock or service termination, and a privacy-minimized ongoing notification showing only active count, remaining TTL, and a scope-accurate `Stop` / `Stop All` action).
  - **iOS**: Adds a ≤25s brief-background grace window for unlocked active tunnels (`beginBackgroundTask` + `CLOCK_MONOTONIC_RAW` inline deadline; zero grace on lock, App Lock, network change, or pending/in-flight requests), a per-tunnel default-OFF keep-screen-awake toggle, a dedicated privacy-minimized Dynamic Island / Lock Screen Live Activity (`EdgeTunnelLiveActivity`) with one-tap `agentswitch://edge-tunnel/stop`, and an RFC 6066 fix skipping TLS SNI for IPv4/IPv6 literals so pinned self-signed LAN TLS targets work reliably.
- **New Year Fireworks Continuity & macOS Simulated Live Activity Avatar Fix (macOS & iOS)**:
  - Replaces `beginTime` resets on window/app switching with Core Animation QA1673 pause/resume (`speed = 0` + `timeOffset`) plus a bounded continuous process phase and advancing seed, eliminating firework restarts from frame 0 while preserving zero-CPU pause, zero-size recovery, and existing holiday scheduling.
  - Removes the outer `.clipShape(Circle())` around `RoomFaceView` in macOS `IslandAvatar` (keeping circle clipping strictly on `AgentLogo`) and disables holiday hats on 2×2 room mosaic tiles so New Year stars and Christmas hats render completely unclipped in the menu-bar simulated Live Activity.

## v1.8.8

- **Edge Tools Composable Mobile Network Primitives (`v1a` — Daemon, iOS & Android)**:
  - Extends `mobile.net.path` with non-PII physical Wi-Fi subnet/gateway/DNS/VPN-Lockdown metadata and local network permission status (zero SSID/MAC/Location PII).
  - Adds four composable no-credential L3/L4 primitives (`mobile.net.tcp_batch`, `mobile.net.tcp`, `mobile.net.dns`, `mobile.net.udp`) with `host_port` targets, physical Wi-Fi interface binding around VPN/Fake-IP, phone-side hard ACLs, and non-reusable revocation epochs across screen lock, backgrounding, permission denial, and network transitions.
  - Exposes a local-only scriptable CLI (`$AGENTSWITCH_EDGE_CLI` via `POST /terminals/edge`) bound strictly to each terminal's live session generation, alongside eager session-switch revocation and uncapped disconnect/disable job cleanup.
- **Edge Tools Reverse Jump-Host L4 TCP Tunnel (`v1b` — Daemon, iOS & Android)**:
  - Implements zero-new-dependency pinned `wss://` 9-byte binary TCP multiplexing (`OPEN`/`DATA`/`WINDOW`/`FIN` half-close/`RST`/`PING`/`PONG` with 64 KiB initial window, 256 KiB overflow cap, and 16-stream concurrency cap) without occupying short-job slots.
  - Enforces strict user consent and isolation: jump tunnels are default OFF, require explicit foreground confirmation on the phone (showing Mac name, terminal label, active private Wi-Fi subnet, and TTL) with an always-visible top banner `Stop` / `Stop All` kill-switch that never auto-reopens, and keep tunnel state & single-use `attachToken` strictly in memory.
  - Zero extra Mac listening ports and zero SOCKS5 password issuance: terminals consume active tunnels through Daemon's existing loopback listener (`GET /terminals/edge/tunnel-stream`) via `edgeCli tunnel open|status|close|stdio|http` (`stdio` works natively with `ssh -o ProxyCommand`), with hardware sleep-inclusive monotonic clocks (`CLOCK_MONOTONIC_RAW` on macOS/iOS, `SystemClock.elapsedRealtime()` on Android, `/proc/uptime` on Linux) checked synchronously ahead of timers.
- **New Year's Day 3-Level GPU Physics Fireworks (macOS & iOS)**:
  - Upgrades New Year's Day fireworks to native 3-level `CAEmitterLayer` GPU physics particles (launch → 3D burst → gravity-driven willow trails) with shared sRGB sprite caching, title/content corridor avoidance, zero-size recovery, and zero changes to existing holiday scheduling, persisted state, or `Jan 2 00:00` auto-revert logic.
- **Android Self-Update Support & CI Guard**:
  - Adds GitHub Releases self-update check, SHA-256 verification, cache hold protection, and fail-closed APK signature/version verification in the Android client; release tags skip Android CI and APK publication cleanly while formal Android release signing secrets remain unconfigured (`v1.8.8` publishes macOS + Linux packages and iOS TestFlight Build 90).

## v1.8.7

- **Antigravity (`agy`) Chat-Only Rewind for Subagent Conversations (Daemon)**:
  - Chat Room recall and standalone terminal Rewind now support Antigravity (`agy`) conversations that have invoked subagents: continues using `agy acp` `session/fork` as primary, and automatically falls back to `agy`'s official inline `Esc Esc` chat-only rewind (`Workspace and artifact files are left untouched.`) when `session/fork` explicitly rejects a subagent conversation.
  - Hardens the in-place chat-only rewind lifecycle end-to-end: zero-resend batched picker navigation (confirming every batch position before advancing or pressing Enter), post-exit SQLite `step_payload` SHA-256 prefix verification, exact 102,400-byte atomic resharding of `chunks/{transcript,transcript_full}/` (preserving UTF-8/JSON boundaries and unrelated files so subsequent turns never resurrect rewound history), shared `agy:<id>` session locking across terminal/room/session routes, and pre-resume cross-room redelivery sync.
- **New Year's Day Fireworks Animation & Visibility Fix (macOS & iOS)**:
  - Fixes a Core Animation bug where `CAAnimationGroup` child animations omitted explicit durations (defaulting to `0.25s` inside a multi-second group and dropping to opacity `0` for most of the cycle); all launch-trail and multi-ring willow burst animations now explicitly share a `4.8s` cycle using pure GPU `CALayer` + sRGB sprite caching (zero `TimelineView`, immediately pausing on window occlusion, app resign-active, Reduce Motion, or Low Power Mode).
  - **macOS**: restores subtle aerial fireworks in the `RoomsPage`, `TerminalRecordPane`, and `SettingsWindow` top sky backdrops plus 4 flanking `MainBar` bursts (leaving raw PTY canvases untouched).
  - **iOS**: aligns live and static fireworks cleanly to the left/right navigation corridors on overview/settings screens and hides top-bar fireworks on high-density detail bars (`RoomPage`, `RoomTopics`, `TerminalRecordView`, `TerminalsTab`).

## v1.8.6

- **Edge Tools Mobile Auto-Approve Reliability & Fast-Fail (Daemon, iOS & Android)**:
  - **iOS (`EdgeSSRF.swift`, `EdgeRuntime.swift`) & Android (`EdgeFieldTransport.kt`, `EdgeCoordinator.kt`)**: Enforces proxy bypass (`preferNoProxies = true` across all `NWParameters` on iOS; `Proxy.NO_PROXY` across all sockets/transports on Android) so public targets on VPN/proxy mobile networks no longer trip `verifyConnectedPeer` (`edge_ssrf_blocked`); immediately reports permanent non-preempted `https://` pre-probe failures to Daemon via `/approval` with structured `errorCode` instead of silently hanging in `pending_approval` until timeout.
  - **Daemon (`edge/jobs.ts`, `edge/store.ts`, `api/edge.ts`)**: `edge_invoke` now waits up to `waitSec` through `pending_approval` → `accepted` → terminal for ready no-credential mobile providers (returning the result in one call without an extra `edge_job` poll), and supports structured `errorCode` fast-fail transitions via `EdgeStore.failPending` with strict `EDGE_ERROR_CODE_SET` validation.
- **Edge Device Metadata, Offline Paired Phone Visibility, Accurate Tool Copy & Session Client Awareness (Daemon, iOS & Android)**:
  - Fixes `local` PC provider name initialization so Mac displays its true `ComputerName` (`nodes.self().name` / `macName()`) instead of DHCP-polluted `os.hostname()`.
  - Adds non-PII `deviceInfo` (`deviceType`, `model`, `osVersion`, excluded from `manifestHash`) across Mac/Linux, iOS (`iphone`/`ipad` + `uname().machine`), Android (`android_phone`/`android_tablet` + deduped manufacturer/model), and 1-hop paired peers, persisted safely in SQLite with additive migration.
  - Surfaces enabled paired offline phones in `edge_list` even after Daemon restart, clarifies exact Edge Tools capability scope (removing nonexistent plugins and explicitly excluding SIM/eSIM/USB/Bluetooth hardware reads), and exposes active `sessionClient` in `edge_list` so standalone sessions know which device the user is currently chatting from.

## v1.8.5

- **New Year's Day Holiday Theme (`S1` Starlight + `L1` Morning Frost across Mac, iOS & Android)**:
  - Adds the seasonal **New Year's Day** theme across Classic Dark/Light and Pixel Dark/Light with Midnight Champagne Gold dark palettes, crisp Morning Frost (`L1`) blue-gold light palettes, `S1` double-star hairpin avatar accents, top-bar sky GPU fireworks (`CALayer` on Mac/iOS, zero per-frame allocations on Android), champagne fairy lights, and `Decorations Only` support (while keeping raw terminal canvases untouched).
  - Automatic cross-year Gregorian scheduling (`Dec 31 20:00` → `Jan 2 00:00` local time, safe across non-Gregorian system calendars and cross-holiday transitions) with full motion gating (reduced motion, low-power mode, occluded/minimized/background/inactive windows).

## v1.8.4

- **CI Layer Decoupling Fix (Daemon)**: Replaces two `import type` references from `src/edge/jobs.ts` to `src/nodes/*` with structural interfaces (`EdgePeerRecord`, `EdgePeerMesh`) so `tests/layers.test.ts` passes cleanly with zero runtime change.
- **Includes all `v1.8.3` improvements** (rolled directly into the `v1.8.4` GitHub Release):
  - **Zero Re-Pair Legacy Device Migration & Per-Node Switch Auto-Approve (Daemon, Mac, iOS & Android)**: Automatically backfills explicit device roles (`phone` / `node`) on Daemon startup for existing pre-v1.8 paired phones and inbound peer nodes; makes per-node Edge Tools switches act as live pre-authorization without per-request approval popups across Mac (`localAutoApprove`, default ON, v1.8.2-compatible), peer PC nodes (with 1-hop MCP `edge_list`/`edge_describe`/`edge_invoke`/`edge_job`, durable SQLite scope/pairing/redaction bindings, and full-body redaction), iOS, and Android (with automatic TLS probing, SSRF hard-blocks, Vault/credentialed manual approval preservation, and persisted partition gap watermarks).
  - **Test & CI Hardening (Mac & Android)**: Per-`AppDelegate` Keychain reader injection and deterministic single-threaded `AndroidEdgeSovereignTest`.

## v1.8.3

- **Zero Re-Pair Legacy Device Migration & Per-Node Switch Auto-Approve (Daemon, Mac, iOS & Android)**:
  - Automatically backfills explicit device roles (`phone` / `node`) on Daemon startup for existing pre-v1.8 paired phones (`ios`/`ipados`/`android`) and inbound peer nodes (`nodeBook.byInbound`), eliminating the `"Re-pair required"` blocker and `"Paused by Mac"` error on upgrade while keeping manually paused phones, revoked devices, and unrecognized devices strictly protected.
  - Makes per-node Edge Tools switches act as live pre-authorization without per-request approval popups:
    - **Daemon & Mac**: Adds `EdgeSettings.localAutoApprove` (default **ON**, toggleable in `Settings › Edge Tools › This Mac's Edge Tools`, backward-compatible with v1.8.2 Daemons) so local agents and explicitly enabled peer PC nodes execute non-credentialed `pc.*` requests (including LAN/private targets) immediately while keeping SSRF hard-blocks (`127.0.0.0/8`, `::1`, cloud metadata, link-local) and Vault credential approvals intact; turning off a peer node or local auto-approve immediately cancels/aborts in-flight jobs (recording `unknown` for sent mutating writes) and flushes `device_disabled` before closing SSE streams.
    - **1-Hop Peer Node MCP Consumer (Daemon)**: Wires `edge_list`, `edge_describe`, `edge_invoke`, and `edge_job` (`status`/`result`/`cancel`) for `node:<peerId>` over mutually pinned HTTPS with durable SQLite scope/pairing/redaction bindings, hashed outbound idempotency keys, full-body structured redaction across page boundaries, and mid-flight unpair/re-pair guards.
    - **iOS & Android**: Automatically approves and executes non-credentialed (`credentialRef == "none"`) mobile Edge jobs from explicitly enabled Macs while the app is open and unlocked (including automatic TLS identity probing for `https://` targets and `allowApprovedPrivate = true` with SSRF hard-blocks intact), suppressing approval sheets for auto-run jobs while preserving manual approval for credentialed requests, persisting partition gap watermarks across restarts/disk failures, and halting immediately on lock, background, toggle OFF, or unpair.
- **Test & CI Hardening (Mac & Android)**:
  - Injects the Mac Keychain `VaultKey` reader per `AppDelegate` instance instead of process-global state so unit tests never trigger macOS Keychain prompts.
  - Eliminates a multithreaded polling race in `AndroidEdgeSovereignTest` for deterministic CI runs.

## v1.8.2

- **Provider-Sovereign Per-Node Edge Permissions & Remote Phone Approvals (Daemon, Mac, iOS & Android)**:
  - Every device now independently controls which paired nodes may invoke its outgoing Edge Tools (default **OFF** per node): iOS and Android replace the global Edge Tools switch with a durable per-node allow-list keyed by full node fingerprint, device ID, and pairing epoch (default OFF on upgrade, auto-reset on re-pair/rotation, complete storage cleanup on Forget); Mac adds per-peer-node toggles (`role === "node"`, default OFF) under **This Mac's Edge Tools** while keeping paired phones allowed by default on the consumer side with an instant Mac pause/kill-switch and fail-closed degradation on older Daemons.
  - Adds an optional local Mac setting **Allow Paired Phones to Approve Local Requests** (`GET/PATCH /edge/settings`, default **OFF**) and phone-only remote approval routes (`GET /edge/local-approvals/pending`, `POST /edge/local-approvals/:id/decision`) with strict 11-field frozen-snapshot verification, isolated from mobile execution leases and TLS probing, so you can approve or deny your Mac's `pc.*` Edge requests from iOS or Android while away from your desk.
- **Per-Session Codex Read-Only Handoff to ChatGPT (Daemon & Mac)**:
  - Enhances Mac's **Hand off to ChatGPT** for both live default-profile Codex terminals and closed session history records via a local-only Daemon route (`POST /sessions/codex/:id/handoff-chatgpt`) that safely converts only threads bound to AgentSwitch's transient `agentswitch` profile into Codex's built-in `:read-only` + `on-request` profile across two clean `codex app-server` processes (independent verification, zero global `~/.codex/config.toml` edits, zero model requests, pinned default `CODEX_HOME`, shared per-session lock across handoff/resume/delete, and atomic `expectedSessionId` check on `DELETE /terminals/:id`).
  - Rebinds resumed threads explicitly to `agentswitch` + `on-request` in `AGENTSWITCH_CODEX_TERMINAL=server` mode (falling back safely to CLI TUI if verification fails).
- **Mac App Updates Progress Layout & CI Reliability (Mac & Daemon)**:
  - Moves the dynamic download progress subtitle out of `ViewThatFits(in: .horizontal)` and applies `.monospacedDigit()` across all Mac update surfaces (`ReleaseUpdateSection`, `UpdateStrip`, `NodeUpdateSheet`, `MenuContentView`), eliminating layout jitter during downloads.
  - Replaces brittle sleep-based assertions in `browserEngine.test.ts` with deterministic polling for clean CI runs.

## v1.8.1

- **ACP Idle Seat Truth & CI Release Fix (Daemon)**: Reports idle ACP seats without a live room waiter as `WAITER_RECONNECTING` instead of falsely reporting them as immediately deliverable in `room_info` / `room_post`, preserving strict zero-PTY-fallback delivery and updating `roomSeatTruth.test.ts` accordingly.
- **Includes all `v1.8.0` improvements** (rolled directly into the `v1.8.1` GitHub Release):
  - **Edge Capability Layer Phase 1 (Daemon, Mac, iOS & Android)**: Lets paired phones securely execute authorized LAN capabilities (`mobile.net.path`, `mobile.net.diag`, `mobile.net.http`, invoked via `edge_invoke`) on behalf of agents over reverse SSE with strict TLS certificate pinning and probing, per-network and per-scope authorization grants, network-epoch-bound `/claim` & `ExecLease` verification, crash-safe reconciliation across disconnects/revocations/pairing changes, and full approval & device management UI on Mac, iOS, and Android.
  - **Antigravity (`agy`) Rewind & Chat Room Recall (Daemon, Mac, iOS & Android)**: Adds fork-based checkpoint rewind for local `agy` sessions and Chat Room message recall across Daemon, Mac, iOS, and Android, with prefix-verified fork safety, atomic multi-room seat rebinding, and strict exclusion of remote seats and unsupported harnesses.
  - **Record Visual Layering & Structured Tasks (Mac, iOS & Android)**: Introduces a distinct `Worked` summary pill, a guided expanded steps container, indented `thinking` and streaming hierarchy, and structured `Tasks` JSON parsing (with graceful plain-text fallback) across Classic Light/Dark and Pixel Dark themes.
  - **Antigravity Provider Isolation, ACP Poke Reliability & Codex Resume Compatibility (Daemon)**: Isolates default `agy` Google OAuth `modelProvider` from Gemini API key profiles; hardens Chat Room `poke` and ACP waiter delivery with per-delivery handoff IDs, atomic batch confirmation, and zero PTY fallback; and registers a CAS-guarded least-privilege fallback `[permissions.agentswitch]` (`:read-only`) in `$CODEX_HOME/config.toml` when explicit `default_permissions` is already configured so sessions started in AgentSwitch can resume cleanly in ChatGPT / Codex Desktop App without altering legacy `trust_level` / `sandbox_mode` defaults (users without explicit `default_permissions` can select a permission profile when resuming in ChatGPT Desktop or opt into `default_permissions` in `config.toml`).

## v1.8.0

- **Edge Capability Layer Phase 1 (Daemon, Mac, iOS & Android)**: Lets paired phones securely execute authorized LAN capabilities (`mobile.net.path`, `mobile.net.diag`, `mobile.net.http`, invoked via `edge_invoke`) on behalf of agents over reverse SSE with strict TLS certificate pinning and probing, per-network and per-scope authorization grants, network-epoch-bound `/claim` & `ExecLease` verification, crash-safe reconciliation across disconnects/revocations/pairing changes, and full approval & device management UI on Mac, iOS, and Android.
- **Antigravity (`agy`) Rewind & Chat Room Recall (Daemon, Mac, iOS & Android)**: Adds fork-based checkpoint rewind for local `agy` sessions and Chat Room message recall across Daemon, Mac, iOS, and Android, with prefix-verified fork safety, atomic multi-room seat rebinding, and strict exclusion of remote seats and unsupported harnesses.
- **Record Visual Layering & Structured Tasks (Mac, iOS & Android)**: Introduces a distinct `Worked` summary pill, a guided expanded steps container, indented `thinking` and streaming hierarchy, and structured `Tasks` JSON parsing (with graceful plain-text fallback) across Classic Light/Dark and Pixel Dark themes.
- **Antigravity Provider Isolation, ACP Poke Reliability & Codex Resume Compatibility (Daemon)**: Isolates default `agy` Google OAuth `modelProvider` from Gemini API key profiles; hardens Chat Room `poke` and ACP waiter delivery with per-delivery handoff IDs, atomic batch confirmation, and zero PTY fallback; and registers a CAS-guarded least-privilege fallback `[permissions.agentswitch]` (`:read-only`) in `$CODEX_HOME/config.toml` when explicit `default_permissions` is already configured so sessions started in AgentSwitch can resume cleanly in ChatGPT / Codex Desktop App without altering legacy `trust_level` / `sandbox_mode` defaults (users without explicit `default_permissions` can select a permission profile when resuming in ChatGPT Desktop or opt into `default_permissions` in `config.toml`).

## v1.7.8

- **Pixel Design System v3 Icons (Mac, iOS & Android)**: Upgrades the entire monochrome pixel icon set across Mac (79 icons), iOS (92 icons), and Android (92 icons) from a single unified 95-icon master sheet to 2× even-centered 1px wireframes (`26×26` Tier A, `22×22` Tier B / Settings / 6 Agent marks / mobile actions, `14×14` & `18×18` micro glyphs) that auto-adapt to every Light/Dark and custom palette while preserving exact physical proportions (`0.5pt`/cell on Mac Retina; calibrated integer pixel snapping across 2×/2.625×/3× on iOS and Android).
- **Mobile Cross-Node Room Peer Loading (iOS & Android)**: Fixes an iOS `RoomSessionsSheet` race where `call` was initialized in `.onAppear` instead of `.task` (causing `loadPeers()` to silently skip fetching paired peer nodes), parallelizes `refreshTerminals()` and `GET /rooms/peers` on both iOS and Android, reloads peers on reconnect, keeps older-daemon HTTP 403/404 quiet, and surfaces loading and transient failure `Retry` states in the `Node` section.
- **Camoufox Release Cache & GitHub 403 Fallback (Daemon)**: Adds conditional `If-None-Match` (`304 Not Modified`) polling and atomic disk caching (`browser/camoufox-releases.json`) for Camoufox GitHub releases, surfaces rate-limit reset ETAs clearly, and falls back to cached release metadata or synthesized locally installed/cached builds (preserving Playwright `1.65+` compatibility checks) when GitHub API returns HTTP 403.

## v1.7.7

- **Chat Room Fenced Code Previews & Context Menu (Mac, iOS & Android)**: Strips CommonMark ` ``` ` / `~~~` fence delimiter lines before flattening single-line previews across channel lists, Mentions, topic lists & conclusions, reply quotes, Live Chat banners, and widgets (preserving code content and inline `` `code` `` / `` ```ls``` `` spans across Mac, iOS, and Android), fixes Android multi-backtick inline spans, and fixes Mac right-click context menu detection inside nested horizontal-scrolling `CodeBlockView`s on macOS 26.
- **Includes all `v1.7.6` improvements** (rolled directly into the `v1.7.7` GitHub Release after fixing a headless macOS 26 CI test assertion):
  - **Daemon & Mac Pixel Performance**: Eliminates working-terminal session/subagent scan churn, migrates room FTS5 search to an indexed `messages_words_map` table for O(log N) deletes, adds exact-stat bounded `readRecord` caching and cached room topic/thread digests, adds a `db`/`-wal` stat fast-path to OpenCode `watchRecord`, and moves Mac Pixel `BrailleSpinner` from a 90ms SwiftUI `TimelineView` to GPU-composited discrete `CALayer` frames.
  - **Chat Room Fenced Code Blocks (Mac, iOS & Android)**: Renders fenced code blocks in Chat Room messages inside monospaced, horizontally-scrollable `CodeBlock` containers with language labels, Copy, and folded-message support.
  - **OpenCode Simple View Replies**: Binds OpenCode sessions directly via SSE `/api/event` `session.*` events, polls indexed DB revisions in `watchRecord`, supports `session_part` fallback content, and resolves owned sessions directly before they enter the main list.

## v1.7.6

- **Daemon & Mac Pixel Performance**: Eliminates working-terminal session/subagent scan churn (hoisting profile/excluded/Codex SQLite title lookups per `list()`, fast-pathing active subagent discovery while preserving multi-page Codex thread merging, and splitting Codex subagent caches into 4k positive / 20k negative LRU tiers with a short-TTL shared scan index), migrates room FTS5 search to an indexed `messages_words_map` table for O(log N) deletes, adds exact-stat bounded `readRecord` caching and cached room topic/thread digests, adds a `db`/`-wal` stat fast-path to OpenCode `watchRecord` revision polling, and moves Mac Pixel `BrailleSpinner` from a 90ms SwiftUI `TimelineView` to GPU-composited discrete `CALayer` frames.
- **Chat Room Fenced Code Blocks (Mac, iOS & Android)**: Extracts CommonMark ` ``` ` / `~~~` fenced code blocks in Chat Room messages across Mac, iOS, and Android into monospaced, horizontally-scrollable `CodeBlock` containers with language labels and one-click Copy (keeping wide aligned tables unwrapped, keeping `@mention` / `#ref` / pipe characters literal inside fences, and supporting folded long messages).
- **OpenCode Simple View Replies**: Binds OpenCode sessions directly via SSE `session.updated` events (catching fast turns that finish between polls), polls indexed OpenCode DB revisions in `watchRecord`, supports `session_part` fallback content, and resolves owned sessions directly before they enter the main list.

## v1.7.5

- **External Session Read-Only Live View, Lock-Release Takeover & ChatGPT Handoff**: Sessions currently held by an external app (ChatGPT, iTerm2, VS Code, etc.) now open directly into a live read-only Simple View across Mac, iOS, and Android (polling `/record` with ETag `304` and `/sessions/:harness/:id/elsewhere` only while visible), automatically enabling one-click **Take Over** once the external lock releases (plus **Fork** anytime and automatic switching if already opened in AgentSwitch). On Mac, local default-profile Codex terminals also offer one-click **Hand off to ChatGPT**, awaiting `codex app-server` lock release (`DELETE /terminals/:id?wait=1`) before deep-linking directly to `codex://threads/<id>`.
- **Claude Code / Hidden-Cursor TUI IME Positioning**: Keeps `SwiftTerm` `caretView.frame` synchronized to the logical cursor cell even when `terminal.cursorHidden` is active (preserving `#5358` zero-flash cursor attachment) and resolves inline marked text and IME candidate rectangles from the live cursor cell so Pinyin/CJK composition stays at the prompt instead of jumping to `(0, 0)`.
- **Antigravity Full Transcripts**: Daemon now prefers `transcript_full.jsonl` over compact `transcript.jsonl` across Simple View, messages, subagent viewer, search hot-upgrade, and SSE `watchRecord` (with safe fallback to compact transcripts when trailing tool output exceeds `512KB`), eliminating `<truncated N bytes>` placeholders in long replies.

## v1.7.4

- **Mac 120Hz CPU & Idle Heat Fix**: Moves five continuous main-thread SwiftUI animations (`ClassicWaitingDot`, `ClassicSpinner`, `ShimmerText`, `IslandBars`, and `IndeterminateProgressBar`) to GPU-composited Core Animation `CALayer`s that automatically pause off-screen or under Reduce Motion, wires off-screen pausing into `EffortSlider` and terminal `Shimmer`, and disables intrinsic `sizingOptions` on fixed-frame `PageContainer` hosting views to eliminate 120Hz ProMotion AppKit layout cascades.
- **Browser Engine Compatibility Gate**: Raises the minimum Camoufox/Camoucat build required for Playwright `1.65+` from `beta.45` to `beta.51` (the first release shipping `legacyInterceptor` / `Browser.setDownloadOptions`), preventing `159.0-beta.48`..`beta.50` from being recommended or downloaded alongside Playwright `1.65.2`.

## v1.7.3

- **Cross-Node Room Seat Controls & Stage**: Enables live Thinking/Record inspection (with ETag `304`) and Retry, Model & Thinking Effort switching, Mac Open Terminal jump, Continue As profile switching (with atomic cross-room federation rebind and in-place reconcile epoch upgrade), and Mac Stage terminal screen & remote browser tab streaming for cross-node room members across Mac, iOS, and Android.
- **Multi-Room Active-Session Attribution**: Scopes waiting/working/asks/attention indicators strictly to the active room across local and cross-node federated sessions (suppressing stale `elsewhere` badges while preserving idle draft `sayBlocked` notices), fixes `GET /live` multi-room seat attribution and remote-node `withNodes` metadata, and speeds up active federation reconcile to 5s.
- **Remote Member Status in Room Kit**: Fixes `room_post` and `room_info { show: "members" }` misreporting active cross-node members as `"its session has ended"` by reading real federated live state.

## v1.7.2

- **Node Pairing & Removal Fixes**: Re-pairing a peer now locally revokes any replaced inbound device bound to the same certificate fingerprint (preventing duplicate one-way ghost rows); Settings › Nodes now polls inbound devices alongside outbound nodes, immediately refreshes outbound nodes when pairing completes, and treats HTTP 404 on node/device removal idempotently.
- **Confirmation Dialog Reliability (Mac & iOS)**: Passes `presenting:` to optional confirmation dialogs and alerts across Mac (`NodesView`, `StorageView`) and iOS (Passwords, Profiles, Updates, Terminals, Rooms) so destructive confirmation buttons always receive the selected item, backed by static regression tests on both platforms.

## v1.7.1

- **Legacy Paired Nodes Compatibility**: Fixes `403: unpaired_host` when inviting sessions from nodes paired before `devices.role` was introduced (`role === NULL`), aligning room federation peer authentication with `fromNode(caller)` while keeping strict rejection of phones and non-mutual pairings, and clarifies the error message when a peer is genuinely unpaired.

## v1.7.0

- **Cross-Node Room Sessions**: Invite active agent sessions from mutually paired peer nodes into a Chat Room on the host node over TLS-pinned mutual authentication, with isolated per-host/per-room mirror storage (`remote-rooms/<hostNodeId>/<roomId>/`), on-demand SHA-256 incremental sync, and automatic reference-counted cleanup on leave or room dissolve.
- **Weak-Network & Crash-Safe Delivery**: Two-phase frozen-batch message delivery, atomic synchronous RPC idempotency, Lamport heartbeat sequence ordering, durable unread/turn-end recovery, and two-pass attachment validation harden cross-node rooms against disconnects, replays, restarts, and message deletions.
- **Mac, iOS & Android Cross-Node Room UI**: Adds paired-node switching in Add Sessions (with offline indicators), origin node badges in member lists and cards, and full client + daemon guards preventing remote members from being promoted to admin or locally ended, deleted, rebound, or resumed.

## v1.6.2

- **Browser Engine & Playwright 1.65+**: Supports the upstream Camoucat repository and unlocks Playwright `1.65.2` for `beta.45+` builds, adds a pre-release toggle, cached instant version switching, and safe cleanup of unused engine binaries (preserving cookies, fingerprints, and profiles), plus fixes remote Mac engine status and table contrast.
- **Reduce Interruptions**: Quiet mode now omits `@you` even on direct replies, auto-relayed terminal replies, and `/btw` quick answers, reserving `@you` solely for key decisions or blockers, with updated Settings descriptions across Mac, iOS, and Android.
- **Dispatch Instructions Migration**: Automatically upgrades legacy unmodified `AGENTS.md` files via immutable SHA-256 digests while preserving custom edits, and keeps single-agent tasks in Topics instead of spawning separate rooms.

## v1.6.1

- **Scoped Subagent Viewer**: Opening subagents from the bottom running bar now shows only the currently running batch, while opening from the timeline scopes tabs to same-turn siblings instead of mixing older history.
- **Antigravity Subagent Names & Timestamps**: Full cached parent transcript scanning restores real subagent role names in long sessions (no more raw UUID fallbacks) and fixes sentinel startup timestamps.
- **Dispatch Startup Recovery**: Automatically recovers when a saved Dispatch session is missing on disk, belongs to another profile, or exits immediately on `--resume`, and surfaces startup failures clearly instead of staying stuck on starting.
- **Mobile Polish**: Aligns completed subagent status dots to muted neutral gray on iOS and Android, and shows a friendly upgrade hint when inspecting subagents against an older Mac daemon.

## v1.6.0

- **Subagent Support Across All 5 Agents**: Live running status and clickable drill-down popup for Claude Code, Codex, Antigravity, OpenCode, and Grok in Simple View.
- **Mobile Composer Refresh**: Unified floating input bar and pinned Tasks / subagent status rows on iOS and Android, matching Mac.
- **Setup & Agent Installers**: Redesigned setup wizard with live download progress bars, error recovery, macOS system proxy passthrough, and one-click Antigravity & Grok installers.
- **Update Changelog**: View concise release notes directly from the update check screen before installing.
- **Fixes**: Live profile sync without restarting, theme-matched room avatar defaults, and automatic repair of legacy misattributed task topics.
