module agentbus.cli;

import std.string : indexOf, join, replace, startsWith, strip;

enum catalogVersion = import("VERSION").strip;

import std.conv : to;
import std.file : readText;
import std.stdio : stdin, stderr, writeln;

import agentbus.catalog : loadApp;
import agentbus.doors : Door, DoorError, repairChecklist, selectDoor, selectDoors;
import agentbus.email : defaultOperationForApp, EmailEnvelope, formatEmailDisclosurePrompt, parseEmailEnvelope;
import agentbus.execute : DoorRequest, DoorResult, Outcome, fillArgv, runAcp, runCli, runDoors;
import agentbus.state : ComposerNotFound, LiveDatabaseRefused, writeUserBubble;
import agentbus.versioning : parseVersion, Profile, VersionError, resolveProfile;

enum usage = "Usage: agent-bus [--profiles DIR] COMMAND [flags]

Commands:
  version
  resolve          --app A --version V --operation OP [--door auto|mcp|ipc|acp|gateway|cli|hack|worst_case]
  repair-needed    --app A --version V --profile-version P --operation OP
  submit           --app A --version V --operation OP [--chat-id ID] [--text T | --prompt-file FILE]
                   [--title TITLE] [--door auto|mcp|ipc|acp|gateway|cli|hack|worst_case] [--no-fallback]
                   [--ipc-path PATH] [--wait-reply] [--after ENTRY_ID] [--limit N]
                   [--email-file FILE | --email-stdin]
                   [--cwd DIR] [--timeout SECONDS] [--permission reject|allow-once|allow-always]
                   [--auth-method ID] [--model SLUG] [--style MODE|none] [--run] [--dry-run]
  deliver-email    (--email-file FILE | --email-stdin) [--app A] [--version V] [--operation OP]
                   [--door MODE] [--no-fallback]
                   [--chat-id ID] [--cwd DIR] [--model SLUG] [--style MODE|none] [--run] [--dry-run]
  style-brief      --model SLUG [--style MODE]
  acp-probe        --app A --version V [--cwd DIR] [--try-session]
  antigravity-bridge serve|status|stop|install-sidecar|queue|drain [--ipc-path PATH] [--idle-timeout SECONDS]
                   [--sidecar-id ID] [--out-dir DIR] [--binary PATH] [--dry-run]
  antigravity-probe [--ipc-path PATH]
  bridges          status|setup [--json] [--dry-run] [--ipc-path PATH] [--out-dir DIR] [--binary PATH]
  grok-bot-bridge  serve|status|stop [--ipc-path PATH] [--idle-timeout SECONDS]
  grok-bot-probe   [--ipc-path PATH] [--live]
  deps             check|install-cmd|install [grok-bot-cli] [--offline] [--offline-bundle FILE]
                   [--dry-run] [--force] [--json]
  channels         list|profiles|brief|register|unregister|enable|disable|test|send [flags]
  harnesses        [--json]
  quota-resume     list|check|run [--registry FILE] [--state FILE] [--entry ID] [--dry-run] [--now ISO]
                   [--no-probe] [--log FILE]

Doors run in the profile's performance-priority order (for grok-bot: ipc -> gateway -> cli).
Pass --door KIND to force one transport, or --no-fallback to disable automatic fallback.
Fallback only triggers on Outcome.unavailable and never after delivery=unknown.
An ipc, gateway, or acp door runs directly. A standalone cli door prints its command
unless --run is set. --dry-run prints what would run and sends nothing.
--email-file / --email-stdin accepts an RFC-5322 or JSON email envelope and
prepends an explicit email-format disclosure block before the body.
--model sets the harness model (ACP session/set_model, or the profile's
model_args on a cli door) and puts the per-model prose brief from the
agent-rules catalog ahead of --text. --style picks another prose mode;
--style none sends the text as given.
--channel ID prepends the static channel communication-norm brief ahead of --text.
quota-resume waits for each entry's own next check: a reset time the
harness reports (a usage probe or the quota answer), else the provider
table's smallest window, else 24 hours. --log appends output to FILE.";

struct Args
{
    string profiles;
    string command;
    string subcommand;
    string app;
    string versionText;
    string operation;
    string chatId;
    string text;
    string db;
    string profileVersion;
    string cwd;
    string permission = "reject";
    string authMethod;
    string registry;
    string statePath;
    string entry;
    string now;
    string model;
    string style;
    string logPath;
    string emailFile;
    string promptFile;
    string door = "auto";
    string ipcPath;
    string afterEntryId;
    string depName;
    string offlineBundle;
    string channel;
    string channelsFile;
    string channelName;
    string channelProfile;
    string channelTransport;
    string channelCommand;
    string channelEndpoint;
    string channelNotes;
    string channelEnabled;
    string topicId;
    string subject;
    string bodyText;
    string urgency;
    string layersFile;
    string title;
    string sidecarId;
    string outDir;
    string binaryPath;
    bool withSchema;
    int limit = 40;
    long idleTimeoutSeconds = 0;
    bool emailStdin;
    bool noFallback;
    bool waitReply;
    bool live;
    bool offline;
    bool force;
    bool jsonOut;
    long timeoutSeconds = 1800;
    bool worstCase;
    bool iUnderstand;
    bool runCliDoor;
    bool dryRun;
    bool trySession;
    bool noProbe;
}

int run(string[] argv, string defaultProfiles)
{
    Args args;
    string error;
    if (!parseArgs(argv, args, error))
    {
        stderr.writeln(error);
        return 1;
    }
    if (args.profiles.length == 0)
        args.profiles = defaultProfiles;
    switch (args.command)
    {
    case "version":
        writeln(catalogVersion);
        return 0;
    case "help":
        writeln(usage);
        return 0;
    case "style-brief":
        return styleBrief(args);
    case "repair-needed":
        writeln(repairChecklist(args.app, args.versionText, args.profileVersion, args.operation));
        return 0;
    case "acp-probe":
        return acpProbe(args);
    case "antigravity-bridge":
        return antigravityBridge(args);
    case "antigravity-probe":
        return antigravityProbe(args);
    case "bridges":
        return bridgesCommand(args);
    case "grok-bot-bridge":
        return grokBotBridge(args);
    case "grok-bot-probe":
        return grokBotProbe(args);
    case "deps":
        return depsCommand(args);
    case "channels":
        return channelsCommand(args);
    case "harnesses":
        return harnessesCommand(args);
    case "quota-resume":
        import agentbus.quotarun : quotaResume;
        return quotaResume(args);
    case "deliver-email":
        return deliverEmail(args);
    default:
        break;
    }
    if (args.promptFile.length && !args.text.length)
    {
        try
            args.text = readText(args.promptFile);
        catch (Exception exc)
        {
            stderr.writeln("Could not read --prompt-file: " ~ exc.msg);
            return 1;
        }
    }
    if (args.command == "submit" && (args.emailFile.length || args.emailStdin))
    {
        EmailEnvelope env;
        if (!loadEnvelopeArg(args, env, error))
        {
            stderr.writeln(error);
            return 1;
        }
        applyEmailDisclosure(args, env);
    }
    Door[] doors;
    if (!resolveDoors(args.profiles, args.app, args.versionText, args.operation, doors, error, args.door))
    {
        stderr.writeln(error);
        return 1;
    }
    if (args.command == "resolve")
    {
        printDoor(args, doors[0]);
        return 0;
    }
    if (args.command != "submit")
    {
        stderr.writeln("Unknown command " ~ args.command);
        return 1;
    }
    return submitDoors(args, doors);
}

/// Resolves all candidate doors for one operation in priority order.
bool resolveDoors(string profilesDir, string app, string versionText, string operation,
    out Door[] doors, out string error, string requestedDoor = "auto")
{
    try
    {
        bool inherited;
        auto profiles = loadApp(profilesDir, app);
        auto profile = resolveProfile(profiles, versionText, inherited);
        doors = selectDoors(profile, operation, inherited, requestedDoor);
        return true;
    }
    catch (VersionError exc)
        error = exc.msg;
    catch (DoorError exc)
        error = exc.msg;
    return false;
}

