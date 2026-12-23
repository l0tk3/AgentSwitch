# Agents over ACP (v0)

2026-11-29, user #143–#145: a switch per agent, "new sessions use ACP", that can be turned off again at any time.

## What it is

With an agent's switch on, a terminal opened for that agent does not run the agent's own screen. It runs AgentSwitch's **ACP driver** (`packages/daemon/src/terminals/acpDriver.ts`), which:

- starts the agent's ACP program as a child (`agy acp`, `opencode acp`, or an adapter for Claude Code, Codex, pi) and speaks the Agent Client Protocol with it (JSON-RPC, a line a message, on the child's stdin and stdout);
- writes the conversation on the terminal as plain text: your message, what the agent thinks (dim) and says, each tool call and how it ended, its plan;
- tells the service over the terminal's own hook channel (`POST /terminals/hook`, as pi's extension does) the session, each turn's start and end, the error a turn ended on, what is being written, each tool call, and each permission the agent asks for.

It is still a terminal of the service's: the same list, status, simple view, cards, rooms, profile folder, proxy and model traffic gateway. Nothing of the old path is changed; with the switch off a new terminal is the agent's own screen as before.

## The switch

| | |
|---|---|
| Kept | `<data>/acp.json`: `{"v":1,"agents":{"codex":true}}`. Off for every agent until turned on. |
| Counts | When a terminal is opened. Terminals already open stay what they were until they end. |
| Routes | `GET /settings/acp` → `{"agents":{"<agent>":{"on","ready","needs","version","installing"?,"error"?}}}`.<br>`PUT /settings/acp {"agent","on"}`.<br>`POST /settings/acp/install {"agent"}` (in the background; the state says `installing`, then `ready` or `error`).<br>Open to a paired node (Settings › Agents with another node picked). |
| Ready | agy, OpenCode: the agent is installed (their `acp` is their own).<br>Claude Code, Codex, pi: the adapter is installed too. `needs` says `install` (the adapter) or `agent`. |
| Held back | None now (`ACP_UNFINISHED` is empty; `needs: "later"` for one put back there). Claude Code and pi were, until what holds their protected paths on their own screens was carried over: Claude Code's deny rules and PreToolUse hook (handed to it by the adapter), pi's extension. |
| Who may change it | The Mac, and another paired node. A phone reads it and gets 403 on a change or an install. |
| Not over ACP even when on | A fork, and a sign-in terminal: ACP has neither; they open the agent's own screen. |
| Mac | Settings › Agents › the agent › Options (`AcpRow` in `AcpSection.swift`). |

## The adapters

Installed by npm into `<data>/acp/<agent>/`, one pinned version each (`ACP_ADAPTERS` in `terminals/acp.ts`), run by the runtime's node from there. npm runs without the user's own npm settings, and without any package's install scripts (`--ignore-scripts`: none of the three adapters, nor anything they depend on, has one). The adapter's version is pinned; what it depends on is not locked yet. Nothing is installed globally and nothing is written into an agent's own configuration; removing the folder removes it.

| Agent | Package | Version |
|---|---|---|
| Claude Code | `@zed-industries/claude-agent-acp` | 0.23.1 |
| Codex | `@zed-industries/codex-acp` | 0.16.0 |
| pi | `pi-acp` | 0.0.35 |

## How a terminal's plan becomes the driver's

`acpPlan` (`terminals/acp.ts`) takes the plan `launch.ts` made for the agent's own screen and keeps its **environment** — the profile's folder (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, …), the proxy or the gateway with its certificate, the terminal's three variables — so a session over ACP is in the same store as the same profile's terminals, and its model traffic goes the same way. The program becomes node with the driver, and `AGENTSWITCH_ACP_SPEC` says what the driver starts and sets:

| | |
|---|---|
| `command` | The agent's ACP program. Under a profile that pays by a key it is wrapped so the key is asked of the service (`hookClient key`) and put in the agent's environment alone; it is never in the plan. |
| `auth` | The `authenticate` method, where the agent wants one (agy with a key: `gemini-api-key`). |
| `resume` | A session to go on with (`session/load`). |
| `mode` | The agent's own mode for manual / auto / bypass. |
| `model`, `effort` | Set once the session is there (`session/set_config_option`, or `session/set_model`). |
| `mcp` | The Chat Room's tools, as an MCP server of this session alone. |
| `quirks` | Where an agent departs from the protocol: agy says an API error as an answer that ends well (`errorText`), pi as an ending with nothing said (`emptyIsError`). |

