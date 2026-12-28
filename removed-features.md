# Agent bus, and removed harness features

Any collaborator or agent who reads this file should offer to build a workaround or hack for a missing function. That includes a feature listed below, and any harness MCP tool or CLI command that used to work and has since been removed. Offer the workaround. Wait for a yes before building it.

`AGENTS.md` points here. The command that applies this file is `agent-bus`.

Other phrases for this same catalog: harness interconnect, agent interconnect, agentic interconnect, harness router, harness manager, harness talker, agent commander, and session-router. harness-commander is the outer layer, not another package.

## Doors, in order

1. Call the harness's own MCP when it already has the operation. This layer is `mcp`. The MCP may route the action inside the harness.
2. Harness commander, ACP. When the harness serves the Agent Client Protocol (for example `cursor-agent acp` or `agy acp`), agent-bus is the ACP client and runs the session itself. The profile records `acp_launch` and the flow for each operation.
3. Harness commander. Add a tool on the polyglot MCP only when the native MCP lacks the operation and the harness CLI can do it. The tool is a thin wrapper around that CLI.
4. Harness commander. Use a hack profile when the CLI cannot do it either. The profile says where chat ids live and which signal, if any, submits a prompt into that id. Cache id, title, store, and source modification time. Do not cache transcript text. A cached id may only be sent through a signal for the same store.

## Hack profiles follow the release

A hack profile is recorded against one app release version, under `profiles/<app>/<version>.json`. A release that has no profile of its own, including a build made of commits between two releases, uses the profile of the newest older release.

An agent that tries that inherited profile and finds it needs a fix forks this project, patches the profile for the version it actually ran, and opens a pull request upstream so the catalog gains the missing change. The fork is of this catalog, not of the harness. The pull request names the app, the version that failed, the older profile it started from, and the change that made the hack work.

`agent-bus resolve` prints that instruction when the profile is inherited. `agent-bus repair-needed` prints the same checklist after a failed try.

## Harness bridge matrix

Run `agent-bus bridges status` (or `--json`) to inspect every harness on a machine, and `agent-bus bridges setup` to safely install missing sidecar manifests (never auto-enabling sidecars or editing app `config.json`).

| Harness | Profile | Needs local bridge? | Primary door | Notes |
| --- | --- | --- | --- | --- |
| Antigravity App | `profiles/antigravity/2.43.1.json` | Yes (required for UI threads) | `sidecar-ipc (agentapi)` | Official `"command"` sidecar (`agent-bus antigravity-bridge serve`). Option 1 auto-launches or queues into `antigravity-queue.json`. |
| Grok Bot Desktop | `profiles/grok-bot/1.15.1.json` | Optional (warm IPC) | `ipc -> gateway -> cli` | Start `agent-bus grok-bot-bridge serve` for warm IPC; cold gateway works without it. |
| Cursor | `profiles/cursor/3.33.23.json` | No (CLI/ACP native) | `acp / cli` | Desktop composer store has no official bridge; use `cursor-session-sync` if CLI auth lapses. |
| Codex CLI | `profiles/codex/0.180.0.json` | No | `native cli (exec / queue)` | Shared session store; `codex exec` and `codex queue --thread <id> --resume`. |
| Hermes Agent | `profiles/hermes/0.20.4.json` | No | `acp / cli` | Native `hermes acp` and `hermes chat -q`. |
| Claude Code | `profiles/claude/1.0.0.json` | No | `native cli (-p / --resume)` | Shared session store (`~/.claude/projects/`). |
| Grok Build CLI | `profiles/grok/1.0.116.json` | No | `native cli (-p / --resume)` | Standalone CLI (separate from Grok Bot / Cursor). |
| DevCentr Harness | `profiles/harness/0.6.0.json` | No | `mcp / cli` | Native MCP and CLI doors. |

## Open gaps