/// Resolves the primary door for one operation. Shared with quota-resume.
bool resolveDoor(string profilesDir, string app, string versionText, string operation, out Door door,
    out string error, string requestedDoor = "auto")
{
    Door[] doors;
    if (!resolveDoors(profilesDir, app, versionText, operation, doors, error, requestedDoor))
        return false;
    door = doors[0];
    return true;
}

DoorRequest requestFrom(Args args)
{
    DoorRequest request;
    request.chatId = args.chatId;
    request.text = args.text;
    request.cwd = args.cwd;
    request.permission = args.permission;
    request.timeoutSeconds = args.timeoutSeconds;
    request.authMethod = args.authMethod;
    request.clientVersion = catalogVersion;
    request.model = args.model;
    request.ipcPath = args.ipcPath;
    request.waitReply = args.waitReply;
    request.afterEntryId = args.afterEntryId;
    request.limit = args.limit;
    request.threadRootId = args.afterEntryId.length ? args.afterEntryId : args.entry;
    request.title = args.title;
    if (args.text.length && args.style != "none" && (args.model.length || args.style.length))
    {
        import agentbus.style : composePrompt, loadCatalog, resolveStyle;

        auto choice = resolveStyle(loadCatalog(), args.model, args.style);
        request.text = composePrompt(choice.brief, args.text);
    }
    if (request.text.length && args.channel.length)
    {
        import agentbus.channels : ChannelProfile, findChannelProfile, formatChannelBrief, loadChannelCatalog;

        auto chCat = loadChannelCatalog();
        ChannelProfile chProf;
        if (findChannelProfile(chCat, args.channel, chProf))
            request.text = formatChannelBrief(chProf, false) ~ "\n\n" ~ request.text;
    }
    return request;
}

/// Prints the style lines for a submit, so a dry run shows which prose is sent.
private void printStyle(Args args)
{
    if (args.style == "none" || (!args.model.length && !args.style.length))
        return;
    import agentbus.style : loadCatalog, resolveStyle;

    auto cat = loadCatalog();
    auto choice = resolveStyle(cat, args.model, args.style);
    writeln("style_profile=" ~ choice.profileId);
    writeln("style_mode=" ~ choice.mode);
    writeln("style_polarity=" ~ choice.polarity);
    writeln("style_catalog=" ~ cat.source);
    if (args.style.length && args.style != choice.mode)
        stderr.writeln("No style mode named " ~ args.style ~ "; the profile's mode was used.");
}

private int styleBrief(Args args)
{
    import agentbus.style : loadCatalog, resolveStyle;

    auto cat = loadCatalog();
    auto choice = resolveStyle(cat, args.model, args.style == "none" ? "" : args.style);
    writeln("style_catalog=" ~ cat.source);
    writeln(choice.brief);
    return 0;
}

private bool loadEnvelopeArg(const ref Args args, out EmailEnvelope env, out string error)
{
    string raw;
    try
    {
        if (args.emailFile.length)
            raw = readText(args.emailFile);
        else if (args.emailStdin)
        {
            foreach (chunk; stdin.byChunk(4096))
                raw ~= cast(string) chunk.idup;
        }
        else
        {
            error = "Pass --email-file <path> or --email-stdin.";
            return false;
        }
        env = parseEmailEnvelope(raw);
        return true;
    }
    catch (Exception exc)
    {
        error = "Could not read email envelope: " ~ exc.msg;
        return false;
    }
}

private void applyEmailDisclosure(ref Args args, const ref EmailEnvelope env)
{
    if (!args.chatId.length && env.chatId.length)
        args.chatId = env.chatId;
    args.text = formatEmailDisclosurePrompt(env);
    writeln("format=email");
    writeln("email_source_format=" ~ env.sourceFormat);
    if (env.fromAddr.length)
        writeln("email_from=" ~ env.fromAddr);
    if (env.toAddr.length)
        writeln("email_to=" ~ env.toAddr);
    if (env.subject.length)
        writeln("email_subject=" ~ env.subject);
    if (env.conversationId.length)
        writeln("email_conversation=" ~ env.conversationId);
    writeln("email_disclosed=true");
}

private string newestProfileVersion(string profilesDir, string app)
{
    auto profiles = loadApp(profilesDir, app);
    Profile best = profiles[0];
    auto bestVer = parseVersion(best.versionText);
    foreach (p; profiles[1 .. $])
    {
        auto cur = parseVersion(p.versionText);
        if (cur.major > bestVer.major
            || (cur.major == bestVer.major && cur.minor > bestVer.minor)
            || (cur.major == bestVer.major && cur.minor == bestVer.minor && cur.patch > bestVer.patch))
        {
            best = p;
            bestVer = cur;
        }
    }
    return best.versionText;
}

private int deliverEmail(Args args)
{
    EmailEnvelope env;
    string error;
    if (!loadEnvelopeArg(args, env, error))
    {
        stderr.writeln(error);
        return 1;
    }
    if (!args.app.length)
        args.app = env.harness;
    if (!args.app.length)
    {
        stderr.writeln("Could not infer target harness from email envelope; pass --app.");
        return 1;
    }
    if (!args.chatId.length && env.chatId.length)
        args.chatId = env.chatId;
    if (!args.operation.length)
        args.operation = defaultOperationForApp(args.app, args.chatId.length > 0);
    if (!args.versionText.length)
    {
        try
            args.versionText = newestProfileVersion(args.profiles, args.app);
        catch (VersionError exc)
        {
            stderr.writeln(exc.msg);
            return 1;
        }
    }
    Door[] doors;
    if (!resolveDoors(args.profiles, args.app, args.versionText, args.operation, doors, error, args.door))
    {
        stderr.writeln(error);
        return 1;
    }
    applyEmailDisclosure(args, env);
    return submitDoors(args, doors);
}

private int submitDoors(Args args, Door[] doors)
{
    auto primary = doors[0];
    if (doors.length == 1 && (primary.kind == "mcp" || primary.kind == "hack"
        || primary.kind == "worst_case" || primary.kind == "cli" || primary.kind == "acp"))
        return submit(args, primary);

    printStyle(args);
    if (primary.inherited)
        writeln(repairChecklist(args.app, args.versionText, primary.profileVersion, args.operation));

    string[] kinds;
    foreach (d; doors)
        kinds ~= d.kind;
    writeln("layer=harness-commander");
    writeln("doors=" ~ kinds.join(","));
    writeln("primary=" ~ primary.kind);
    if (doors.length > 1)
    {
        string[] fallbacks;
        foreach (d; doors[1 .. $])
            fallbacks ~= d.kind;
        writeln("fallback=" ~ (args.noFallback ? "disabled" : fallbacks.join(",")));
    }

    if (args.dryRun)
    {
        writeln("dry-run=true");
        foreach (d; doors)
            if (d.kind == "cli")
            {
                auto req = requestFrom(args);
                string missing;
                auto argv = fillArgv(d.argv, req, missing, d.modelArgs);
                writeln("cli=" ~ argv.join(" "));
            }
        return 0;
    }

    auto request = requestFrom(args);
    auto result = runDoors(doors, request, !args.noFallback, args.runCliDoor);
    if (result.doorKind == "cli" && !args.runCliDoor && result.outcome == Outcome.unavailable)
    {
        // All faster doors unavailable and --run was not passed: print the CLI fallback command cleanly.
        foreach (d; doors)
            if (d.kind == "cli")
            {
                string missing;
                auto argv = fillArgv(d.argv, request, missing, d.modelArgs);
                writeln("cli=" ~ argv.join(" "));
                if (missing.length)
                    writeln("missing=" ~ missing);
                break;
            }
        printResult(result);
        return 1;
    }
    printResult(result);
    return result.exitCode;
}

