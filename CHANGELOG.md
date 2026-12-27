# Changelog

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