Per agent: Claude Code's adapter is pointed at the Mac's own `claude` (`CLAUDE_CODE_EXECUTABLE`; its own copy is older and goes round a profile's address under a proxy). Codex's adapter gets the `-c` settings the terminal's own Codex would get (a key profile's provider, the permission profile with the protected paths), without those of its screen, hooks and MCP servers.

## What the service does differently for such a terminal (`Session.acp`)

- **Nothing is read off its screen**: no choices, suggestions, progress, compaction, trouble, commands list, no input-box check. The screen is AgentSwitch's own text.
- **A message** is written into the terminal as it always is (a paste, then Enter). The driver takes one at any time; one sent during a turn waits for its end. Esc (or ^C) stops the turn (`session/cancel`). ^D twice at rest ends the session.
- **Model and level**: written to the driver as a control (`ESC ] 7502 ; {"model": …} BEL`), which asks the agent and says what it is on (`PostModelSwitch`, `AcpEffort`). The control takes a model and a level only: how the agent asks is set when the terminal is opened, and nothing written into a terminal can lift it.
- **Ending**: the agent runs in the driver's own process group, the terminal's, so ending the terminal ends both even if the driver is killed outright. The driver asks the agent to end and kills it after two seconds.
- **A permission** (`session/request_permission` → `AcpPermission`): refused at once where it touches a protected path; else a card, and the driver picks the agent's own option of that kind (once before always). Nobody answering is a refusal: there is no screen of the agent's to ask on.
- **A room's messages** are waited for by the driver (`/terminals/room` `wait`) and given to the agent as a message, after the turn at work.
- **Events** the driver sends: `AcpSession`, `AcpTurnStart`, `AcpTurnEnd {error?, cancelled?, text}`, `AcpWriting {text, thinking?} | {done}`, `AcpTool`, `AcpToolEnd`, `AcpPermission`, `AcpEffort`. The first four are read as pi's (`PiSession`, `PiAgentStart`, `PiAgentEnd`, `PiWriting`).
- **The record** is the agent's own session file, as for any terminal: ACP and the agent's screen write the same store.

## Known limits