private int submit(Args args, Door door)
{
    printStyle(args);
    if (door.inherited)
        writeln(repairChecklist(args.app, args.versionText, door.profileVersion, args.operation));
    if (door.kind == "mcp")
    {
        writeln("layer=mcp");
        writeln("Call the harness MCP tool: " ~ door.detail);
        return 0;
    }
    if (door.kind == "acp")
    {
        writeln("layer=harness-commander");
        writeln("door=acp");
        writeln("acp=" ~ door.launch.join(" ") ~ " " ~ door.detail);
        if (args.dryRun)
        {
            writeln("dry-run=true");
            return 0;
        }
        auto result = runAcp(door, requestFrom(args));
        printResult(result);
        return result.exitCode;
    }
    if (door.kind == "cli")
    {
        writeln("layer=harness-commander");
        auto request = requestFrom(args);
        version (Windows)
        {
            // A cli door usually reaches the harness through a .cmd shim, and
            // cmd.exe ends an argument at a line break. Send the composed
            // brief as one line there. The ACP door keeps the line breaks.
            if (request.text != args.text)
                request.text = request.text.replace("\r\n", "\n").replace("\n\n", " ").replace("\n", " ");
        }
        string missing;
        auto argv = fillArgv(door.argv, request, missing, door.modelArgs);
        if (!args.runCliDoor || args.dryRun)
        {
            // Printed form, as before 0.3.0. Values are filled where given.
            writeln("cli=" ~ argv.join(" "));
            if (missing.length)
                writeln("missing=" ~ missing);
            return 0;
        }
        auto result = runCli(door, request);
        writeln("cli=" ~ result.commandLine.join(" "));
        printResult(result);
        return result.exitCode;
    }
    if (door.kind == "hack")
    {
        writeln("layer=harness-commander");
        writeln("hack=" ~ door.detail);
        return 0;
    }
    if (door.kind != "worst_case" || door.detail != "state-db")
    {
        stderr.writeln("No submitter for door " ~ door.kind ~ ".");
        return 1;
    }
    writeln("layer=harness-commander");
    writeln(door.warning);
    if (args.chatId.length == 0 || args.text.length == 0)
    {
        stderr.writeln("The state-database door needs --chat-id and --text.");
        return 1;
    }
    if (args.db.length == 0)
    {
        stderr.writeln("Refusing to write without --db.");
        return 2;
    }
    try
    {
        auto bubbleId = writeUserBubble(args.db, args.chatId, args.text, args.worstCase, args.iUnderstand);
        writeln("bubble=" ~ bubbleId);
        writeln("conversationState was left unchanged. This write does not start a generation.");
        return 0;
    }
    catch (LiveDatabaseRefused exc)
    {
        stderr.writeln(exc.msg);
        return 2;
    }
    catch (ComposerNotFound exc)
    {
        stderr.writeln(exc.msg);
        return 1;
    }
}

void printResult(DoorResult result)
{
    writeln("outcome=" ~ cast(string) result.outcome);
    if (result.doorKind.length)
        writeln("door=" ~ result.doorKind);
    if (result.delivery.length)
        writeln("delivery=" ~ result.delivery);
    if (result.messageId.length)
        writeln("message_id=" ~ result.messageId);
    if (result.latencyMs > 0 || result.doorKind.length)
        writeln("latency_ms=" ~ to!string(result.latencyMs));
    if (result.tried.length)
        writeln("tried=" ~ result.tried.join(" -> "));
    if (result.sessionId.length)
        writeln("session=" ~ result.sessionId);
    if (result.model.length)
        writeln("model=" ~ result.model);
    if (result.stopReason.length)
        writeln("stop_reason=" ~ result.stopReason);
    if (result.message.length)
        stderr.writeln(result.message);
    if (result.text.length)
    {
        writeln("--- agent ---");
        writeln(result.text);
    }
    if (result.outcome == Outcome.auth)
        stderr.writeln("The harness needs a login. agent-bus does not log in for you.");
}

/// Manages the Antigravity App sidecar IPC bridge (`serve|status|stop|install-sidecar|queue|drain`).
private int antigravityBridge(Args args)
{
    import std.file : exists, thisExePath;
    import std.json : JSONOptions, JSONValue, parseJSON;
    import std.stdio : stdout;
    import agentbus.antigravity_ipc : antigravityIpcCall, buildSidecarManifestJson,
        defaultAntigravityIpcPath, defaultAntigravityQueuePath, installAntigravitySidecar,
        loadAntigravityQueue, queueItemToJson, serveAntigravityBridge;

    auto ipcPath = args.ipcPath.length ? args.ipcPath : defaultAntigravityIpcPath("agent-bus-antigravity");
    switch (args.subcommand)
    {
    case "serve":
        writeln("ipc_path=" ~ ipcPath);
        writeln("status=listening");
        stderr.flush();
        stdout.flush();
        return serveAntigravityBridge(ipcPath, args.idleTimeoutSeconds);

    case "status":
        writeln("ipc_path=" ~ ipcPath);
        auto ping = antigravityIpcCall(ipcPath, "ping", parseJSON(`{}`), 200);
        if (!ping.ok)
        {
            writeln("running=false");
            writeln("reason=" ~ ping.message);
            return 1;
        }
        writeln("running=true");
        writeln("ping_ms=" ~ to!string(ping.latencyMs));
        auto st = antigravityIpcCall(ipcPath, "status", parseJSON(`{}`), 1000);
        if (st.ok)
            writeln(st.result.toPrettyString(JSONOptions.doNotEscapeSlashes));
        return 0;

    case "stop":
        writeln("ipc_path=" ~ ipcPath);
        auto stopped = antigravityIpcCall(ipcPath, "shutdown", parseJSON(`{}`), 500);
        if (!stopped.ok)
        {
            writeln("stopped=false");
            writeln("reason=" ~ stopped.message);
            return 1;
        }
        writeln("stopped=true");
        return 0;

    case "install-sidecar":
        auto binPath = args.binaryPath.length ? args.binaryPath : thisExePath();
        auto sidecarId = args.sidecarId.length ? args.sidecarId : "agent-bus-bridge";
        auto manifestPath = installAntigravitySidecar(binPath, sidecarId, args.outDir, args.ipcPath, args.dryRun);
        writeln("sidecar_id=" ~ sidecarId);
        writeln("sidecar_manifest=" ~ manifestPath);
        writeln("binary=" ~ binPath);
        writeln("dry_run=" ~ (args.dryRun ? "true" : "false"));
        if (args.dryRun)
            writeln(buildSidecarManifestJson(binPath, args.ipcPath));
        else if (exists(manifestPath))
            writeln("note=Created DISABLED. Enable '" ~ sidecarId ~ "' in Antigravity Automations.");
        return 0;

    case "queue":
        auto qPath = defaultAntigravityQueuePath();
        auto items = loadAntigravityQueue(qPath);
        writeln("queue_path=" ~ qPath);
        writeln("queued_count=" ~ to!string(items.length));
        JSONValue arr = JSONValue(JSONValue[].init);
        foreach (it; items)
            arr.array ~= queueItemToJson(it);
        writeln(arr.toPrettyString(JSONOptions.doNotEscapeSlashes));
        return 0;

    case "drain":
        writeln("ipc_path=" ~ ipcPath);
        auto drained = antigravityIpcCall(ipcPath, "drainQueue", parseJSON(`{}`), 500);
        if (!drained.ok)
        {
            writeln("drained=false");
            writeln("reason=" ~ drained.message);
            return 1;
        }
        writeln("drained=true");
        writeln(drained.result.toPrettyString(JSONOptions.doNotEscapeSlashes));
        return 0;

    default:
        stderr.writeln("antigravity-bridge needs serve, status, stop, install-sidecar, queue, or drain.");
        return 1;
    }
}

