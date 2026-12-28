module agentbus.bridges;

// Unified status inspector and safe setup helper for local harness bridges
// across every harness cataloged by `agent-bus`.
//
// Only Antigravity App (required for visible UI threads via `agentapi`) and
// Grok Bot Desktop (optional warm IPC bridge ahead of cold HTTPS gateway)
// need local IPC bridge processes. Every other harness exposes native CLI
// and/or ACP doors directly.

import std.file : exists;
import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.process : Config, environment, execute;
import std.string : splitLines, strip;

import agentbus.antigravity_ipc : antigravityIpcCall, defaultAntigravityIpcPath,
    defaultAntigravitySidecarsDir, findAntigravityAppExe, installAntigravitySidecar,
    loadAntigravityQueue, resolveAgentApiArgv;
import agentbus.grokbot_ipc : defaultGrokBotIpcPath, ipcCall;
import agentbus.grokbot_session : inspectGrokBotSession;

struct HarnessBridgeStatus
{
    string harness;
    string displayName;
    bool installed;
    bool needsBridge;
    bool bridgeInstalled;
    bool bridgeRunning;
    string state; // "ready" | "needs-enable" | "needs-install" | "cold-gateway-only" | "needs-login" | "needs-cli" | "not-installed"
    string transport;
    string detail;
    string nextAction;
    long queuedCount;
}

private string findCliOnPath(string name)
{
    version (Windows)
    {
        try
        {
            auto r = execute(["where", name], null, Config.suppressConsole);
            if (r.status == 0)
            {
                foreach (line; r.output.splitLines)
                {
                    auto s = line.strip;
                    if (s.length && exists(s))
                        return s;
                }
            }
        }
        catch (Exception)
        {
        }
    }
    else
    {
        try
        {
            auto r = execute(["which", name], null, Config.suppressConsole);
            if (r.status == 0)
            {
                auto s = r.output.strip;
                if (s.length && exists(s))
                    return s;
            }
        }
        catch (Exception)
        {
        }
    }
    return "";
}

private bool isCursorDesktopInstalled()
{
    version (Windows)
    {
        auto localApp = environment.get("LOCALAPPDATA", "").strip;
        if (localApp.length)
        {
            auto cand = buildPath(localApp, "Programs", "cursor", "Cursor.exe");
            if (exists(cand))
                return true;
        }
        return findCliOnPath("cursor").length > 0;
    }
    else version (OSX)
    {
        return exists("/Applications/Cursor.app") || findCliOnPath("cursor").length > 0;
    }
    else
    {
        return findCliOnPath("cursor").length > 0;
    }
}

private HarnessBridgeStatus inspectAntigravityBridge(string agIpcPath, string sidecarsDir)
{
    HarnessBridgeStatus s;
    s.harness = "antigravity";
    s.displayName = "Antigravity App";
    s.needsBridge = true;
    s.transport = "sidecar-ipc (agentapi)";

    auto ipcPath = agIpcPath.length ? agIpcPath : defaultAntigravityIpcPath("agent-bus-antigravity");
    auto rootSidecars = sidecarsDir.length ? sidecarsDir : defaultAntigravitySidecarsDir();
    auto manifestPath = buildPath(rootSidecars, "agent-bus-bridge", "sidecar.json");
    auto appExe = findAntigravityAppExe();
    auto agentApiArgv = resolveAgentApiArgv();
    s.installed = appExe.length > 0 || agentApiArgv.length > 0;
    s.bridgeInstalled = exists(manifestPath);
    s.queuedCount = cast(long) loadAntigravityQueue().length;

    if (!s.installed)
    {
        s.state = "not-installed";
        s.detail = "Antigravity App / agentapi not found.";
        return s;
    }

    auto ping = antigravityIpcCall(ipcPath, "ping", parseJSON(`{}`), 150);
    s.bridgeRunning = ping.ok;
    if (ping.ok)
    {
        s.state = "ready";
        s.detail = "Agent Bus Bridge pipe is online (" ~ ipcPath ~ ").";
    }
    else if (s.bridgeInstalled)
    {
        s.state = "needs-enable";
        s.detail = "sidecar.json is installed, but bridge pipe is offline.";
        s.nextAction = "Enable 'Agent Bus Bridge' in Antigravity Automations (or ensure Antigravity App is running with 'Run in background' enabled).";
    }
    else
    {
        s.state = "needs-install";
        s.detail = "Agent Bus Bridge sidecar is not installed.";
        s.nextAction = "Run 'agent-bus antigravity-bridge install-sidecar', then enable 'Agent Bus Bridge' in Antigravity Automations.";
    }
    return s;
}

