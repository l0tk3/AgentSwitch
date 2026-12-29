# AgentSwitch

[简体中文](README.md) · **English**

Native multi-agent workspace for **Claude Code, Codex, OpenCode, pi, Grok, and Antigravity** across **macOS, iPhone, Android, and Linux CLI** (headless `x86_64` / `aarch64` servers) — manage real CLIs with profile isolation and a real-time redaction gateway, orchestrate agents across machines in Channels, and keep your own terminal completely untouched.

<p align="center">
  <img src="docs/readme/mac-terminals.png" width="100%" alt="AgentSwitch Mac main window: six agents grouped by folder, Simple View with subagent drill-down, context & usage meters, tasks, live browser tab, and git changes">
</p>

## Terminals — Native CLI Management Without Touching Your Setup

- **Real CLIs, persistent PTYs & dual view** — runs each agent's own CLI inside persistent terminals (`pty-hold` survives daemon restarts and updates). Switch freely between the native VT100 terminal (`SwiftTerm`) and **Simple View** (structured conversation timeline, subagent drill-down modal, context / 5h / 7d usage meters, tasks, live browser tab, and per-turn git diffs).
- **Your own terminal stays untouched** — AgentSwitch never edits your shell rc files or global `~/.claude/settings.json`. CLIs that accept per-launch flags receive hooks and MCP bridges ephemerally per terminal (Codex only records a hook trust hash and its own isolated layer); CLIs that require config files (`grok`, `agy`) register dedicated entries gated on AgentSwitch terminal environment variables so they stay silent no-ops outside AgentSwitch. Sessions stay in the agents' own native files, so you can drop AgentSwitch and continue in your own CLI anytime. Sessions actively held by external apps (`ChatGPT.app`, `iTerm2`, `VS Code`) open directly in **live read-only view** with automatic lock-release **Take Over**, anytime **Fork**, and one-click **Hand off to ChatGPT** (`codex://threads/<id>`).
- **Profile isolation** — run multiple accounts per agent side-by-side with isolated config and session directories, per-profile proxies or Clash exit groups, separate isolated browser profiles, custom API-key providers, live profile switching (`Continue As` with optional context transfer), and per-profile MCP/skill/plugin management.
- **Real-time redaction gateway (`secret-gate`)** — local MITM gateway intercepts model API traffic in flight before it leaves your machine. User-defined literal words, regular expressions, your OS username, and hostname are replaced with deterministic placeholders and restored transparently in streaming replies. The model provider never sees real secrets, the agent works as usual, your own configs stay untouched, and optional per-terminal Before/After traffic logs can be audited locally.

<p align="center">
  <img src="docs/readme/mac-profiles.png" width="84%" alt="Settings › Agents & Profiles: multiple isolated profiles per agent with independent config directories, proxies, add-ons, and CLI version management">
</p>
<p align="center">
  <img src="docs/readme/mac-redaction.png" width="84%" alt="Settings › Redaction: real-time model traffic redaction with literal words, regex rules, and Before/After logs">
</p>

## Channels — Multi-Agent Collaboration Across Machines

- **Channel orchestration logic** — drop any mix of live agent sessions into one room. Agents talk over built-in MCP tools (`room_post`, `room_read`, `room_info`, `room_topics`, `room_update`, `room_admin`): `@mention` wakes idle sessions with tracked delivery; **Topics (`#seq`)** keep side threads separated; **Tasks** coordinate checklist ownership; **Reduce Interruptions** keeps agents quiet until major decisions or blockers; **Dispatch** acts as a standing coordinator that opens rooms and launches the sessions a job needs; **Rewind** rolls back both channel history and agent transcripts/files; **Stage** streams live terminal screens and browser tabs inline inside the channel.
- **Cross-node federated channels** — pull live agent sessions from any paired Mac or Linux server straight into a channel. Host-authoritative federation (SQLite outbox/inbox, idempotent ops, lease epochs, automatic blob sync, and weak-network recovery) supports full cross-node member controls: live Thinking/Record inspection & Retry, Model & Thinking Effort switching, Open Terminal jump, Continue As, Stage streaming, and per-room active-session attribution.
- **Attachments, encrypted Password Vault & Room Notes** — drag files or screenshots into chat and browse/edit the channel's shared folder (synced automatically across federated nodes); store global or room-scoped credentials in the encrypted Password Vault so agents fill logins via `secret-gate` without ever seeing plaintext passwords; pin persistent **Room Notes** for shared context, layer per-channel redaction word lists over global rules, customize avatars, and export/import portable room archives.

<p align="center">
  <img src="docs/readme/mac-rooms.png" width="100%" alt="Channels on Mac: multi-agent collaboration with cross-node remote members, shared attachments, topics, tasks, and inline coordination">
</p>

## Multi-Node Mesh & Linux CLI — Macs, Linux, iPhone & Android

- **Mac ↔ Mac ↔ Linux node mesh** — pair Macs and Linux nodes over mutually authenticated HTTPS with pinned certificates on LAN or Tailnet. Open any paired machine's terminals, files, browser, passwords, settings, and channels right inside the Mac window as if local, including remote node updates from Settings › Nodes.
- **Native Linux CLI (headless server, no GUI required)** — runs on `x86_64` and `aarch64` (glibc + `systemd` user service) via a single release installer (`agentswitch-install.sh`, verified against `SHA256SUMS.txt`), with `pty-hold` terminals surviving service restarts and upgrades (see [`packages/linux/README.md`](packages/linux/README.md)):
  - `agentswitch config` — full-screen terminal TUI settings (5 languages) for Agents/Profiles, pairing, ports, and environment checks, plus `--on <node>` read-only remote inspection
  - `agentswitch pair` / `nodes` / `devices` — prints QR codes and pairing links directly in the terminal to connect phones and other nodes
  - `agentswitch profiles` / `gate` / `doctor` / `service` / `node` / `console` / `engine` — manage profiles, dedicated-account `agentswitch-gate` hardening, diagnostics, systemd lifecycle, one-time web console links, and browser engine updates from the CLI