/// Read-only diagnostic probe for the Antigravity App sidecar bridge.
/// Never prints tokens or secrets.
private int antigravityProbe(Args args)
{
    import std.file : exists;
    import std.json : JSONOptions, parseJSON;
    import std.path : buildPath;
    import agentbus.antigravity_ipc : antigravityIpcCall, defaultAntigravityIpcPath,
        defaultAntigravityQueuePath, defaultAntigravitySidecarsDir, loadAntigravityQueue,
        resolveAgentApiArgv;

    auto ipcPath = args.ipcPath.length ? args.ipcPath : defaultAntigravityIpcPath("agent-bus-antigravity");
    auto sidecarId = args.sidecarId.length ? args.sidecarId : "agent-bus-bridge";
    auto manifestPath = buildPath(args.outDir.length ? args.outDir : defaultAntigravitySidecarsDir(),
        sidecarId, "sidecar.json");
    auto agentApiArgv = resolveAgentApiArgv();
    auto qPath = defaultAntigravityQueuePath();
    auto qItems = loadAntigravityQueue(qPath);

    writeln("ipc_path=" ~ ipcPath);
    writeln("sidecar_manifest=" ~ manifestPath);
    writeln("sidecar_installed=" ~ (exists(manifestPath) ? "true" : "false"));
    writeln("agentapi_available=" ~ (agentApiArgv.length ? "true" : "false"));
    if (agentApiArgv.length)
        writeln("agentapi_argv=" ~ agentApiArgv.join(" "));
    writeln("queue_path=" ~ qPath);
    writeln("queued_count=" ~ to!string(qItems.length));

    auto ping = antigravityIpcCall(ipcPath, "ping", parseJSON(`{}`), 150);
    writeln("ipc_running=" ~ (ping.ok ? "true" : "false"));
    if (ping.ok)
    {
        writeln("ipc_ping_ms=" ~ to!string(ping.latencyMs));
        auto st = antigravityIpcCall(ipcPath, "status", parseJSON(`{}`), 500);
        if (st.ok)
            writeln(st.result.toPrettyString(JSONOptions.doNotEscapeSlashes));
    }
    else if (ping.message.length)
    {
        writeln("reason=" ~ ping.message);
    }
    return 0;
}

/// Inspects or safely sets up local harness bridges across all known harnesses.
private int bridgesCommand(Args args)
{
    import std.file : thisExePath;
    import std.json : JSONOptions, JSONType;
    import agentbus.bridges : bridgesReportToJson, inspectAllHarnessBridges, setupHarnessBridges;

    switch (args.subcommand)
    {
    case "status":
        auto list = inspectAllHarnessBridges(args.ipcPath, "", args.outDir);
        if (args.jsonOut)
        {
            writeln(bridgesReportToJson(list).toPrettyString(JSONOptions.doNotEscapeSlashes));
            return 0;
        }
        foreach (s; list)
        {
            writeln(s.harness ~ "  [" ~ s.state ~ "]  " ~ s.transport
                ~ (s.queuedCount > 0 ? ("  queued=" ~ to!string(s.queuedCount)) : "")
                ~ (s.detail.length ? ("  " ~ s.detail) : ""));
            if (s.nextAction.length)
                writeln("  next: " ~ s.nextAction);
        }
        return 0;

    case "setup":
        auto binPath = args.binaryPath.length ? args.binaryPath : thisExePath();
        auto res = setupHarnessBridges(binPath, args.dryRun, args.outDir, args.ipcPath);
        if (args.jsonOut)
        {
            writeln(res.toPrettyString(JSONOptions.doNotEscapeSlashes));
            return 0;
        }
        writeln("dry_run=" ~ (args.dryRun ? "true" : "false"));
        if ("actionsTaken" in res && res["actionsTaken"].type == JSONType.array)
        {
            if (res["actionsTaken"].array.length == 0)
                writeln("actions=none");
            foreach (a; res["actionsTaken"].array)
                writeln("action=" ~ a["harness"].str ~ ":" ~ a["action"].str ~ " (" ~ a["manifestPath"].str ~ ")");
        }
        if ("remainingNextActions" in res && res["remainingNextActions"].type == JSONType.array)
        {
            foreach (na; res["remainingNextActions"].array)
                writeln("next[" ~ na["harness"].str ~ "]=" ~ na["nextAction"].str);
        }
        return 0;

    default:
        stderr.writeln("bridges needs status or setup.");
        return 1;
    }
}

/// Manages the warm local IPC bridge for Grok Bot (`serve|status|stop`).
private int grokBotBridge(Args args)
{
    import std.json : JSONOptions, JSONType, parseJSON;
    import agentbus.grokbot_gateway : GrokBotClient;
    import agentbus.grokbot_ipc : defaultGrokBotIpcPath, ipcCall, serveBridge;

    auto ipcPath = args.ipcPath.length ? args.ipcPath : defaultGrokBotIpcPath("agent-bus-grok-bot");
    switch (args.subcommand)
    {
    case "serve":
        auto client = new GrokBotClient();
        scope (exit)
            client.close();
        writeln("ipc_path=" ~ ipcPath);
        writeln("status=listening");
        stderr.flush();
        import std.stdio : stdout;
        stdout.flush();
        return serveBridge(ipcPath, client, args.idleTimeoutSeconds);

    case "status":
        writeln("ipc_path=" ~ ipcPath);
        auto ping = ipcCall(ipcPath, "ping", parseJSON(`{}`), 200);
        if (!ping.ok)
        {
            writeln("running=false");
            writeln("reason=" ~ ping.message);
            return 1;
        }
        writeln("running=true");
        writeln("ping_ms=" ~ to!string(ping.latencyMs));
        auto st = ipcCall(ipcPath, "status", parseJSON(`{}`), 1000);
        if (st.ok)
            writeln(st.result.toPrettyString(JSONOptions.doNotEscapeSlashes));
        return 0;

    case "stop":
        writeln("ipc_path=" ~ ipcPath);
        auto stopped = ipcCall(ipcPath, "shutdown", parseJSON(`{}`), 500);
        if (!stopped.ok)
        {
            writeln("stopped=false");
            writeln("reason=" ~ stopped.message);
            return 1;
        }
        writeln("stopped=true");
        return 0;

    default:
        stderr.writeln("grok-bot-bridge needs serve, status, or stop.");
        return 1;
    }
}

