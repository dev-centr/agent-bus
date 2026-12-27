module agentbus.doors;

import std.string : format, indexOf;

import agentbus.versioning : Profile;

enum worstCaseWarning =
    "Warning. Writing straight into Cursor's state database to fake a prompt "
    ~ "submit can corrupt the chat store, deliver the prompt to the wrong "
    ~ "composer, or break on the next app update.";

class DoorError : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__)
    {
        super(message, file, line);
    }
}

struct Door
{
    string kind;
    string layer;
    string detail;
    bool inherited;
    string profileVersion;
    string warning;
    /// Logical IPC endpoint name from the profile's `ipc_endpoint`.
    string ipcEndpoint;
    /// Ordered list of all configured door kinds for this operation.
    string[] availableDoors;
    /// The command line for a `cli` door, one argument per item, before placeholders are filled.
    string[] argv;
    /// The command that starts the ACP agent for an `acp` door.
    string[] launch;
    /// The ACP auth method that reuses an existing harness login, if the profile names one.
    string authMethod;
    /// Arguments that set the model on a `cli` door, with `{model}`. From the profile's `model_args`.
    string[] modelArgs;
}

immutable string[] defaultDoorOrder = ["mcp", "ipc", "acp", "gateway", "cli", "hack", "worst_case"];

/// Selects all configured doors for `operation` in priority order (or only
/// `requestedDoor` when it is not empty / "auto").
Door[] selectDoors(Profile profile, string operation, bool inherited, string requestedDoor = "auto")
{
    import std.algorithm : canFind;
    import std.string : join;

    bool known;
    foreach (name; profile.operations)
        if (name == operation)
            known = true;
    if (!known)
        throw new DoorError("Profile " ~ profile.versionText ~ " has no operation '" ~ operation ~ "'.");

    Door buildKind(string kind)
    {
        Door door;
        door.kind = kind;
        door.inherited = inherited;
        door.profileVersion = profile.versionText;
        door.ipcEndpoint = profile.ipcEndpoint;
        switch (kind)
        {
        case "mcp":
            if (auto mcp = operation in profile.mcp)
            {
                door.layer = "mcp";
                door.detail = *mcp;
                return door;
            }
            break;
        case "ipc":
            if (auto ipc = operation in profile.ipc)
            {
                door.layer = "harness-commander";
                door.detail = *ipc;
                return door;
            }
            break;
        case "acp":
            if (auto acp = operation in profile.acp)
            {
                if (profile.acpLaunch.length == 0)
                    throw new DoorError("Profile " ~ profile.versionText ~ " names an ACP door for '"
                        ~ operation ~ "' but has no acp_launch command.");
                door.layer = "harness-commander";
                door.detail = *acp;
                door.launch = profile.acpLaunch.dup;
                door.authMethod = profile.acpAuthMethod;
                return door;
            }
            break;
        case "gateway":
            if (auto gw = operation in profile.gateway)
            {
                door.layer = "harness-commander";
                door.detail = *gw;
                return door;
            }
            break;
        case "cli":
            if (auto cli = operation in profile.cli)
            {
                door.layer = "harness-commander";
                door.detail = (*cli).join(" ");
                door.argv = (*cli).dup;
                door.modelArgs = profile.modelArgs.dup;
                return door;
            }
            break;
        case "hack":
            if (auto hack = operation in profile.hack)
            {
                door.layer = "harness-commander";
                door.detail = *hack;
                return door;
            }
            break;
        case "worst_case":
            if (auto worst = operation in profile.worstCase)
            {
                door.layer = "harness-commander";
                door.detail = *worst;
                door.warning = worstCaseWarning;
                return door;
            }
            break;
        default:
            break;
        }
        return Door.init;
    }

    string[] orderedKinds;
    if (auto pri = operation in profile.priority)
        foreach (k; *pri)
            if (!orderedKinds.canFind(k))
                orderedKinds ~= k;
    foreach (k; defaultDoorOrder)
        if (!orderedKinds.canFind(k))
            orderedKinds ~= k;

    Door[] found;
    string[] avail;
    foreach (k; orderedKinds)
    {
        auto candidate = buildKind(k);
        if (candidate.kind.length)
        {
            found ~= candidate;
            avail ~= candidate.kind;
        }
    }
    if (found.length == 0)
        throw new DoorError("Operation '" ~ operation ~ "' has no door in profile " ~ profile.versionText ~ ".");

    foreach (ref d; found)
        d.availableDoors = avail.dup;

    if (requestedDoor.length && requestedDoor != "auto")
    {
        foreach (d; found)
            if (d.kind == requestedDoor)
                return [d];
        throw new DoorError("Operation '" ~ operation ~ "' has no '" ~ requestedDoor
            ~ "' door in profile " ~ profile.versionText ~ ". Available: " ~ avail.join(", ") ~ ".");
    }
    return found;
}

