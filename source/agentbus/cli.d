module agentbus.cli;

import std.string : indexOf, join, replace, startsWith, strip;

enum catalogVersion = import("VERSION").strip;

import std.conv : to;
import std.file : readText;
import std.stdio : stdin, stderr, writeln;

import agentbus.catalog : loadApp;
import agentbus.doors : Door, DoorError, repairChecklist, selectDoor;
import agentbus.email : defaultOperationForApp, EmailEnvelope, formatEmailDisclosurePrompt, parseEmailEnvelope;
import agentbus.execute : DoorRequest, DoorResult, Outcome, fillArgv, runAcp, runCli;
import agentbus.state : ComposerNotFound, LiveDatabaseRefused, writeUserBubble;
import agentbus.versioning : parseVersion, Profile, VersionError, resolveProfile;

enum usage = "Usage: agent-bus [--profiles DIR] COMMAND [flags]

Commands:
  version
  resolve        --app A --version V --operation OP
  repair-needed  --app A --version V --profile-version P --operation OP
  submit         --app A --version V --operation OP [--chat-id ID] [--text T]
                 [--email-file FILE | --email-stdin]
                 [--cwd DIR] [--timeout SECONDS] [--permission reject|allow-once|allow-always]
                 [--auth-method ID] [--model SLUG] [--style MODE|none] [--run] [--dry-run]
  deliver-email  (--email-file FILE | --email-stdin) [--app A] [--version V] [--operation OP]
                 [--chat-id ID] [--cwd DIR] [--model SLUG] [--style MODE|none] [--run] [--dry-run]
  style-brief    --model SLUG [--style MODE]
  acp-probe      --app A --version V [--cwd DIR] [--try-session]
  quota-resume   list|check|run [--registry FILE] [--state FILE] [--entry ID] [--dry-run] [--now ISO]
                 [--no-probe] [--log FILE]

An acp door runs the ACP session itself. A cli door prints its command
unless --run is set. --dry-run prints what would run and sends nothing.
--email-file / --email-stdin accepts an RFC-5322 or JSON email envelope and
prepends an explicit email-format disclosure block before the body.
--model sets the harness model (ACP session/set_model, or the profile's
model_args on a cli door) and puts the per-model prose brief from the
agent-rules catalog ahead of --text. --style picks another prose mode;
--style none sends the text as given.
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
    bool emailStdin;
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
    case "quota-resume":
        import agentbus.quotarun : quotaResume;
        return quotaResume(args);
    case "deliver-email":
        return deliverEmail(args);
    default:
        break;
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
    Door door;
    if (!resolveDoor(args.profiles, args.app, args.versionText, args.operation, door, error))
    {
        stderr.writeln(error);
        return 1;
    }
    if (args.command == "resolve")
    {
        printDoor(args, door);
        return 0;
    }
    if (args.command != "submit")
    {
        stderr.writeln("Unknown command " ~ args.command);
        return 1;
    }
    return submit(args, door);
}

/// Resolves the door for one operation. Shared with quota-resume.
bool resolveDoor(string profilesDir, string app, string versionText, string operation, out Door door,
    out string error)
{
    try
    {
        bool inherited;
        auto profiles = loadApp(profilesDir, app);
        auto profile = resolveProfile(profiles, versionText, inherited);
        door = selectDoor(profile, operation, inherited);
        return true;
    }
    catch (VersionError exc)
        error = exc.msg;
    catch (DoorError exc)
        error = exc.msg;
    return false;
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
    if (args.text.length && args.style != "none" && (args.model.length || args.style.length))
    {
        import agentbus.style : composePrompt, loadCatalog, resolveStyle;

        auto choice = resolveStyle(loadCatalog(), args.model, args.style);
        request.text = composePrompt(choice.brief, args.text);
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
    Door door;
    if (!resolveDoor(args.profiles, args.app, args.versionText, args.operation, door, error))
    {
        stderr.writeln(error);
        return 1;
    }
    applyEmailDisclosure(args, env);
    return submit(args, door);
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
    if (args.command == "quota-resume" && index < argv.length && !argv[index].startsWith("--"))
    {
        args.subcommand = argv[index];
        index++;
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
}