/// Read-only diagnostic probe for Grok Bot doors (`ipc`, `gateway`, `cli`).
/// Never prints tokens or secrets.
private int grokBotProbe(Args args)
{
    import std.json : JSONType, parseJSON;
    import std.process : Config, execute;
    import agentbus.grokbot_ipc : defaultGrokBotIpcPath, ipcCall;
    import agentbus.grokbot_session : inspectGrokBotSession;

    auto ipcPath = args.ipcPath.length ? args.ipcPath : defaultGrokBotIpcPath("agent-bus-grok-bot");
    writeln("ipc_path=" ~ ipcPath);
    auto ping = ipcCall(ipcPath, "ping", parseJSON(`{}`), 150);
    writeln("ipc_running=" ~ (ping.ok ? "true" : "false"));
    if (ping.ok)
        writeln("ipc_ping_ms=" ~ to!string(ping.latencyMs));

    auto info = inspectGrokBotSession();
    writeln("desktop_present=" ~ (info.desktop.present ? "true" : "false"));
    if (info.desktop.appVersion.length)
        writeln("desktop_version=" ~ info.desktop.appVersion);
    writeln("desktop_signed_in=" ~ (info.desktop.signedIn ? "true" : "false"));
    writeln("descriptor_present=" ~ (info.descriptorPresent ? "true" : "false"));
    writeln("descriptor_usable=" ~ (info.descriptorUsable ? "true" : "false"));
    if (info.descriptorVersion > 0)
        writeln("descriptor_version=" ~ to!string(info.descriptorVersion));
    if (info.gatewayHost.length)
        writeln("gateway_host=" ~ info.gatewayHost);
    writeln("has_app_credentials=" ~ (info.hasAppCredentials ? "true" : "false"));
    if (info.errorCode.length)
        writeln("descriptor_error=" ~ info.errorCode ~ " " ~ info.errorMessage);

    bool gbotFound;
    try
    {
        auto r = execute(["gbot", "--version"], null, Config.suppressConsole);
        gbotFound = r.status == 0;
    }
    catch (Exception)
        gbotFound = false;
    writeln("cli_gbot_available=" ~ (gbotFound ? "true" : "false"));
    if (!gbotFound)
    {
        import agentbus.deps : OptionalDep, adviseInstall, detectDepEnvironment, lookupOptionalDep;
        OptionalDep dep;
        if (lookupOptionalDep("grok-bot-cli", dep))
        {
            auto env = detectDepEnvironment(dep, args.offlineBundle);
            auto adv = adviseInstall(dep, env, args.offline);
            writeln("cli_gbot_install=" ~ (adv.installCommand.length ? adv.installCommand : adv.repoUrl));
            writeln("cli_gbot_repo=" ~ adv.repoUrl);
            if (adv.offlineBundlePath.length)
                writeln("cli_gbot_offline_bundle=" ~ adv.offlineBundlePath);
        }
    }

    if (!args.live)
        return 0;

    Door[] doors;
    string error;
    auto ver = info.desktop.appVersion.length ? info.desktop.appVersion : "1.15.1";
    if (!resolveDoors(args.profiles, "grok-bot", ver, "list-bots", doors, error, args.door))
    {
        stderr.writeln(error);
        return 1;
    }
    DoorRequest req;
    req.ipcPath = ipcPath;
    auto result = runDoors(doors, req, !args.noFallback, true);
    writeln("live_outcome=" ~ cast(string) result.outcome);
    writeln("live_door=" ~ result.doorKind);
    writeln("live_latency_ms=" ~ to!string(result.latencyMs));
    if (result.tried.length)
        writeln("live_tried=" ~ result.tried.join(" -> "));
    if (result.outcome == Outcome.ok)
    {
        try
        {
            auto parsed = parseJSON(result.text);
            if (parsed.type == JSONType.object && "agents" in parsed && parsed["agents"].type == JSONType.array)
            {
                writeln("bot_count=" ~ to!string(parsed["agents"].array.length));
                string[] names;
                foreach (a; parsed["agents"].array)
                {
                    if (a.type == JSONType.object && "name" in a && a["name"].type == JSONType.string)
                        names ~= a["name"].str ~ (
                            ("isGroup" in a && a["isGroup"].type == JSONType.true_) ? " [group]" : "");
                }
                if (names.length)
                    writeln("bots=" ~ names.join(", "));
            }
        }
        catch (Exception)
        {
        }
        return 0;
    }
    if (result.message.length)
        stderr.writeln(result.message);
    return 1;
}

/// Checks, prints the install command for, or installs optional dependencies (`grok-bot-cli`).
private int depsCommand(Args args)
{
    import std.json : JSONOptions;
    import agentbus.deps : OptionalDep, adviseInstall, adviceToJson, detectDepEnvironment,
        knownOptionalDepIds, lookupOptionalDep, runDepInstall;

    OptionalDep dep;
    if (!lookupOptionalDep(args.depName, dep))
    {
        stderr.writeln("Unknown optional dependency '" ~ args.depName ~ "'. Known: " ~ knownOptionalDepIds().join(", "));
        return 1;
    }
    auto env = detectDepEnvironment(dep, args.offlineBundle);
    auto adv = adviseInstall(dep, env, args.offline);

    switch (args.subcommand)
    {
    case "check":
        if (args.jsonOut)
        {
            writeln(adviceToJson(adv, env).toPrettyString(JSONOptions.doNotEscapeSlashes));
            return 0;
        }
        writeln("dep=" ~ adv.depId);
        writeln("status=" ~ adv.status);
        writeln("env=" ~ adv.envSummary);
        writeln("installed=" ~ (env.gbotInstalled ? "true" : "false"));
        if (env.gbotVersion.length)
            writeln("version=" ~ env.gbotVersion);
        if (adv.packageManager.length)
            writeln("package_manager=" ~ adv.packageManager);
        if (adv.prereqCommand.length)
            writeln("prereq=" ~ adv.prereqCommand);
        writeln("install_cmd=" ~ adv.installCommand);
        writeln("repo=" ~ adv.repoUrl);
        if (adv.offlineBundlePath.length)
            writeln("offline_bundle=" ~ adv.offlineBundlePath);
        if (adv.note.length)
            writeln("note=" ~ adv.note);
        return 0;

    case "install-cmd":
        if (args.jsonOut)
        {
            writeln(adviceToJson(adv, env).toPrettyString(JSONOptions.doNotEscapeSlashes));
            return 0;
        }
        writeln(adv.installCommand.length ? adv.installCommand : adv.repoUrl);
        return 0;

    case "install":
        string outTxt, errTxt;
        auto rc = runDepInstall(dep, env, args.offline, args.dryRun, args.force, outTxt, errTxt);
        if (outTxt.length)
            writeln(outTxt);
        if (errTxt.length)
            stderr.writeln(errTxt);
        return rc;

    default:
        stderr.writeln("deps needs check, install-cmd, or install.");
        return 1;
    }
}