Door selectDoor(Profile profile, string operation, bool inherited, string requestedDoor = "auto")
{
    return selectDoors(profile, operation, inherited, requestedDoor)[0];
}

string repairChecklist(string app, string failedVersion, string profileVersion, string operation)
{
    return format!"The inherited hack needs a fix.
Fork this catalog, not the %s harness.
Add or patch profiles/%s/ for version %s.
It was tried with the profile from %s for operation %s.
Open a pull request upstream that names the app, the version that failed,
the older profile, and the change that made the hack work."(app, app, failedVersion, profileVersion, operation);
}

unittest
{
    import agentbus.versioning : Profile;

    Profile profile;
    profile.versionText = "3.29.15";
    profile.operations = ["prompt-existing-desktop-chat", "resume-cli-session"];
    profile.worstCase["prompt-existing-desktop-chat"] = "state-db";
    profile.cli["resume-cli-session"] = ["agent", "--resume", "{chatId}"];

    auto worst = selectDoor(profile, "prompt-existing-desktop-chat", false);
    assert(worst.kind == "worst_case");
    assert(worst.layer == "harness-commander");
    assert(worst.detail == "state-db");
    assert(worst.warning.indexOf("corrupt the chat store") >= 0);

    auto cli = selectDoor(profile, "resume-cli-session", false);
    assert(cli.kind == "cli");
    assert(cli.detail == "agent --resume {chatId}");
    assert(cli.argv == ["agent", "--resume", "{chatId}"]);

    // An ACP door sits after the harness MCP and before the CLI wrapper.
    profile.operations ~= "acp-session-prompt";
    profile.acp["acp-session-prompt"] = "session/prompt";
    profile.cli["acp-session-prompt"] = ["agent", "-p", "{text}"];
    bool threw;
    try
        selectDoor(profile, "acp-session-prompt", false);
    catch (DoorError)
        threw = true;
    assert(threw, "an ACP door without acp_launch is a broken profile");
    profile.acpLaunch = ["cursor-agent", "acp"];
    auto acp = selectDoor(profile, "acp-session-prompt", true);
    assert(acp.kind == "acp" && acp.layer == "harness-commander");
    assert(acp.detail == "session/prompt");
    assert(acp.launch == ["cursor-agent", "acp"]);
    assert(acp.inherited);

    // Multi-door priority ordering and explicit door override.
    Profile gbot;
    gbot.versionText = "1.15.1";
    gbot.ipcEndpoint = "agent-bus-grok-bot";
    gbot.operations = ["send-prompt"];
    gbot.priority["send-prompt"] = ["ipc", "gateway", "cli"];
    gbot.ipc["send-prompt"] = "sendPrompt";
    gbot.gateway["send-prompt"] = "sendPrompt";
    gbot.cli["send-prompt"] = ["gbot", "send", "{chatId}", "{text}", "--json"];

    auto doors = selectDoors(gbot, "send-prompt", false);
    assert(doors.length == 3);
    assert(doors[0].kind == "ipc" && doors[0].ipcEndpoint == "agent-bus-grok-bot");
    assert(doors[1].kind == "gateway");
    assert(doors[2].kind == "cli");
    assert(doors[0].availableDoors == ["ipc", "gateway", "cli"]);

    auto forcedGw = selectDoors(gbot, "send-prompt", false, "gateway");
    assert(forcedGw.length == 1 && forcedGw[0].kind == "gateway");
    auto forcedCli = selectDoor(gbot, "send-prompt", false, "cli");
    assert(forcedCli.kind == "cli" && forcedCli.argv[0] == "gbot");

    bool missingDoor;
    try
        selectDoors(gbot, "send-prompt", false, "acp");
    catch (DoorError exc)
        missingDoor = exc.msg.indexOf("ipc, gateway, cli") >= 0;
    assert(missingDoor);
}