private HarnessBridgeStatus inspectGrokBotBridge(string gbIpcPath)
{
    HarnessBridgeStatus s;
    s.harness = "grok-bot";
    s.displayName = "Grok Bot Desktop";
    s.needsBridge = true;
    s.bridgeInstalled = true; // built into agent-bus
    s.transport = "ipc -> gateway -> cli";

    auto info = inspectGrokBotSession();
    s.installed = info.desktop.present;
    if (!s.installed)
    {
        s.state = "not-installed";
        s.detail = "Grok Bot desktop app not detected.";
        return s;
    }

    auto ipcPath = gbIpcPath.length ? gbIpcPath : defaultGrokBotIpcPath("agent-bus-grok-bot");
    auto ping = ipcCall(ipcPath, "ping", parseJSON(`{}`), 150);
    s.bridgeRunning = ping.ok;
    if (ping.ok)
    {
        s.state = "ready";
        s.detail = "Warm IPC bridge is online (" ~ ipcPath ~ ").";
    }
    else if (info.desktop.signedIn && info.descriptorUsable)
    {
        s.state = "cold-gateway-only";
        s.detail = "Signed in with usable gateway descriptor; warm IPC bridge is not running.";
        s.nextAction = "Optional warm IPC: run 'agent-bus grok-bot-bridge serve' as a normal OS background/startup daemon (not Rundock). Cold gateway already works.";
    }
    else
    {
        s.state = "needs-login";
        s.detail = info.desktop.signedIn
            ? "Grok Bot desktop is signed in, but gateway descriptor is not usable yet."
            : "Grok Bot desktop is not signed in.";
        s.nextAction = "Sign in to the Grok Bot desktop app.";
    }
    return s;
}

private HarnessBridgeStatus inspectCursorBridge()
{
    HarnessBridgeStatus s;
    s.harness = "cursor";
    s.displayName = "Cursor";
    s.needsBridge = false;
    s.transport = "acp / cli";

    auto cliPath = findCliOnPath("cursor-agent");
    if (!cliPath.length)
        cliPath = findCliOnPath("agent");
    auto desktopInstalled = isCursorDesktopInstalled();
    s.installed = cliPath.length > 0 || desktopInstalled;

    if (!s.installed)
    {
        s.state = "not-installed";
        s.detail = "Cursor desktop and cursor-agent CLI not found.";
        return s;
    }
    if (cliPath.length)
    {
        s.state = "ready";
        s.detail = "Native CLI/ACP available (" ~ cliPath ~ "); desktop composer store has no official bridge. Use cursor-session-sync if CLI auth lapses.";
    }
    else
    {
        s.state = "needs-cli";
        s.detail = "Cursor desktop is installed, but cursor-agent CLI was not found on PATH.";
        s.nextAction = "Install Cursor Agent CLI ('cursor-agent') for ACP/headless doors.";
    }
    return s;
}

private HarnessBridgeStatus inspectNativeCliHarness(
    string harness,
    string displayName,
    string binary,
    string transport,
    string readyDetail
)
{
    HarnessBridgeStatus s;
    s.harness = harness;
    s.displayName = displayName;
    s.needsBridge = false;
    s.transport = transport;

    auto path = findCliOnPath(binary);
    s.installed = path.length > 0;
    if (s.installed)
    {
        s.state = "ready";
        s.detail = readyDetail ~ " (" ~ path ~ ").";
    }
    else
    {
        s.state = "not-installed";
        s.detail = binary ~ " not found on PATH.";
    }
    return s;
}

HarnessBridgeStatus[] inspectAllHarnessBridges(
    string agIpcPath = "",
    string gbIpcPath = "",
    string sidecarsDir = ""
)
{
    return [
        inspectAntigravityBridge(agIpcPath, sidecarsDir),
        inspectGrokBotBridge(gbIpcPath),
        inspectCursorBridge(),
        inspectNativeCliHarness("codex", "Codex CLI", "codex", "native cli (exec / queue)", "Native shared session store; no sidecar needed"),
        inspectNativeCliHarness("hermes", "Hermes Agent", "hermes", "acp / cli", "Native ACP and non-interactive chat; no sidecar needed"),
        inspectNativeCliHarness("claude", "Claude Code", "claude", "native cli (-p / --resume)", "Native shared session store; no sidecar needed"),
        inspectNativeCliHarness("grok", "Grok Build CLI", "grok", "native cli (-p / --resume)", "Standalone CLI; no sidecar needed"),
        inspectNativeCliHarness("harness", "DevCentr Harness", "harness", "mcp / cli", "Native MCP and CLI doors; no sidecar needed"),
    ];
}