/// Manages registered communication mediums/channels and static norm profiles.
private int channelsCommand(Args args)
{
    import std.json : JSONOptions, JSONValue;
    import std.string : toLower;
    import agentbus.channels : ChannelProfile, channelProfileToJson, findChannelProfile,
        findRegisteredChannel, formatChannelBrief, loadChannelCatalog, loadRegisteredChannels,
        RegisteredChannel, registeredChannelToJson, removeRegisteredChannel, saveRegisteredChannels,
        sendToChannel, testChannel, upsertRegisteredChannel;

    auto cat = loadChannelCatalog();
    auto list = loadRegisteredChannels(args.channelsFile);

    switch (args.subcommand)
    {
    case "list":
        if (args.jsonOut)
        {
            JSONValue root = JSONValue.emptyObject;
            root["source"] = args.channelsFile.length ? args.channelsFile : "default";
            JSONValue[] arr;
            foreach (c; list)
                arr ~= registeredChannelToJson(c);
            root["channels"] = JSONValue(arr);
            writeln(root.toPrettyString(JSONOptions.doNotEscapeSlashes));
            return 0;
        }
        foreach (c; list)
            writeln(c.id ~ "  [" ~ (c.enabled ? "enabled" : "disabled") ~ "]  " ~ c.name
                ~ "  (" ~ c.transport ~ ", profile=" ~ c.profileId ~ ")");
        return 0;

    case "profiles":
        if (args.channel.length)
        {
            ChannelProfile p;
            if (!findChannelProfile(cat, args.channel, p))
            {
                stderr.writeln("Unknown channel profile '" ~ args.channel ~ "'.");
                return 1;
            }
            if (args.jsonOut)
                writeln(channelProfileToJson(p).toPrettyString(JSONOptions.doNotEscapeSlashes));
            else
                writeln(formatChannelBrief(p, args.withSchema));
            return 0;
        }
        if (args.jsonOut)
        {
            JSONValue root = JSONValue.emptyObject;
            root["source"] = cat.source;
            JSONValue[] arr;
            foreach (p; cat.profiles)
                arr ~= channelProfileToJson(p);
            root["profiles"] = JSONValue(arr);
            writeln(root.toPrettyString(JSONOptions.doNotEscapeSlashes));
            return 0;
        }
        writeln("source=" ~ cat.source);
        foreach (p; cat.profiles)
            writeln(p.id ~ "  (" ~ p.medium ~ ", " ~ p.urgency ~ ", target=" ~ to!string(p.maxTargetChars) ~ " chars)  " ~ p.displayName);
        return 0;

    case "brief":
        if (!args.channel.length)
        {
            stderr.writeln("channels brief needs --channel ID.");
            return 1;
        }
        ChannelProfile p;
        if (!findChannelProfile(cat, args.channel, p))
        {
            RegisteredChannel reg;
            if (!findRegisteredChannel(list, args.channel, reg) || !findChannelProfile(cat, reg.profileId, p))
            {
                stderr.writeln("Unknown channel or profile '" ~ args.channel ~ "'.");
                return 1;
            }
        }
        writeln(formatChannelBrief(p, args.withSchema));
        return 0;

    case "register":
        if (!args.channel.length)
        {
            stderr.writeln("channels register needs --id ID.");
            return 1;
        }
        RegisteredChannel next;
        next.id = args.channel;
        next.name = args.channelName.length ? args.channelName : args.channel;
        next.profileId = args.channelProfile.length ? args.channelProfile : args.channel;
        next.transport = args.channelTransport.length ? args.channelTransport : "cli";
        next.command = args.channelCommand;
        next.endpoint = args.channelEndpoint;
        next.notes = args.channelNotes;
        next.enabled = args.channelEnabled.length ? (args.channelEnabled.toLower != "false" && args.channelEnabled != "0") : true;
        upsertRegisteredChannel(list, next);
        saveRegisteredChannels(list, args.channelsFile);
        writeln("registered=" ~ next.id);
        return 0;

    case "unregister":
        if (!args.channel.length)
        {
            stderr.writeln("channels unregister needs --id ID.");
            return 1;
        }
        if (!removeRegisteredChannel(list, args.channel))
        {
            stderr.writeln("Channel '" ~ args.channel ~ "' not found.");
            return 1;
        }
        saveRegisteredChannels(list, args.channelsFile);
        writeln("unregistered=" ~ args.channel);
        return 0;

    case "enable":
    case "disable":
        if (!args.channel.length)
        {
            stderr.writeln("channels " ~ args.subcommand ~ " needs --id ID.");
            return 1;
        }
        RegisteredChannel ch;
        if (!findRegisteredChannel(list, args.channel, ch))
        {
            stderr.writeln("Channel '" ~ args.channel ~ "' not found.");
            return 1;
        }
        ch.enabled = (args.subcommand == "enable");
        upsertRegisteredChannel(list, ch);
        saveRegisteredChannels(list, args.channelsFile);
        writeln(args.subcommand ~ "d=" ~ ch.id);
        return 0;

    case "test":
        if (!args.channel.length)
        {
            stderr.writeln("channels test needs --id ID.");
            return 1;
        }
        RegisteredChannel ch;
        if (!findRegisteredChannel(list, args.channel, ch))
        {
            stderr.writeln("Channel '" ~ args.channel ~ "' not found.");
            return 1;
        }
        auto res = testChannel(ch);
        if (args.jsonOut)
        {
            JSONValue j = JSONValue.emptyObject;
            j["ok"] = res.ok;
            j["channelId"] = res.channelId;
            j["transport"] = res.transport;
            j["resolvedPath"] = res.resolvedPath;
            j["detail"] = res.detail;
            writeln(j.toPrettyString(JSONOptions.doNotEscapeSlashes));
        }
        else
        {
            writeln("ok=" ~ (res.ok ? "true" : "false"));
            writeln("detail=" ~ res.detail);
        }
        return res.ok ? 0 : 1;

    case "send":
        if (!args.channel.length)
        {
            stderr.writeln("channels send needs --channel ID.");
            return 1;
        }
        RegisteredChannel ch;
        if (!findRegisteredChannel(list, args.channel, ch))
        {
            stderr.writeln("Channel '" ~ args.channel ~ "' not registered.");
            return 1;
        }
        auto text = args.bodyText.length ? args.bodyText : args.text;
        auto res = sendToChannel(ch, args.app, args.chatId, args.topicId, args.subject,
            text, args.urgency, args.layersFile, args.dryRun);
        if (args.jsonOut)
        {
            JSONValue j = JSONValue.emptyObject;
            j["ok"] = res.ok;
            j["dryRun"] = res.dryRun;
            j["channelId"] = res.channelId;
            j["transport"] = res.transport;
            j["detail"] = res.detail;
            writeln(j.toPrettyString(JSONOptions.doNotEscapeSlashes));
        }
        else
        {
            writeln("ok=" ~ (res.ok ? "true" : "false"));
            writeln("detail=" ~ res.detail);
        }
        return res.ok ? 0 : 1;

    default:
        stderr.writeln("channels needs list, profiles, brief, register, unregister, enable, disable, test, or send.");
        return 1;
    }
}

/// Lists harness profile directories, versions, and priority doors as JSON or text.
private int harnessesCommand(Args args)
{
    import std.json : JSONOptions, JSONType;
    import agentbus.channels : listHarnessesJson;

    auto root = listHarnessesJson(args.profiles);
    if (args.jsonOut)
    {
        writeln(root.toPrettyString(JSONOptions.doNotEscapeSlashes));
        return 0;
    }
    if ("harnesses" in root && root["harnesses"].type == JSONType.array)
    {
        foreach (h; root["harnesses"].array)
        {
            string[] opNames;
            if ("operations" in h && h["operations"].type == JSONType.array)
                foreach (o; h["operations"].array)
                    opNames ~= o["operation"].str;
            writeln(h["app"].str ~ "  v" ~ h["latestVersion"].str ~ "  ops=" ~ opNames.join(", "));
        }
    }
    return 0;
}

/// Starts the profile's ACP agent, sends initialize, and reports what it
/// offers. With --try-session it also opens an empty session, which shows
/// whether the login is good. It never sends a prompt.
private int acpProbe(Args args)
{
    import core.time : seconds;
    import std.json : JSONType;
    import std.path : absolutePath, buildNormalizedPath;
    import agentbus.acp : AcpClient, AcpError, AcpTimeout, ProcessTransport;

    Profile profile;
    try
    {
        bool inherited;
        profile = resolveProfile(loadApp(args.profiles, args.app), args.versionText, inherited);
        writeln("profile=" ~ profile.versionText);
        writeln("inherited=" ~ (inherited ? "true" : "false"));
    }
    catch (VersionError exc)
    {
        stderr.writeln(exc.msg);
        return 1;
    }
    if (profile.acpLaunch.length == 0)
    {
        stderr.writeln("Profile " ~ profile.versionText ~ " has no acp_launch command.");
        return 1;
    }
    writeln("acp=" ~ profile.acpLaunch.join(" "));
    auto cwd = buildNormalizedPath(absolutePath(args.cwd.length ? args.cwd : "."));
    ProcessTransport transport;
    try
        transport = new ProcessTransport(profile.acpLaunch, cwd);
    catch (Exception exc)
    {
        stderr.writeln("Could not start " ~ profile.acpLaunch.join(" ") ~ ": " ~ exc.msg);
        return 1;
    }
    scope (exit)
        transport.close();
    auto client = new AcpClient(transport, "reject", catalogVersion);
    try
    {
        auto init = client.initialize(60.seconds);
        if ("protocolVersion" in init)
            writeln("protocol_version=" ~ init["protocolVersion"].toString());
        if ("agentInfo" in init && init["agentInfo"].type == JSONType.object)
            writeln("agent=" ~ init["agentInfo"].toString());
        writeln("load_session=" ~ (client.canLoadSession() ? "true" : "false"));
        if ("agentCapabilities" in init)
            writeln("capabilities=" ~ init["agentCapabilities"].toString());
        writeln("auth_methods=" ~ client.authMethodIds().join(","));
        if (!args.trySession)
            return 0;
        try
        {
            auto id = client.newSession(cwd, 60.seconds);
            writeln("session_new=ok");
            writeln("session=" ~ id);
        }
        catch (AcpError exc)
        {
            writeln("session_new=error " ~ to!string(exc.code));
            stderr.writeln(exc.msg);
            return 3;
        }
        return 0;
    }
    catch (AcpError exc)
    {
        stderr.writeln(exc.msg);
        return 1;
    }
    catch (AcpTimeout exc)
    {
        stderr.writeln(exc.msg ~ " " ~ transport.diagnostics());
        return 1;
    }
}

private void printDoor(Args args, Door door)
{
    writeln("door=" ~ door.kind);
    writeln("layer=" ~ door.layer);
    writeln("profile=" ~ door.profileVersion);
    writeln("inherited=" ~ (door.inherited ? "true" : "false"));
    writeln("detail=" ~ door.detail);
    if (door.ipcEndpoint.length && door.kind == "ipc")
        writeln("ipc_endpoint=" ~ door.ipcEndpoint);
    if (door.availableDoors.length > 1)
        writeln("doors=" ~ door.availableDoors.join(","));
    if (door.launch.length)
        writeln("launch=" ~ door.launch.join(" "));
    if (door.warning.length)
        writeln(door.warning);
    if (door.inherited)
        writeln(repairChecklist(args.app, args.versionText, door.profileVersion, args.operation));
}