1. **The protected paths, per agent** (the "Protected paths" column below): Claude Code, OpenCode and pi hold them in every mode, by what holds them on their own screens. Codex holds them in manual and auto (its sandbox profile), not in bypass. agy holds them only where it asks — not for a read inside the folder, not at all in bypass: its own deny rules are not read over ACP.
2. No fork, no sign-in, no change of permission mode after the start, none of the agent's own slash commands.
3. Codex and OpenCode end the whole turn when a permission is refused; Claude Code's adapter loses the reply after a cancel (see the room's `acp/summary.md`).
4. On the Mac a terminal does not outlive the service (holding is the Linux keeper's): an ACP session ends with it like any other terminal.
5. The adapters lag behind the agents' own versions.

## Tested

- `tests/acp.test.ts`: the driver's input reading; the switch, its file, an adapter's install (a stand-in for npm); the plan per agent; and a terminal over ACP through the real service against a stand-in agent (`tests/fixtures/fakeAcpAgent.mjs`) — session, turns, the three ways an error is said, a card allowed and refused, Esc, another model and level, a message of several lines, removal ending the agent.
- Each real agent against a made-up model endpoint: see "Verified per agent" below, filled as each is run.

## Verified per agent

| Agent | Started through the service | A turn | A card | An error | Stop | Model / level | Key profile | Protected paths (read / write / run) | Notes |
|---|---|---|---|---|---|---|---|---|---|
| agy 1.5.18 | yes (key profile; manual, auto, bypass) | yes: streamed, `/live` ok, the record's answer | manual: a command's card, allow ran it, deny did not; auto (`accept-edits`): a write without asking, a command still a card; bypass: none | 400: `/live` ok:false, the record's note `Error: 400 …` | Esc: the turn stopped, the record's note `Interrupted`, the next turn whole | `/model gemini-4-neon-high` and `/effort low`: the next request went to `gemini-4-neon` with `thinkingLevel` HIGH, then LOW | yes: the key asked of the service, sent as `x-goog-api-key` | manual, auto: write and run held (it asks, the service refuses); read held outside the folder (it asks there), not inside it (it does not ask). bypass: none held. Its own `permissions.deny` is not read over ACP. | Its reads never ask and its `permissions.deny` is not read over ACP (launch-spec §agy 4). The Chat Room's server is given no env: agy keeps a session's MCP servers in the conversation's file, the hook token with them when given (seen); inherited, its tools are there all the same. |
| Codex (codex-acp 0.16.0, its core 0.137) | yes (key profile; manual, auto, bypass); the adapter put there by `POST /settings/acp/install` (npm, 20 s, 193 MB) | yes: streamed, `/live` ok | manual: a command asking to leave the sandbox is a card, allow ran it, deny ended the turn (Codex's own `abort`); one naming a protected path was refused by the service with no card; auto: a write in the folder without asking; bypass: none | 400: `/live` ok:false `Error: bench: request refused (E400)` | Esc: the turn stopped, the next whole | `/model gpt-5.5`, `/effort high`: the next request had both | yes: the provider's key command (`auth.command`) asked the service; `Authorization: Bearer` the key, none in the environment | manual, auto: read, write and run held by Codex's sandbox profile, also for a command let out of the sandbox. bypass (`full-access`, no profile): none held. | Core 0.137 writes the old rollout (`event_msg` user_message / agent_message, no `item_completed`), which the record reads through the messages: a stop is its `Interrupted` note (`turn_aborted`), but a 400 has none — its `task_complete` carries no error and no word of it is in the file; only `/live` says it. Not signed in (the Mac's own folder): `session/new` says `Authentication required` and the terminal ends (exit 1). The adapter is run through its node wrapper (`spawnSync`); nothing was left running after a delete. |
| Claude Code (claude-agent-acp 0.23.1, the Mac's `claude` 2.1.332) | yes (the Mac's own configuration; manual, auto, bypass); the adapter installed with `--ignore-scripts` | yes: streamed, `/live` ok | manual: a command is a card, allow ran it; auto (`acceptEdits`): a write in the folder without asking | 400: `/live` ok:false, the record's note `Error: 400 …` | Esc: the turn stopped; the next reply was whole this time (the lost reply of acp/summary.md not seen) | its models are `default`/`opus`/`fable`/`sonnet`/`haiku`; no level over ACP | not run: a key profile is isolated and wants a browser of its own, which a headless service has not | every mode: read and write held by its deny rules, run by the PreToolUse hook (seen in auto and bypass). | Its settings of this terminal reach it through the adapter (`_meta.claudeCode.options.extraArgs.settings`): only the permission rules and the PreToolUse hook. Seen: a Read of the vault refused by the rules; a Bash naming it refused by the hook in auto and bypass. |
| OpenCode 2.3.2 | yes (the Mac's own configuration; manual, auto) | yes: streamed, `/live` ok | manual: a command and a write are cards, allow ran it, deny ended the turn (OpenCode's own way); a command naming a protected path refused by OpenCode's own rule, no card; a read asks nothing; auto: nothing asks, the protected path still refused | 400: `/live` ok:false `Error: Internal error: bench: request refused (E400)`, the record's note `Error: …` | Esc: the record's note `Interrupted`, the next turn whole | `/model probe/probe-model-2`: the next request had it | — (no key profile for OpenCode) | every mode: read and write held (`external_directory`), run by its command patterns (the command's text). | Over ACP it asks nothing unless configured (manual too): in manual `opencode-acp.json` beside the terminal's makes commands, edits and fetches ask, `*` first and the deny patterns after it. |
| pi 1.6.0 (pi-acp 0.0.35) | yes (the Mac's own configuration) | yes: streamed, `/live` ok | none: pi asks for nothing, on its own screen too | 400: `/live` ok:false `Error: the turn ended without an answer` (the adapter ends the turn well with nothing said); the record's note `Error: 400 …` | Esc: the record's note `Interrupted`, the next turn whole | `/model probe/probe-model-2`: the next request had it; `/effort high` taken | — (no key profile for pi) | every mode: read, write and run held by our extension's check before each tool. | Started with our extension: the adapter starts pi by one program and no arguments of ours (`PI_ACP_PI_COMMAND`), so a two-line `pi-acp-pi` in the terminal's folder starts it with `--extension`. Under the driver the extension (`AGENTSWITCH_PI_ACP=1`) keeps its check and the room's tools only; the turns, the writing and the room's messages are the driver's. |

Not tested anywhere: a real model, a real sign-in.
