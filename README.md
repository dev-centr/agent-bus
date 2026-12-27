<div align="center">

<a href="https://github.com/dev-centr/agent-bus/blob/main/LICENSE"><img src="https://img.shields.io/github/license/dev-centr/agent-bus?style=for-the-badge" alt="License"></a>
<a href="https://github.com/dev-centr/agent-bus/issues"><img src="https://img.shields.io/github/issues/dev-centr/agent-bus?style=for-the-badge" alt="Issues"></a>

# Agent bus

An agent uses this catalog to drive a harness, including the harness it is already in. The command picks the door for that harness release.

People wiring an agent to an existing chat, or recording what to do when a studio removes a command, use this catalog instead of inventing a one-off each time.

</div>

## Names

The name is **agent-bus**. The same catalog is what these phrases are looking for: harness interconnect, agent interconnect, agentic interconnect, harness router, harness manager, harness talker, agent commander, and session-router (the first published name).

**harness-commander** is the layer for hops outside the harness MCP. It is not a second package.

## Install

From the registry:

```shell
dub fetch agent-bus
```

From a checkout, the command is a Dub executable. If DMD is not on `PATH`, pass `--compiler=ldc2`.

```shell
dub build --compiler=ldc2
```

## Use

Resolve the door for a Cursor release. A version that has no profile uses the newest older one, and the command prints the fork-and-pull-request checklist.

```shell
dub run --compiler=ldc2 -- resolve --app cursor --version 3.29.15 --operation prompt-existing-desktop-chat
```

`layer=mcp` means the harness's own MCP carries the action, and that MCP may route it inside the harness. `layer=harness-commander` means the hop leaves that MCP pattern: a CLI wrapper, a hack profile, or the warned state-database write.

Resume of a CLI session is a harness-commander hop:

```shell
dub run --compiler=ldc2 -- resolve --app cursor --version 3.29.15 --operation resume-cli-session
```

The state-database writer is the last door. It refuses a live Cursor database unless you pass both `--worst-case` and `--i-understand`. It inserts a user bubble and leaves the conversation blob unchanged, so it does not start a generation.

## ACP door