bool parseArgs(string[] argv, ref Args args, out string error)
{
    if (argv.length < 2)
    {
        error = usage;
        return false;
    }
    size_t index = 1;
    while (index < argv.length && argv[index].startsWith("--"))
    {
        if (!takeFlag(argv, index, args, error))
            return false;
    }
    if (index >= argv.length)
    {
        error = "Missing command.";
        return false;
    }
    args.command = argv[index];
    index++;
    if ((args.command == "quota-resume" || args.command == "grok-bot-bridge"
        || args.command == "antigravity-bridge" || args.command == "bridges"
        || args.command == "deps" || args.command == "channels")
        && index < argv.length && !argv[index].startsWith("--"))
    {
        args.subcommand = argv[index];
        index++;
        if (args.command == "deps" && index < argv.length && !argv[index].startsWith("--"))
        {
            args.depName = argv[index];
            index++;
        }
    }
    while (index < argv.length)
    {
        if (!takeFlag(argv, index, args, error))
            return false;
    }
    switch (args.command)
    {
    case "version":
    case "help":
        return true;
    case "repair-needed":
        return require(args.app, "--app", error) && require(args.versionText, "--version", error)
            && require(args.profileVersion, "--profile-version", error)
            && require(args.operation, "--operation", error);
    case "resolve":
    case "submit":
        return require(args.app, "--app", error) && require(args.versionText, "--version", error)
            && require(args.operation, "--operation", error);
    case "acp-probe":
        return require(args.app, "--app", error) && require(args.versionText, "--version", error);
    case "antigravity-probe":
        return true;
    case "bridges":
        if (args.subcommand != "status" && args.subcommand != "setup")
        {
            error = "bridges needs status or setup.";
            return false;
        }
        return true;
    case "antigravity-bridge":
        if (args.subcommand != "serve" && args.subcommand != "status"
            && args.subcommand != "stop" && args.subcommand != "install-sidecar"
            && args.subcommand != "queue" && args.subcommand != "drain")
        {
            error = "antigravity-bridge needs serve, status, stop, install-sidecar, queue, or drain.";
            return false;
        }
        return true;
    case "grok-bot-probe":
        return true;
    case "grok-bot-bridge":
        if (args.subcommand != "serve" && args.subcommand != "status" && args.subcommand != "stop")
        {
            error = "grok-bot-bridge needs serve, status, or stop.";
            return false;
        }
        return true;
    case "deps":
        if (args.subcommand != "check" && args.subcommand != "install-cmd" && args.subcommand != "install")
        {
            error = "deps needs check, install-cmd, or install.";
            return false;
        }
        return true;
    case "channels":
        if (args.subcommand != "list" && args.subcommand != "profiles" && args.subcommand != "brief"
            && args.subcommand != "register" && args.subcommand != "unregister"
            && args.subcommand != "enable" && args.subcommand != "disable"
            && args.subcommand != "test" && args.subcommand != "send")
        {
            error = "channels needs list, profiles, brief, register, unregister, enable, disable, test, or send.";
            return false;
        }
        return true;
    case "harnesses":
        return true;
    case "style-brief":
        return require(args.model, "--model", error);
    case "deliver-email":
        if (!args.emailFile.length && !args.emailStdin)
        {
            error = "deliver-email needs --email-file or --email-stdin.";
            return false;
        }
        return true;
    case "quota-resume":
        if (args.subcommand != "list" && args.subcommand != "check" && args.subcommand != "run")
        {
            error = "quota-resume needs list, check, or run.";
            return false;
        }
        return true;
    default:
        error = "Unknown command " ~ args.command;
        return false;
    }
}

private bool takeFlag(string[] argv, ref size_t index, ref Args args, out string error)
{
    auto flag = argv[index];
    switch (flag)
    {
    case "--worst-case":
        args.worstCase = true;
        index++;
        return true;
    case "--i-understand":
        args.iUnderstand = true;
        index++;
        return true;
    case "--run":
        args.runCliDoor = true;
        index++;
        return true;
    case "--dry-run":
        args.dryRun = true;
        index++;
        return true;
    case "--try-session":
        args.trySession = true;
        index++;
        return true;
    case "--no-probe":
        args.noProbe = true;
        index++;
        return true;
    case "--email-stdin":
        args.emailStdin = true;
        index++;
        return true;
    case "--no-fallback":
        args.noFallback = true;
        index++;
        return true;
    case "--wait-reply":
        args.waitReply = true;
        index++;
        return true;
    case "--live":
        args.live = true;
        index++;
        return true;
    case "--offline":
        args.offline = true;
        index++;
        return true;
    case "--force":
        args.force = true;
        index++;
        return true;
    case "--json":
        args.jsonOut = true;
        index++;
        return true;
    case "--with-schema":
        args.withSchema = true;
        index++;
        return true;
    default:
        break;
    }
    if (index + 1 >= argv.length)
    {
        error = "Missing value for " ~ flag;
        return false;
    }
    auto value = argv[index + 1];
    switch (flag)
    {
    case "--profiles":
        args.profiles = value;
        break;
    case "--app":
        args.app = value;
        break;
    case "--version":
        args.versionText = value;
        break;
    case "--operation":
        args.operation = value;
        break;
    case "--chat-id":
        args.chatId = value;
        break;
    case "--text":
        args.text = value;
        break;
    case "--db":
        args.db = value;
        break;
    case "--profile-version":
        args.profileVersion = value;
        break;
    case "--cwd":
    case "--workspace":
        args.cwd = value;
        break;
    case "--permission":
        if (value != "reject" && value != "allow-once" && value != "allow-always")
        {
            error = "--permission is reject, allow-once, or allow-always.";
            return false;
        }
        args.permission = value;
        break;
    case "--auth-method":
        args.authMethod = value;
        break;
    case "--model":
        args.model = value;
        break;
    case "--style":
        args.style = value;
        break;
    case "--timeout":
        try
            args.timeoutSeconds = to!long(value);
        catch (Exception)
        {
            error = "--timeout takes seconds.";
            return false;
        }
        if (args.timeoutSeconds <= 0)
        {
            error = "--timeout takes seconds.";
            return false;
        }
        break;
    case "--registry":
        args.registry = value;
        break;
    case "--state":
        args.statePath = value;
        break;
    case "--entry":
        args.entry = value;
        break;
    case "--now":
        args.now = value;
        break;
    case "--log":
        args.logPath = value;
        break;
    case "--email-file":
        args.emailFile = value;
        break;
    case "--prompt-file":
        args.promptFile = value;
        break;
    case "--door":
        if (value != "auto" && value != "mcp" && value != "ipc" && value != "acp"
            && value != "gateway" && value != "cli" && value != "hack" && value != "worst_case")
        {
            error = "--door must be auto, mcp, ipc, acp, gateway, cli, hack, or worst_case.";
            return false;
        }
        args.door = value;
        break;
    case "--ipc-path":
        args.ipcPath = value;
        break;
    case "--after":
        args.afterEntryId = value;
        break;
    case "--offline-bundle":
        args.offlineBundle = value;
        break;
    case "--channel":
    case "--id":
        args.channel = value;
        break;
    case "--channels-file":
        args.channelsFile = value;
        break;
    case "--name":
        args.channelName = value;
        break;
    case "--profile":
        args.channelProfile = value;
        break;
    case "--transport":
        args.channelTransport = value;
        break;
    case "--command":
        args.channelCommand = value;
        break;
    case "--endpoint":
        args.channelEndpoint = value;
        break;
    case "--notes":
        args.channelNotes = value;
        break;
    case "--enabled":
        args.channelEnabled = value;
        break;
    case "--harness":
        args.app = value;
        break;
    case "--conversation":
        args.chatId = value;
        break;
    case "--topic":
        args.topicId = value;
        break;
    case "--subject":
        args.subject = value;
        break;
    case "--body":
        args.bodyText = value;
        break;
    case "--urgency":
        args.urgency = value;
        break;
    case "--layers-file":
        args.layersFile = value;
        break;
    case "--title":
        args.title = value;
        break;
    case "--sidecar-id":
        args.sidecarId = value;
        break;
    case "--out-dir":
        args.outDir = value;
        break;
    case "--binary":
        args.binaryPath = value;
        break;
    case "--limit":
        try
            args.limit = to!int(value);
        catch (Exception)
        {
            error = "--limit takes a positive integer.";
            return false;
        }
        if (args.limit <= 0)
        {
            error = "--limit takes a positive integer.";
            return false;
        }
        break;
    case "--idle-timeout":
        try
            args.idleTimeoutSeconds = to!long(value);
        catch (Exception)
        {
            error = "--idle-timeout takes seconds.";
            return false;
        }
        if (args.idleTimeoutSeconds < 0)
        {
            error = "--idle-timeout takes non-negative seconds.";
            return false;
        }
        break;
    default:
        error = "Unknown argument " ~ flag;
        return false;
    }
    index += 2;
    return true;
}

