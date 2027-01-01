/** Pure Grok Build helpers shared across `profiles/`, `sessions/`, and `terminals/` without violating layer boundaries. */

import { join } from "node:path";

/** The file a Grok session's conversation is in (`updates.jsonl`). */
export const GROK_RECORD = "updates.jsonl";

/** The sessions of the sub-agents a Grok session sent off, by their ids (`<dir>/subagents/<childId>`). */
export function grokChildren(dir: string, names: (dir: string) => string[]): string[] {
  return names(join(dir, "subagents")).filter((n) => /^[A-Za-z0-9_-]{1,80}$/.test(n));
}

/** Grok's built-in tools under the names the protected-path floor and the screens read (Claude Code's). Anything else —
 *  an MCP server's tool (`server__tool`), its scheduler, its image tools — goes as it is. */
const GROK_TOOLS: Readonly<Record<string, string>> = {
  run_terminal_command: "Bash", monitor: "Bash", read_file: "Read", search_replace: "Edit", hashline_edit: "Edit", write: "Write",
  grep: "Grep", list_dir: "LS", web_search: "WebSearch", web_fetch: "WebFetch", spawn_subagent: "Task", todo_write: "TodoWrite",
  ask_user_question: "AskUserQuestion",
};

/** A Grok tool call as the floor and the screens read one: Claude Code's name for the tool, and the file it names
 *  under `file_path` (Grok's `read_file` says `target_file`, its `list_dir` `target_directory`). */
export function grokTool(name: string, input: unknown): { tool: string; input: Record<string, unknown> } {
  const args = input && typeof input === "object" && !Array.isArray(input) ? { ...(input as Record<string, unknown>) } : {};
  if (name === "use_tool" && typeof args.tool_name === "string" && args.tool_name && args.tool_name !== "use_tool") {
    return grokTool(args.tool_name, args.tool_input);
  }
  const tool = GROK_TOOLS[name] ?? name;
  if ((tool === "Read" || tool === "Edit" || tool === "Write") && typeof args.file_path !== "string" && typeof args.target_file === "string") args.file_path = args.target_file;
  if ((tool === "LS" || tool === "Grep") && typeof args.path !== "string") {
    const dir = typeof args.target_directory === "string" ? args.target_directory : typeof args.directory === "string" ? args.directory : undefined;
    if (dir) args.path = dir;
  }
  // What it sends a sub-agent to do is the sub-agent's name on the screens; Grok's are all of one kind unless it says.
  if (tool === "Task" && typeof args.subagent_type !== "string") args.subagent_type = "general-purpose";
  return { tool, input: args };
}