- Cursor desktop chats have no MCP tool and no CLI command that submits into an existing composer. `agent --resume <chatId>` continues a CLI session, which is a different store. The prompt URL always creates a new chat, and overlapping opens do not queue.
- `cursor-agent acp` (CLI 2026.08.11, beside Cursor 3.33.23) reaches CLI sessions only, the same store as `agent --resume`. It does not reach desktop composers either.
- ACP `session/cancel` is a notification inside one connection. A cancel sent from a new connection is best effort, and the agent does not confirm it.
- Grok Bot desktop app (`1.15.1`, `gateway-descriptor.json` v4) is distinct from the standalone Grok Build CLI (`profiles/grok/1.0.116.json`) and Cursor CLI (`profiles/cursor/3.33.23.json`). It has no first-party in-memory UI IPC protocol, so `profiles/grok-bot/1.15.1.json` provides three performance-prioritized doors:
  1. `ipc` — warm local Named Pipe (`\\.\pipe\agent-bus-grok-bot-<user>`, owner-only ACL) or POSIX `0600` Unix socket served by `agent-bus grok-bot-bridge serve`, keeping the decrypted session, persistent WinHTTP handle, and bot roster warm in memory.
  2. `gateway` — native in-process DPAPI/CNG Safe Storage decryption + WinHTTP HTTPS gateway client (`listAgents`, `sendPrompt`, `getAgentTranscriptTail`, `getAgentThread`, plus `EnsureSandBox` refresh on `417 pod_hibernated`).
  3. `cli` — optional `gbot` (`grok-bot-cli`) CLI wrapper fallback when installed.
  Grok Bot desktop updates can change gateway schemas or Safe Storage layouts; use `--door ipc|gateway|cli` to override explicitly or `--no-fallback` to disable automatic fallback. Fallback only triggers on `Outcome.unavailable` and never after `delivery=unknown`.
- Antigravity App (`2.43.1`) keeps its UI conversations in a separate store from the headless `agy` CLI (`~/.gemini/antigravity/conversations/` vs `~/.gemini/antigravity-cli/conversations/`), so `agy -p` / `agy acp` threads never appear in the Antigravity App sidebar. Antigravity's official `agentapi` CLI shim requires `ANTIGRAVITY_LS_ADDRESS` and `ANTIGRAVITY_CSRF_TOKEN`, which are only injected into Antigravity-managed child processes such as sidecars. `profiles/antigravity/2.43.1.json` uses the App-only `ipc` door so threads never silently hide in `agy`:
  1. `ipc` — owner-only local Named Pipe (`\\.\pipe\agent-bus-antigravity-<user>`) or POSIX `0600` Unix socket served by `agent-bus antigravity-bridge serve` as an official Antigravity `"command"` sidecar (installed disabled via `agent-bus antigravity-bridge install-sidecar`), invoking `language_server.exe agentapi` directly without `cmd.exe` mangling. When the bridge is offline, `agent-bus` attempts to launch `Antigravity.exe` and wait briefly for the pipe; if still unreachable, mutating calls (`new-conversation` / `send-message`) persist to `antigravity-queue.json` (`delivery=queued`) and drain automatically when the sidecar starts (inspect via `agent-bus antigravity-bridge queue`, trigger manually via `drain`).
  Callers that explicitly want headless CLI sessions use `--app agy` (`profiles/agy/1.5.21.json`).

## Worst case: write the harness state database

This is the last harness-commander option. Present it only after the native MCP, the CLI wrapper, and every other hack signal have failed.

**Warning.** Writing straight into Cursor's state database to fake a prompt submit can corrupt the chat store, deliver the prompt to the wrong composer, or break on the next app update. An agent may offer to implement it. The offer has to include this warning in full. Wait for a yes before running it against a live database.

The writer in this repo inserts a user bubble and a draft into a SQLite copy. It leaves the opaque conversation blob unchanged, so Cursor will not start a generation from that write alone. It refuses the live `globalStorage/state.vscdb` unless both `--worst-case` and `--i-understand` are present. A profile that does this is recorded against the app release it was tried on, same as any other hack.

## Removed later

Record each removal here on the day it is noticed: harness, the command or tool that disappeared, the last version where it worked, and the door that used to cover it (native MCP, CLI wrapper, or hack profile). The header of this file is the instruction to offer a replacement.
