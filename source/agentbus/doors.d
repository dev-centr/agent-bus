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
    /// The command line for a `cli` door, one argument per item, before placeholders are filled.
    string[] argv;
    /// The command that starts the ACP agent for an `acp` door.
    string[] launch;
    /// The ACP auth method that reuses an existing harness login, if the profile names one.
    string authMethod;
    /// Arguments that set the model on a `cli` door, with `{model}`. From the profile's `model_args`.
    string[] modelArgs;
}

Door selectDoor(Profile profile, string operation, bool inherited)
{
    bool known;
    foreach (name; profile.operations)
        if (name == operation)
            known = true;
    if (!known)
        throw new DoorError("Profile " ~ profile.versionText ~ " has no operation '" ~ operation ~ "'.");

    Door door;
    door.inherited = inherited;
    door.profileVersion = profile.versionText;
    if (auto mcp = operation in profile.mcp)
    {
        door.kind = "mcp";
        door.layer = "mcp";
        door.detail = *mcp;
        return door;
    }
    door.layer = "harness-commander";
    if (auto acp = operation in profile.acp)
    {
        if (profile.acpLaunch.length == 0)
            throw new DoorError("Profile " ~ profile.versionText ~ " names an ACP door for '"
                ~ operation ~ "' but has no acp_launch command.");
        door.kind = "acp";
        door.detail = *acp;
        door.launch = profile.acpLaunch.dup;
        door.authMethod = profile.acpAuthMethod;
        return door;
    }
    if (auto cli = operation in profile.cli)
    {
        import std.string : join;
        door.kind = "cli";
        door.detail = (*cli).join(" ");
        door.argv = (*cli).dup;
        door.modelArgs = profile.modelArgs.dup;
        return door;
    }
    if (auto hack = operation in profile.hack)
    {
        door.kind = "hack";
        door.detail = *hack;
        return door;
    }
    if (auto worst = operation in profile.worstCase)
    {
        door.kind = "worst_case";
        door.detail = *worst;
        door.warning = worstCaseWarning;
        return door;
    }
    throw new DoorError("Operation '" ~ operation ~ "' has no door in profile " ~ profile.versionText ~ ".");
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
}