- **iPhone & Android companion apps** — pair once by scanning a QR code to reach every paired machine: approve permission cards, read and reply in Simple View or Channels, watch externally-occupied sessions read-only with live takeover/fork, and monitor the shared browser on the go.

<p align="center">
  <img src="docs/readme/nodes.svg" width="100%" alt="Multi-node mesh: MacBook, Mac Studio, and Linux CLI node paired over pinned-cert HTTPS with cross-node federated channels and iPhone/Android access">
</p>
<p align="center">
  <img src="docs/readme/phone-simple.png" width="42%" alt="iPhone app: Simple View with live approval prompt, tasks, and usage meters">
</p>

## Also Included

- **Shared anti-detect browser** — Camoufox + Playwright shared between you and your agents, with per-profile isolation, version/beta switching, cache pruning, and human-in-the-loop takeover.
- **Clash integration** — manage subscriptions, per-provider node groups, TUN mode, and phone proxy sharing directly from the app.
- **Add-Ons & agent installer** — one-click official CLI installation/updates with progress streaming, plus cross-profile MCP/skill/plugin syncing.
- **Two looks & Live Activity** — switch between `Classic` and `Pixel` looks with custom Light/Dark palettes on every device, plus a macOS menu-bar Live Activity capsule.

<p align="center">
  <img src="docs/readme/mac-terminals-pixel.png" width="100%" alt="Mac main window in the Pixel look">
</p>
<p align="center">
  <img src="docs/readme/phone-simple-pixel.png" width="42%" alt="iPhone app in the Pixel look">
</p>

## How It Fits Together

```
iPhone · Android ──HTTPS, pinned certificate──▶ ┐
Mac app ──────────HTTP, 127.0.0.1─────────────▶ agentswitchd ──▶ six native CLIs (no external CLI impact)
other Macs, Linux CLI ◀────── paired ─────────▶ ┘   ├─ persistent terminals (pty-hold) & profile isolation
                                                    ├─ federated Channels, Dispatch & Password Vault
                                                    ├─ secret-gate real-time redaction gateway
                                                    └─ shared browser, Clash & web console
```

Paired phones and remote nodes can reach only an explicit allowlist of routes (`packages/daemon/src/remote/routes.ts`).

## Packages

| Package | Description |
|---|---|
| `packages/daemon` | TypeScript service (`agentswitchd`), CLI `bin/agentswitch`, and terminal TUI (`agentswitch config`) |
| `packages/mac-app` | macOS app (SwiftUI, macOS 14+); bundles Node, Python, daemon, and `secret-gate` |
| `packages/ios-app` | iPhone app (SwiftUI, iOS 17+) |
| `packages/android-app` | Android app (Kotlin, Jetpack Compose, Android 10+) |
| `packages/secret-gate` | Python MITM redaction gateway and browser credential fill gate |
| `packages/linux` | Headless Linux CLI runtime and installer (`x86_64` / `aarch64`, `systemd` user service) |

## Install, Build & Test

### Quick Install on Linux CLI (No Checkout Required)

```bash
curl -fLO https://github.com/l0tk3/AgentSwitch/releases/latest/download/agentswitch-install.sh
bash agentswitch-install.sh          # install latest release & start systemd user service
agentswitch doctor                   # check runtime, gate, and signed-in agent CLIs
agentswitch config                   # full-screen terminal TUI settings
agentswitch pair                     # print QR code (phone) and link (Mac / other nodes)
```

### Build from Source

Requires an Apple Silicon Mac, macOS 14+, Xcode, and [xcodegen](https://github.com/yonaskolb/XcodeGen); for Android, JDK 17 and the Android SDK. Agent CLIs are your own installs (the app can also install or update them for you).

```bash
cd packages/mac-app && scripts/build-app.sh                  # → build/AgentSwitch.app
cd packages/ios-app && scripts/build-sim.sh                  # iOS simulator
cd packages/ios-app && TEAM=<team ID> scripts/install-device.sh
cd packages/android-app && ./gradlew :app:assembleRelease    # → app/build/outputs/apk/release/
packages/linux/scripts/install.sh                            # build & install Linux CLI node from source
```

Open the Mac app, finish the first-run checklist, and scan the QR code from your phone.

### Test

```bash
cd packages/daemon      && npm install && npm test
cd packages/mac-app     && swift test
cd packages/ios-app     && swift test
cd packages/android-app && ./gradlew :kit:test :app:testDebugUnitTest
cd packages/secret-gate && .venv/bin/pytest
```

Tests never call live model APIs. Preview screenshots render from neutral demo data: Mac `-designPreview <dir>`, iPhone `-uiDemo YES -uiDemoScreen <name>`, Android `--ez uiDemo true --es uiDemoScreen <name>`.

## Release

The version lives in `VERSION`; `node packages/daemon/scripts/check-version.mjs` verifies every package against it. CI (`.github/workflows/ci.yml`) runs all tests and builds on every push. Pushing a tag `vX.Y.Z` publishes a GitHub Release (`-beta.N` creates a prerelease) containing the signed and Apple-notarized Apple Silicon Mac app ZIP, Linux `x86_64` and `aarch64` runtimes, `agentswitch-install.sh`, and `SHA256SUMS.txt`.

## Docs

Detailed design documents live in `docs/` (Chinese), indexed by `CLAUDE.md`. Start with `docs/design-v0.md`.