private bool require(string value, string flag, out string error)
{
    if (value.length)
        return true;
    error = "Missing " ~ flag ~ ".";
    return false;
}

unittest
{
    assert(repairChecklist("cursor", "9.0.0", "3.29.15", "prompt-existing-desktop-chat")
        .indexOf("Fork this catalog") >= 0);
}

unittest
{
    Args args;
    string error;
    assert(parseArgs(["agent-bus", "--profiles", "p", "quota-resume", "run", "--dry-run", "--entry", "x"], args, error),
        error);
    assert(args.subcommand == "run" && args.dryRun && args.entry == "x" && args.profiles == "p");

    Args submitArgs;
    assert(parseArgs(["agent-bus", "submit", "--app", "cursor", "--version", "3.33.23", "--operation",
        "create-chat"], submitArgs, error), error);
    Args bad;
    assert(!parseArgs(["agent-bus", "submit", "--app", "cursor", "--version", "1.0.0", "--operation", "x",
        "--permission", "yes"], bad, error));
    Args noSub;
    assert(!parseArgs(["agent-bus", "quota-resume"], noSub, error));
}

unittest
{
    import std.algorithm : canFind;

    Args args;
    string error;
    assert(parseArgs(["agent-bus", "submit", "--app", "cursor", "--version", "3.33.23", "--operation",
        "acp-session-new", "--model", "gemini-4-neon-high", "--text", "write it"], args, error), error);
    auto request = requestFrom(args);
    assert(request.model == "gemini-4-neon-high");
    assert(request.text.canFind("Profile: gemini-4-neon"));
    assert(request.text.canFind("Task:\nwrite it"));

    args.style = "none";
    assert(requestFrom(args).text == "write it");

    Args plain;
    assert(parseArgs(["agent-bus", "submit", "--app", "cursor", "--version", "3.33.23", "--operation",
        "acp-session-new", "--text", "as is"], plain, error), error);
    assert(requestFrom(plain).text == "as is");

    Args brief;
    assert(parseArgs(["agent-bus", "style-brief", "--model", "grok-4.7-high"], brief, error), error);
    Args noModel;
    assert(!parseArgs(["agent-bus", "style-brief"], noModel, error));

    Args mailArgs;
    assert(parseArgs(["agent-bus", "deliver-email", "--email-file", "msg.eml", "--dry-run"], mailArgs, error), error);
    assert(mailArgs.emailFile == "msg.eml" && mailArgs.dryRun);
    Args mailStdin;
    assert(parseArgs(["agent-bus", "submit", "--app", "cursor", "--version", "3.33.23", "--operation",
        "acp-session-new", "--email-stdin"], mailStdin, error), error);
    assert(mailStdin.emailStdin);
    Args badMail;
    assert(!parseArgs(["agent-bus", "deliver-email", "--dry-run"], badMail, error));

    Args gbBridge;
    assert(parseArgs(["agent-bus", "grok-bot-bridge", "serve", "--idle-timeout", "60"], gbBridge, error), error);
    assert(gbBridge.subcommand == "serve" && gbBridge.idleTimeoutSeconds == 60);
    Args gbProbe;
    assert(parseArgs(["agent-bus", "grok-bot-probe", "--live", "--door", "gateway", "--no-fallback"], gbProbe, error), error);
    assert(gbProbe.live && gbProbe.door == "gateway" && gbProbe.noFallback);
    Args badDoor;
    assert(!parseArgs(["agent-bus", "grok-bot-probe", "--door", "invalid"], badDoor, error));

    Args depsCmd;
    assert(parseArgs(["agent-bus", "deps", "install-cmd", "grok-bot-cli", "--offline", "--json"], depsCmd, error), error);
    assert(depsCmd.subcommand == "install-cmd" && depsCmd.depName == "grok-bot-cli" && depsCmd.offline && depsCmd.jsonOut);
    Args depsBad;
    assert(!parseArgs(["agent-bus", "deps", "bogus"], depsBad, error));

    Args chList;
    assert(parseArgs(["agent-bus", "channels", "list", "--json"], chList, error), error);
    assert(chList.subcommand == "list" && chList.jsonOut);
    Args chBrief;
    assert(parseArgs(["agent-bus", "channels", "brief", "--channel", "gent-mail", "--with-schema"], chBrief, error), error);
    assert(chBrief.subcommand == "brief" && chBrief.channel == "gent-mail" && chBrief.withSchema);
    Args chSend;
    assert(parseArgs(["agent-bus", "channels", "send", "--channel", "urgent-messages", "--subject", "CI failed", "--dry-run"], chSend, error), error);
    assert(chSend.subcommand == "send" && chSend.channel == "urgent-messages" && chSend.dryRun);
    Args hList;
    assert(parseArgs(["agent-bus", "harnesses", "--json"], hList, error), error);

    Args agBridge;
    assert(parseArgs(["agent-bus", "antigravity-bridge", "install-sidecar", "--sidecar-id", "my-bridge", "--dry-run"], agBridge, error), error);
    assert(agBridge.subcommand == "install-sidecar" && agBridge.sidecarId == "my-bridge" && agBridge.dryRun);
    Args agQueue;
    assert(parseArgs(["agent-bus", "antigravity-bridge", "queue"], agQueue, error), error);
    assert(agQueue.subcommand == "queue");
    Args agDrain;
    assert(parseArgs(["agent-bus", "antigravity-bridge", "drain"], agDrain, error), error);
    assert(agDrain.subcommand == "drain");
    Args agBad;
    assert(!parseArgs(["agent-bus", "antigravity-bridge", "bogus"], agBad, error));
    Args agProbe;
    assert(parseArgs(["agent-bus", "antigravity-probe", "--ipc-path", `\\.\pipe\custom`], agProbe, error), error);
    assert(agProbe.command == "antigravity-probe" && agProbe.ipcPath == `\\.\pipe\custom`);
    Args brStatus;
    assert(parseArgs(["agent-bus", "bridges", "status", "--json"], brStatus, error), error);
    assert(brStatus.command == "bridges" && brStatus.subcommand == "status" && brStatus.jsonOut);
    Args brSetup;
    assert(parseArgs(["agent-bus", "bridges", "setup", "--dry-run"], brSetup, error), error);
    assert(brSetup.command == "bridges" && brSetup.subcommand == "setup" && brSetup.dryRun);
    Args brBad;
    assert(!parseArgs(["agent-bus", "bridges", "bogus"], brBad, error));
    Args agSub;
    assert(parseArgs(["agent-bus", "submit", "--app", "antigravity", "--version", "2.43.1",
        "--operation", "new-conversation", "--title", "Build Check", "--text", "hi"], agSub, error), error);
    assert(requestFrom(agSub).title == "Build Check");
}