An `acp` door speaks the [Agent Client Protocol](https://agentclientprotocol.com/) to any agent that serves it on stdio. The profile names the launch command in `acp_launch`. agent-bus is the client: it sends `initialize`, opens or loads a session, sends the prompt, answers permission requests (`--permission`, default `reject`), and cancels a turn that runs past `--timeout`.

Profiles with ACP doors today: `cursor` 3.33.23 (`cursor-agent acp`) and `agy` 1.5.21 (`agy acp`, the Antigravity CLI).

```shell
agent-bus --profiles profiles acp-probe --app cursor --version 3.33.23 --try-session
agent-bus --profiles profiles submit --app cursor --version 3.33.23 --operation acp-session-prompt --chat-id <session> --cwd <folder> --text "Continue."
agent-bus --profiles profiles submit --app cursor --version 3.33.23 --operation acp-session-list
agent-bus --profiles profiles submit --app cursor --version 3.33.23 --operation create-chat --run
```

`acp-probe` sends only `initialize` (and an empty `session/new` with `--try-session`). It never sends a prompt. A `cli` door prints its command unless `--run` is set. `--dry-run` sends nothing.

## Model and prose style

`--model SLUG` picks the model on the harness that agent-bus drives. On an ACP door it calls `session/set_model` with the id the agent listed for that family (Cursor lists exact ids such as `gemini-4-neon[context=300k,reasoning_effort=high]`, so `gemini-4-neon-high` maps to that entry). On a CLI door it adds the profile's `model_args`.

`--model` also puts the per-model prose brief ahead of `--text`. The brief comes from `catalogs/model-style-profiles.sdl` in [dev-centr/agent-rules](https://github.com/dev-centr/agent-rules) (found through `AGENT_RULES_PATH` or `CODE_ROOT`), with an embedded copy as the fallback. It is the same brief [dev-centr/harness](https://github.com/dev-centr/harness) writes when it spawns a node. `--style MODE` picks another prose mode and `--style none` sends the text as given.

## Email envelope delivery

`deliver-email` routes an RFC-5322 or JSON email envelope (for example from [gent-mail](https://github.com/dev-centr/gent-mail)) to the matching harness door. It infers the harness and optional `+chatId` subaddress from `To:`, picks the newest matching profile when `--version` is omitted, and prepends an explicit email-format disclosure header before the body.

```shell
agent-bus --profiles profiles deliver-email --email-file reply.eml --dry-run
agent-bus --profiles profiles submit --app cursor --version 3.33.23 --operation acp-session-prompt --email-stdin --run
```

```shell
agent-bus --profiles profiles style-brief --model grok-4.7-high
agent-bus --profiles profiles submit --app cursor --version 3.33.23 --operation acp-session-new --model gemini-4-neon-high --cwd <folder> --text "Write the launch post."
```

## Quota resume

`agent-bus quota-resume` re-prompts sessions that stalled when a usage window ran out. The queue is a JSON5 registry checked against `schemas/quota-resume/quota-resume.schema.json`. Start from `schemas/quota-resume/quota-resume.example.json5`.

```shell
agent-bus --profiles profiles quota-resume list
agent-bus --profiles profiles quota-resume check
agent-bus --profiles profiles quota-resume run --dry-run
agent-bus --profiles profiles quota-resume run
```

Schedule `run` hourly; it only acts on entries that are due. See [docs/design/quota-resume.adoc](docs/design/quota-resume.adoc).

## Grok Bot doors (`ipc -> gateway -> cli`)

Grok Bot (`app: "grok-bot"`, desktop `1.15.1`) is distinct from the standalone Grok Build CLI (`app: "grok"`) and Cursor CLI (`app: "cursor"`). `profiles/grok-bot/1.15.1.json` orders its transports by performance:

1. **`ipc`** (fastest, warm): owner-only Windows Named Pipe (`\\.\pipe\agent-bus-grok-bot-<user>`) or POSIX `0600` Unix socket served by `agent-bus grok-bot-bridge serve`.
2. **`gateway`** (native stateless fallback): in-process DPAPI/CNG Safe Storage decryption (`gateway-descriptor.json` v1–v4) + WinHTTP HTTPS client, with `EnsureSandBox` refresh on `417 pod_hibernated`.
3. **`cli`** (external fallback): `gbot` (`grok-bot-cli`) CLI wrapper when installed.

Use `--door ipc|gateway|cli` to select a transport explicitly or `--no-fallback` to disable automatic fallback. Fallback only runs on `Outcome.unavailable` and never after `delivery=unknown`.

```shell
agent-bus --profiles profiles grok-bot-probe --live
agent-bus --profiles profiles grok-bot-bridge serve
agent-bus --profiles profiles grok-bot-bridge status
agent-bus --profiles profiles submit --app grok-bot --version 1.15.1 --operation list-bots
agent-bus --profiles profiles submit --app grok-bot --version 1.15.1 --operation send-prompt --chat-id General --text "Ping" --wait-reply
```

### Optional `grok-bot-cli` (`gbot`) fallback & offline installer

`agent-bus` does not require `grok-bot-cli`. To inspect your environment, print the right install command (or the upstream repo link when the environment cannot be identified), or auto-install it:

```shell
agent-bus --profiles profiles deps check grok-bot-cli
agent-bus --profiles profiles deps install-cmd grok-bot-cli
agent-bus --profiles profiles deps install grok-bot-cli --dry-run
agent-bus --profiles profiles deps install grok-bot-cli
```

Pass `--offline` (and optionally `--offline-bundle path/to/grok-bot-cli.tgz`) to install from a bundled tarball with zero network access.

- **Windows installer (`installer.kdl` via Ibex):** Run `tools/stage-installer.ps1` (stages SHA-512-verified `vendor/grok-bot-cli.tgz` by default; pass `-Slim` to omit it). The installer presents an optional `"Grok Bot CLI fallback"` component (off by default; enable silently with `/WITH_GROK_BOT_CLI`).
- **Install scripts:** `tools/install.ps1 -WithGrokBotCli` (Windows) and `tools/install.sh --with-grok-bot-cli` (macOS/Linux/FreeBSD).

## Profiles

Add `profiles/<app>/<version>.json` with `mcp`, `acp`, `cli`, `hack`, and `worst_case` for each operation. A profile with `acp` doors also sets `acp_launch`, and may set `acp_auth_method` when the agent asks for `authenticate` after its own CLI login. Read `removed-features.md` before adding a door.

`tools/acp-fixture/` holds a stand-in ACP agent and its profile for offline checks: `agent-bus --profiles tools/acp-fixture/profiles acp-probe --app fake-acp --version 1.0.0` (it runs `python3`).

## Built with

**Runtime**

- [D](https://dlang.org/) and [Dub](https://dub.pm/)
- [LDC](https://github.com/ldc-developers/ldc) when DMD is not installed
- [d2sqlite3](https://github.com/dlang-community/d2sqlite3) and the SQLite library it ships, for the last-resort composer write

## Changelog

See [CHANGELOG.adoc](CHANGELOG.adoc).