JSONValue bridgeStatusToJson(const ref HarnessBridgeStatus s)
{
    JSONValue o = JSONValue.emptyObject;
    o["harness"] = s.harness;
    o["displayName"] = s.displayName;
    o["installed"] = s.installed;
    o["needsBridge"] = s.needsBridge;
    o["bridgeInstalled"] = s.bridgeInstalled;
    o["bridgeRunning"] = s.bridgeRunning;
    o["state"] = s.state;
    o["transport"] = s.transport;
    o["detail"] = s.detail;
    o["nextAction"] = s.nextAction;
    o["queuedCount"] = s.queuedCount;
    return o;
}

JSONValue bridgesReportToJson(HarnessBridgeStatus[] list)
{
    JSONValue root = JSONValue.emptyObject;
    JSONValue arr = JSONValue(JSONValue[].init);
    foreach (s; list)
        arr.array ~= bridgeStatusToJson(s);
    root["bridges"] = arr;
    return root;
}

/// Performs safe, non-destructive bridge setup (never edits Antigravity `config.json`
/// and never auto-enables sidecars).
JSONValue setupHarnessBridges(
    string binaryPath,
    bool dryRun = false,
    string sidecarsDir = "",
    string agIpcPath = "",
    string gbIpcPath = ""
)
{
    auto list = inspectAllHarnessBridges(agIpcPath, gbIpcPath, sidecarsDir);
    JSONValue actions = JSONValue(JSONValue[].init);
    JSONValue nextActions = JSONValue(JSONValue[].init);

    foreach (ref s; list)
    {
        if (s.harness == "antigravity" && s.state == "needs-install")
        {
            auto manifestPath = installAntigravitySidecar(binaryPath, "agent-bus-bridge", sidecarsDir, agIpcPath, dryRun);
            JSONValue act = JSONValue.emptyObject;
            act["harness"] = "antigravity";
            act["action"] = dryRun ? "would-install-antigravity-sidecar-disabled" : "installed-antigravity-sidecar-disabled";
            act["manifestPath"] = manifestPath;
            actions.array ~= act;
            if (!dryRun)
            {
                s.bridgeInstalled = true;
                s.state = "needs-enable";
                s.detail = "sidecar.json installed (disabled); waiting for user enablement.";
                s.nextAction = "Enable 'Agent Bus Bridge' in Antigravity Automations (or ensure Antigravity App is running with 'Run in background' enabled).";
            }
        }
        if (s.nextAction.length)
        {
            JSONValue na = JSONValue.emptyObject;
            na["harness"] = s.harness;
            na["state"] = s.state;
            na["nextAction"] = s.nextAction;
            nextActions.array ~= na;
        }
    }

    JSONValue root = JSONValue.emptyObject;
    root["dryRun"] = dryRun;
    root["actionsTaken"] = actions;
    root["remainingNextActions"] = nextActions;
    root["bridges"] = bridgesReportToJson(list)["bridges"];
    return root;
}

unittest
{
    HarnessBridgeStatus sample;
    sample.harness = "codex";
    sample.displayName = "Codex CLI";
    sample.installed = true;
    sample.needsBridge = false;
    sample.state = "ready";
    sample.transport = "native cli (exec / queue)";
    sample.detail = "ok";

    auto report = bridgesReportToJson([sample]);
    assert("bridges" in report && report["bridges"].array.length == 1);
    assert(report["bridges"].array[0]["harness"].str == "codex");
    assert(report["bridges"].array[0]["state"].str == "ready");

    import std.file : rmdirRecurse, tempDir;
    import std.uuid : randomUUID;

    auto tmpRoot = buildPath(tempDir, "agent-bus-bridges-test-" ~ randomUUID().toString()[0 .. 8]);
    scope (exit)
    {
        if (exists(tmpRoot))
            rmdirRecurse(tmpRoot);
    }

    auto res = setupHarnessBridges(`Z:\code\agent-bus.exe`, false, tmpRoot,
        defaultAntigravityIpcPath("agent-bus-test-absent-" ~ randomUUID().toString()[0 .. 8]));
    assert("bridges" in res && res["bridges"].array.length == 8);
    assert(!exists(buildPath(tmpRoot, "config.json")));
    // If Antigravity is present on this test host, sidecar.json should have been created disabled.
    if (findAntigravityAppExe().length || resolveAgentApiArgv().length)
        assert(exists(buildPath(tmpRoot, "agent-bus-bridge", "sidecar.json")));
}
