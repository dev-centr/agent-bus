# Agent bus

Read `removed-features.md` before changing doors, profiles, or the state-database writer.

An agent drives a harness, including the one it is in. `layer=mcp` stays inside that harness's MCP. `layer=harness-commander` is the CLI wrapper, the hack profile, or the warned state-database write.

The package name stays `agent-bus`. Harness interconnect, agent interconnect, agentic interconnect, harness router, harness manager, harness talker, agent commander, and session-router are search phrases for this repo.

Hack profiles live in `profiles/<app>/<version>.json`. An unlisted release uses the newest older profile. If that inherited profile fails, fork this repo, patch the profile for the version that failed, and open a pull request. Do not fork the harness to record a catalog fix.

The state-database writer is the last door. Do not run it on a live Cursor database unless the person has accepted the warning in `removed-features.md` for that run.

ACP doors (`acp_launch` plus an `acp` flow per operation) sit after the harness MCP and before the CLI wrapper. `acp-probe` checks an agent without sending a prompt. Never pass `--auth-method` or run a harness login on the person's behalf.

`quota-resume` re-prompts stalled sessions after a usage window resets. Its registry is JSON5 checked against `schemas/quota-resume/quota-resume.schema.json`. Do not register a scheduled task for it without the person's yes; `docs/design/quota-resume.adoc` lists the command to schedule. Reset windows per harness are data in `schemas/quota-resume/quota-providers.json5` (embedded at build time); cite a source for every change there.

`--model` and `--style` read the prose catalog in `dev-centr/agent-rules`. Keep `embeddedCatalog` in `source/agentbus/style.d` equal to `catalogs/model-style-profiles.sdl`; the unit test compares them when the agent-rules checkout is present.

Offline checks: `dub test --compiler=ldc2`, then `agent-bus --profiles tools/acp-fixture/profiles acp-probe --app fake-acp --version 1.0.0`.
