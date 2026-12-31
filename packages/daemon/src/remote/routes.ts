/** The routes a paired phone or node may use (app-v0 §2 远程可用的路由); the remote listener answers 404 to everything
 *  else, so device and pairing management, the settings that are this node's own and the web UI never reach it. `:id`
 *  (any `:name`) is one path segment, `*` the rest. */

type Method = "GET" | "POST" | "PUT" | "PATCH" | "DELETE";

/** [method, path pattern] in the doc's order. */
export const REMOTE_ROUTES: readonly (readonly [Method, string])[] = [
  ["GET", "/healthz"],
  ["POST", "/pair"],
  ["GET", "/me"],
  // A device removing itself, and what this node is and has (docs/mesh-v0.md §2.4, §3).
  ["DELETE", "/me"],
  ["GET", "/node"],
  ["GET", "/addresses"],
  ["GET", "/gate/pubkey"],
  // The Files column (docs/files-v0.md §7): read only, and only while this node lets paired devices read its files,
  // inside the device's scope (`GET /settings/mesh`, `GET /devices`; both this node's own).
  ["GET", "/files"],
  ["GET", "/files/stat"],
  ["GET", "/files/preview"],
  ["GET", "/files/thumbnail"],
  ["GET", "/files/content"],
  // Changing them (docs/files-v0.md §12.5, §12.8): only while this node lets paired devices change its files too, inside
  // the device's scope; never AgentSwitch's own places or the folders holding them.
  ["POST", "/files/folder"],
  ["POST", "/files/file"],
  ["POST", "/files/rename"],
  ["POST", "/files/trash"],
  ["POST", "/files/restore"],
  ["PUT", "/files/content"],
  ["POST", "/uploads"],
  ["GET", "/sessions"],
  ["GET", "/sessions/:harness/:id"],
  ["GET", "/sessions/:harness/:id/elsewhere"],
  ["GET", "/sessions/:harness/:id/record"],
  ["GET", "/sessions/:harness/:id/changes"],
  ["GET", "/sessions/:harness/:id/images/:item/:n"],
  ["GET", "/sessions/:harness/:id/steps/:item/:n"],
  ["GET", "/sessions/:harness/:id/steps/:item/:n/images/:k"],
  ["GET", "/sessions/:harness/:id/subagents"],
  ["GET", "/sessions/:harness/:id/subagents/:subId/record"],
  ["GET", "/sessions/:harness/:id/subagents/:subId/steps/:item/:n"],
  ["GET", "/sessions/:harness/:id/subagents/:subId/changes"],
  ["GET", "/sessions/search"],
  ["DELETE", "/sessions/:harness/:id"],
  ["POST", "/sessions/delete"],
  // The folders the list shows and hides (sessions/shownFolders.ts): a Mac looking at this one says them as its own
  // window does; a device that may delete sessions may say which folders are listed.
  ["GET", "/sessions/folders"],
  ["POST", "/sessions/folders"],
  ["GET", "/terminals"],
  ["GET", "/terminals/style"],
  ["POST", "/terminals"],
  ["POST", "/terminals/resume"],
  // An agent updated: its terminals restarted on the version there is now (user #4059).
  ["POST", "/terminals/restart"],
  ["POST", "/terminals/:id/restart/cancel"],
  ["GET", "/terminals/:id"],
  ["PATCH", "/terminals/:id"],
  ["GET", "/terminals/:id/stream"],
  ["GET", "/terminals/:id/commands"],
  ["POST", "/terminals/:id/input"],
  ["POST", "/terminals/:id/retry"],
  ["POST", "/terminals/:id/attach"],
  ["POST", "/terminals/:id/keys"],
  // Keystrokes as they are, for another node's real terminal screen; refused unless this node allows it
  // (docs/mesh-v0.md §10, `GET /settings/mesh`).
  ["POST", "/terminals/:id/write"],
  ["POST", "/terminals/:id/model"],
  ["POST", "/terminals/:id/effort"],
  ["POST", "/terminals/:id/daybreak"],
  ["POST", "/terminals/:id/choices"],
  ["GET", "/profiles"],
  ["GET", "/profiles/health"],
  ["GET", "/profiles/claude-code/copy-options"],
  ["GET", "/profiles/codex/copy-options"],
  ["GET", "/profiles/claude-code/:id/copies"],
  ["PUT", "/profiles/claude-code/:id/copies"],
  ["POST", "/profiles"],
  ["POST", "/profiles/models"],
  ["DELETE", "/profiles/:agent/:id"],
  ["PUT", "/profiles/:agent/:id/api"],
  ["PUT", "/profiles/:agent/:id/session-key"],
  ["PUT", "/profiles/:agent/:id/telemetry"],
  ["PUT", "/profiles/:agent/:id/color"],
  ["PUT", "/profiles/codex/:id/auth"],
  ["POST", "/profiles/:agent/:id/health"],
  ["POST", "/profiles/current"],
  // Profile management is available to authenticated paired devices; identity reset stays local.
  ["PUT", "/profiles/:agent/:id/proxy"],
  // Its Direct rules, beside its proxy in the same sheet (2026-12-08, user #246: another node's profile said "not found").
  ["PUT", "/profiles/:agent/:id/direct"],
  ["POST", "/profiles/:agent/:id/check"],
  // The phones' Profiles page (user #888: 在移动设备上管理配置): a name changed, a Codex profile given a folder of its
  // own, and Settings › Add-Ons — what each profile has, an MCP server switched or removed, a skill copied or removed.
  // Installing an MCP server stays on the Mac (api/addons.ts): it names a program this Mac will run.
  ["PUT", "/profiles/:agent/:id/name"],
  ["POST", "/profiles/codex/:id/isolate"],
  ["GET", "/profiles/addons"],
  ["POST", "/profiles/addons/mcp/remove"],
  ["POST", "/profiles/addons/mcp/switch"],
  ["POST", "/profiles/addons/copy"],
  ["POST", "/profiles/addons/remove"],
  ["POST", "/terminals/:id/mode"],
  ["GET", "/terminals/:id/files"],
  ["POST", "/terminals/:id/resize"],
  ["POST", "/terminals/:id/redraw"],
  ["POST", "/terminals/:id/permissions/:pid"],
  ["POST", "/terminals/:id/kill"],
  ["DELETE", "/terminals/:id"],
  ["GET", "/folders/git"],
  ["GET", "/browser/tabs"],
  ["POST", "/browser/tabs"],
  ["GET", "/browser/tabs/:id"],
  ["DELETE", "/browser/tabs/:id"],
  ["GET", "/browser/tabs/:id/stream"],
  ["POST", "/browser/tabs/:id/input"],
  ["POST", "/browser/tabs/:id/navigate"],
  ["POST", "/browser/tabs/:id/take"],
  ["POST", "/browser/tabs/:id/release"],
  ["POST", "/browser/tabs/:id/viewport"],
  ["POST", "/browser/tabs/:id/fill"],
  ["GET", "/browser/servers"],
  ["GET", "/browser/speed"],
  // The browsers there are, and a profile's own browser by the same routes as the shared one's (docs/profiles-v0.md
  // §5.4). Its identity and the agents' bridge are not a phone's.
  ["GET", "/browsers"],
  ["GET", "/profile-browser/:key/browser/tabs"],
  ["POST", "/profile-browser/:key/browser/tabs"],
  ["GET", "/profile-browser/:key/browser/tabs/:id"],
  ["DELETE", "/profile-browser/:key/browser/tabs/:id"],
  ["GET", "/profile-browser/:key/browser/tabs/:id/stream"],
  ["POST", "/profile-browser/:key/browser/tabs/:id/input"],
  ["POST", "/profile-browser/:key/browser/tabs/:id/navigate"],
  ["POST", "/profile-browser/:key/browser/tabs/:id/take"],
  ["POST", "/profile-browser/:key/browser/tabs/:id/release"],
  ["POST", "/profile-browser/:key/browser/tabs/:id/viewport"],
  ["POST", "/profile-browser/:key/browser/tabs/:id/fill"],
  ["GET", "/profile-browser/:key/browser/servers"],
  ["GET", "/profile-browser/:key/browser/speed"],
  // The shared browser's proxy (docs/browser-v0.md §7.6): the fingerprint is told in a line and changed on the Mac.
  ["GET", "/browser/identity"],
  ["PUT", "/browser/identity"],
  ["POST", "/browser/identity/restart"],
  // The browser engine on a paired Mac node (refused to phones in api/browserEngine.ts; #6018, #6027).
  ["GET", "/browser/engine"],
  ["GET", "/browser/engine/versions"],
  ["PUT", "/browser/engine/settings"],
  ["POST", "/browser/engine/update"],
  ["POST", "/browser/engine/switch"],
  ["POST", "/browser/engine/cancel"],
  ["POST", "/browser/engine/prune"],
  // Clash Integration (docs/clash-v0.md §9). What Clash Verge and its core fetch (`/clash/sub.yaml`, `/clash/rules/…`,
  // `/clash/nodes/…`, `/clash/providers/…`) is not here: that is this Mac's loopback alone.
  ["GET", "/clash"],
  ["PUT", "/clash/settings"],
  ["GET", "/clash/templates/:name"],
  ["GET", "/clash/dns"],
  ["POST", "/clash/check"],
  ["POST", "/clash/source"],
  ["DELETE", "/clash/source"],
  ["POST", "/clash/update"],
  ["POST", "/clash/subscriptions"],
  ["PATCH", "/clash/subscriptions/:id"],
  ["DELETE", "/clash/subscriptions/:id"],
  ["POST", "/clash/subscriptions/:id/update"],
  ["POST", "/clash/node"],
  ["POST", "/clash/select"],
  ["POST", "/clash/manual"],
  ["POST", "/clash/group"],
  ["POST", "/clash/delays"],
  ["POST", "/clash/phone"],
  ["POST", "/clash/tun"],
  ["PUT", "/clash/controller"],
  // 设置 › Agents of this node from another node's screen (docs/agents-v0.md §12): the board its app made, and what is
  // asked of that app. Handing the board over and taking the actions are the app's own, on this Mac alone.
  ["GET", "/agents/board"],
  ["POST", "/agents/actions"],
  // Chat Room (docs/chatroom-v0.md): the rooms on this node, and the user in them.
  ["GET", "/rooms"],
  ["POST", "/rooms"],
  ["GET", "/rooms/attention"],
  ["GET", "/rooms/topics"],
  ["GET", "/rooms/avatars"],
  // The password book (vault/passwords.ts; user #356: 我可以看另一个节点的吗): a paired Mac or phone sees this node's.
  ["GET", "/passwords"],
  ["POST", "/passwords"],
  ["PATCH", "/passwords/:id"],
  ["DELETE", "/passwords/:id"],
  ["POST", "/passwords/:id/reveal"],
  ["POST", "/passwords/import"],
  ["POST", "/passwords/export"],
  ["GET", "/passwords/generate"],
  ["POST", "/vault/seal"],
  // This node's replacement, set from another node's Settings › Redaction (2026-11-28, user #89-#91): its switches and
  // its words, a room's too. A paired node only, never a phone, and a new word only sealed (api/redaction.ts). The
  // logs are not here: they hold the text as it was before the words were replaced.
  ["GET", "/redaction"],
  ["PATCH", "/redaction/settings"],
  ["POST", "/redaction/words"],
  ["DELETE", "/redaction/words/:wid"],
  ["GET", "/rooms/:id/redaction/words"],
  ["POST", "/rooms/:id/redaction/words"],
  ["DELETE", "/rooms/:id/redaction/words/:wid"],
  ["PUT", "/rooms/:id/seats/:handle/avatar"],
  ["GET", "/rooms/models"],
  ["PUT", "/rooms/models/:agent/:profile"],
  ["GET", "/rooms/settings"],
  ["PUT", "/rooms/settings"],
  // Cross-node room sessions & federation (#6064): peer-authenticated routes enforced in api/rooms.ts.
  ["GET", "/rooms/peers"],
  ["POST", "/rooms/federation/bind"],
  ["POST", "/rooms/federation/unbind"],
  ["POST", "/rooms/federation/deliver"],
  ["POST", "/rooms/federation/delivery-state"],
  ["POST", "/rooms/federation/turn-end"],
  ["POST", "/rooms/federation/rpc"],
  ["GET", "/rooms/federation/lease"],
  ["GET", "/rooms/federation/reconcile"],
  ["POST", "/rooms/federation/reconcile"],
  ["GET", "/rooms/federation/:roomId/manifest"],
  ["GET", "/rooms/federation/:roomId/blob"],
  ["PUT", "/rooms/federation/:roomId/upload"],
  ["GET", "/rooms/federation/terminal-screen"],
  ["GET", "/rooms/federation/terminal-browser"],
  ["GET", "/rooms/:id"],
  // A room carried from one node to another (rooms/carry.ts, user #328): exported whole, imported as a new room, and a
  // seat with no session running given one of this node's.
  ["GET", "/rooms/:id/export"],
  ["POST", "/rooms/import"],
  ["POST", "/rooms/:id/seats/:handle/terminal"],
  // Cross-node remote seat inspection & controls proxied through Host A (#6229).
  ["GET", "/rooms/:id/seats/:handle/terminal"],
  ["GET", "/rooms/:id/seats/:handle/record"],
  ["POST", "/rooms/:id/seats/:handle/retry"],
  ["GET", "/rooms/:id/seats/:handle/models"],
  ["POST", "/rooms/:id/seats/:handle/model"],
  ["POST", "/rooms/:id/seats/:handle/effort"],
  ["GET", "/rooms/:id/seats/:handle/profiles"],
  ["POST", "/rooms/:id/seats/:handle/continue-as"],
  // The room's stage (rooms/stage.ts, user #368).
  ["POST", "/rooms/:id/stage"],
  ["DELETE", "/rooms/:id/stage/:sid"],
  ["GET", "/rooms/:id/stage/:sid/screen"],
  ["GET", "/rooms/:id/stage/:sid/stream"],
  ["GET", "/rooms/:id/messages"],
  ["GET", "/rooms/:id/messages/numbers"],
  ["GET", "/rooms/:id/files"],
  ["GET", "/rooms/:id/files/content"],
  ["PUT", "/rooms/:id/files/content"],
  ["POST", "/rooms/:id/files/remove"],
  ["PATCH", "/rooms/:id"],
  ["DELETE", "/rooms/:id"],
  ["POST", "/rooms/:id/clear"],
  ["POST", "/rooms/:id/seats"],
  ["PATCH", "/rooms/:id/seats/:handle"],
  ["POST", "/rooms/:id/seats/:handle/resume"],
  ["GET", "/rooms/:id/seats/:handle/rewind/files"],
  ["POST", "/rooms/:id/seats/:handle/rewind/files"],
  ["GET", "/terminals/:id/rewind"],
  ["POST", "/terminals/:id/rewind"],
  ["DELETE", "/rooms/:id/seats/:handle"],
  ["POST", "/rooms/:id/messages"],
  ["DELETE", "/rooms/:id/messages/:seq"],
  ["POST", "/rooms/:id/messages/delete"],
  ["POST", "/rooms/:id/read"],
  // A topic followed, closed, opened again or read to its end from the phone (user #633).
  ["POST", "/rooms/:id/topics/:n"],
  ["POST", "/rooms/:id/poke"],
  ["POST", "/rooms/:id/rounds/ok"],
  ["PUT", "/rooms/:id/notes"],
  ["POST", "/rooms/:id/resume"],
  ["POST", "/rooms/:id/trust"],
  ["POST", "/rooms/:id/tasks"],
  ["PATCH", "/rooms/:id/tasks/:n"],
  ["DELETE", "/rooms/:id/tasks/:n"],
  // The dispatch desk of that node, opened and configured from another Mac's Dispatch page or Settings › Dispatch (user #263, #5053).
  ["GET", "/dispatch/desk"],
  ["PUT", "/dispatch/desk"],
  ["GET", "/dispatch/desk/instructions"],
  ["PUT", "/dispatch/desk/instructions"],
  ["POST", "/dispatch/desk/replace"],
  ["GET", "/settings/workdir"],
  // Whether one folder is trusted, for the tick of a new session (user #4186): asked of a folder it names, true or
  // false. The lists themselves are read and set on the Mac only.
  ["GET", "/settings/trusted-folders/check"],
  // Which agents' new terminals run over ACP on this node, set from another node's Settings › Agents (docs/acp-v0.md).
  ["GET", "/settings/acp"],
  ["PUT", "/settings/acp"],
  ["POST", "/settings/acp/install"],
  // What is answered for the user in a bypass terminal: read by a phone, set from another node (docs/terminal-v0.md).
  ["GET", "/settings/terminals"],
  ["PUT", "/settings/terminals"],
  ["GET", "/storage"],
  ["POST", "/storage/clear"],
  ["GET", "/update"],
  ["GET", "/update/release"],
  ["POST", "/update/release/check"],
  ["POST", "/update/release/prepare"],
  ["POST", "/update/release/install"],
  ["POST", "/update/install"],
  // What is at work and what waits for the user here, as this node's own Live Activity counts it: another node's
  // screens show it beside their own (docs/mesh-v0.md §5).
  ["GET", "/live"],
  // What lets this node push to the phone (docs/push-v0.md §2.7): the key its pushes are sealed with, the handles for
  // this node's relay, its card's look, the notifications it wants. How this node pushes is set on it alone
  // (`/push/settings`, never here).
  ["POST", "/push/register"],
  // Whether the phone's app is in front: its card's pushes alert for nothing then (docs/push-v0.md §2.7).
  ["POST", "/push/front"],
  // Edge Capability Layer (docs/edge-tools-v0.md §2.1): phone-only reverse-SSE execution routes and node-only 1-hop
  // mesh routes. Local admin/approval routes (`/edge/providers`, `/edge/grants`, `/edge/devices`, `/edge/admin/*`)
  // are NEVER on this allowlist.
  ["POST", "/edge/providers/register"],
  ["POST", "/edge/heartbeat"],
  ["GET", "/edge/jobs/pending"],
  ["GET", "/edge/stream"],
  ["POST", "/edge/jobs/:id/notice-ack"],
  ["POST", "/edge/jobs/:id/approval"],
  ["POST", "/edge/jobs/:id/claim"],
  ["POST", "/edge/jobs/:id/progress"],
  ["POST", "/edge/jobs/:id/result"],
  ["POST", "/edge/tunnels/:id/accept"],
  ["POST", "/edge/tunnels/:id/close"],
  ["GET", "/edge/local-approvals/pending"],
  ["POST", "/edge/local-approvals/:id/decision"],
  ["GET", "/edge/mesh/providers"],
  ["POST", "/edge/mesh/jobs"],
  ["GET", "/edge/mesh/jobs/:id"],
  ["POST", "/edge/mesh/jobs/:id/cancel"],
];

/** Routes the remote app answers itself; every other allowed route goes on to the local API unchanged. */
export const REMOTE_OWN_ROUTES: ReadonlySet<string> = new Set(["/healthz", "/pair", "/me", "/node", "/addresses", "/gate/pubkey"]);

function compile(pattern: string): RegExp {
  const body = pattern.split("/").map((seg) => (seg.startsWith(":") ? "[^/]+" : seg === "*" ? ".+" : seg.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))).join("/");
  return new RegExp(`^${body}$`);
}

const COMPILED = REMOTE_ROUTES.map(([method, pattern]) => ({ method, re: compile(pattern) }));

/** True when `method path` is on the list. `path` is the one the router matches on (Hono's `c.req.path`). */
export function remoteAllowed(method: string, path: string): boolean {
  return COMPILED.some((r) => r.method === method && r.re.test(path));
}
