module agentbus.execute;

// Runs a door that agent-bus can drive by itself: a CLI wrapper or an ACP
// session. The harness MCP door and the worst-case database write are not
// run from here.

import core.time : Duration, seconds;
import std.algorithm : canFind;
import std.array : join, replace;
import std.json : JSONOptions, JSONValue;
import std.path : absolutePath, buildNormalizedPath;
import std.string : indexOf, toLower;

import agentbus.acp : AcpClient, AcpError, AcpTimeout, AcpTransport, ProcessTransport, acpAuthRequired;
import agentbus.doors : Door;

/// What the caller wants from the door.
struct DoorRequest
{
    string chatId;
    string text;
    /// Working directory for the harness. ACP needs an absolute path.
    string cwd;
    /// reject, allow-once, or allow-always.
    string permission = "reject";
    long timeoutSeconds = 1800;
    /// Only set when the person chose a login method. Never guessed.
    string authMethod;
    string clientVersion;
    /// Model slug for the harness. ACP doors call session/set_model; CLI doors add the profile's model_args.
    string model;
}

/// The outcome classes the quota-resume queue acts on.
enum Outcome : string
{
    ok = "ok",
    quota = "quota",
    auth = "auth",
    failed = "failed",
}

struct DoorResult
{
    Outcome outcome = Outcome.failed;
    int exitCode = 1;
    string sessionId;
    string stopReason;
    string text;
    string message;
    string[] commandLine;
    /// The model id the harness accepted, when --model was set.
    string model;
}

/// Phrases harnesses use when a usage window is spent. Lowercase.
immutable string[] quotaPhrases = [
    "quota", "usage limit", "rate limit", "rate-limit", "out of usage", "limit reached",
    "resource_exhausted", "resource exhausted", "insufficient credits", "too many requests",
    "exceeded your", "no usage available", "usage cap",
];

bool looksLikeQuota(string text)
{
    auto lower = text.toLower;
    foreach (phrase; quotaPhrases)
        if (lower.indexOf(phrase) >= 0)
            return true;
    return false;
}

/// Fills `{chatId}`, `{text}`, `{workspace}`, and `{cwd}` one argument at a
/// time. A placeholder with no value is reported in `missing`.
string[] fillArgv(string[] argv, DoorRequest request, out string missing, string[] modelArgs = null)
{
    string[] filled;
    if (request.model.length && modelArgs.length == 0)
        missing = "model_args in the profile for --model";
    foreach (index, arg; argv)
    {
        if (index == 1 && request.model.length)
            foreach (extra; modelArgs)
                filled ~= extra.replace("{model}", request.model);
        auto value = arg;
        foreach (pair; [
            ["{chatId}", request.chatId, "--chat-id"],
            ["{text}", request.text, "--text"],
            ["{workspace}", request.cwd, "--cwd"],
            ["{cwd}", request.cwd, "--cwd"],
        ])
        {
            if (value.indexOf(pair[0]) < 0)
                continue;
            if (pair[1].length == 0 && missing.length == 0)
                missing = pair[2];
            value = value.replace(pair[0], pair[1]);
        }
        filled ~= value;
    }
    if (argv.length == 1 && request.model.length)
        foreach (extra; modelArgs)
            filled ~= extra.replace("{model}", request.model);
    return filled;
}

/// Runs a `cli` door and captures its output.
DoorResult runCli(Door door, DoorRequest request)
{
    import std.process : Config, execute;

    DoorResult result;
    string missing;
    auto argv = fillArgv(door.argv, request, missing, door.modelArgs);
    result.commandLine = argv;
    if (missing.length)
    {
        result.message = "This door needs " ~ missing ~ ".";
        return result;
    }
    try
    {
        auto run = execute(argv, null, Config.suppressConsole, size_t.max,
            request.cwd.length ? request.cwd : null);
        result.exitCode = run.status;
        result.text = run.output;
        if (run.status == 0)
            result.outcome = looksLikeQuota(tail(run.output)) && run.output.length < 2000 ? Outcome.quota : Outcome.ok;
        else
            result.outcome = classifyFailure(run.output);
        if (result.outcome != Outcome.ok)
            result.message = tail(run.output);
    }
    catch (Exception exc)
    {
        result.message = "Could not start " ~ (argv.length ? argv[0] : "?") ~ ": " ~ exc.msg;
    }
    return result;
}

alias TransportFactory = AcpTransport delegate(string[] launch, string cwd);

AcpTransport processTransport(string[] launch, string cwd)
{
    return new ProcessTransport(launch, cwd);
}

/// Runs an `acp` door. `door.detail` is the ACP flow:
///
/// - `session/new`: open a session; prompt it when --text is set.
/// - `session/load`: load --chat-id; prompt it when --text is set.
/// - `session/prompt`: load --chat-id (or open a new session without one), then prompt.
/// - `session/cancel`: load --chat-id and send session/cancel. Best effort, see removed-features.md.
/// - `session/list`: print the agent's saved sessions (ACP sessionCapabilities.list).
///
/// When opening a session returns ACP's auth-required error and the profile
/// names `acp_auth_method`, the door calls authenticate with it once and
/// retries. That method reuses a login the person already made with the
/// harness CLI. agent-bus never runs a login flow.
DoorResult runAcp(Door door, DoorRequest request, TransportFactory factory = null)
{
    DoorResult result;
    result.commandLine = door.launch.dup;
    auto cwd = buildNormalizedPath(absolutePath(request.cwd.length ? request.cwd : "."));
    auto flow = door.detail;
    if (!["session/new", "session/load", "session/prompt", "session/cancel", "session/list"].canFind(flow))
    {
        result.message = "Unknown ACP flow '" ~ flow ~ "' in the profile.";
        return result;
    }
    if ((flow == "session/load" || flow == "session/cancel") && request.chatId.length == 0)
    {
        result.message = flow ~ " needs --chat-id.";
        return result;
    }
    if (flow == "session/prompt" && request.text.length == 0)
    {
        result.message = "session/prompt needs --text.";
        return result;
    }
    AcpTransport transport;
    try
        transport = factory !is null ? factory(door.launch, cwd) : processTransport(door.launch, cwd);
    catch (Exception exc)
    {
        result.message = "Could not start the ACP agent " ~ door.launch.join(" ") ~ ": " ~ exc.msg;
        return result;
    }
    scope (exit)
        transport.close();
    auto client = new AcpClient(transport, request.permission, request.clientVersion);
    auto setup = 120.seconds;
    try
    {
        client.initialize(60.seconds);
        if (request.authMethod.length)
            client.authenticate(request.authMethod, setup);
        if (request.chatId.length && flow != "session/new" && flow != "session/list" && !client.canLoadSession())
        {
            result.message = "The agent does not advertise loadSession, so it cannot reopen "
                ~ request.chatId ~ " over ACP.";
            return result;
        }
        bool authTried = request.authMethod.length > 0;
        while (true)
        {
            try
            {
                if (flow == "session/list")
                {
                    JSONValue params;
                    params["cwd"] = cwd;
                    auto listed = client.request("session/list", params, setup);
                    result.text = listed.toPrettyString(JSONOptions.doNotEscapeSlashes);
                    result.outcome = Outcome.ok;
                    result.exitCode = 0;
                    return result;
                }
                if (request.chatId.length && flow != "session/new")
                {
                    client.loadSession(request.chatId, cwd, setup);
                    result.sessionId = request.chatId;
                }
                else
                    result.sessionId = client.newSession(cwd, setup);
                break;
            }
            catch (AcpError exc)
            {
                if (exc.code != acpAuthRequired || authTried || door.authMethod.length == 0)
                    throw exc;
                authTried = true;
                client.authenticate(door.authMethod, setup);
            }
        }

        if (request.model.length && flow != "session/cancel")
        {
            import agentbus.style : pickAcpModel;

            string modelId, modelError;
            if (!pickAcpModel(client.lastSession, request.model, modelId, modelError))
            {
                result.message = modelError;
                return result;
            }
            client.setModel(result.sessionId, modelId, setup);
            result.model = modelId;
        }

        if (flow == "session/cancel")
        {
            client.cancel(result.sessionId);
            result.outcome = Outcome.ok;
            result.exitCode = 0;
            result.message = "session/cancel sent on a new connection. ACP does not confirm a cancel "
                ~ "for a turn that another connection started.";
            return result;
        }
        if (request.text.length == 0)
        {
            result.outcome = Outcome.ok;
            result.exitCode = 0;
            return result;
        }
        auto turn = client.prompt(result.sessionId, request.text, request.timeoutSeconds.seconds);
        result.stopReason = turn.stopReason;
        result.text = turn.text;
        if (turn.cancelled)
        {
            result.message = "The turn ran past --timeout and was cancelled.";
            result.outcome = Outcome.failed;
            return result;
        }
        if (turn.stopReason == "refusal" || (turn.text.length < 600 && looksLikeQuota(turn.text)))
        {
            result.outcome = looksLikeQuota(turn.text) ? Outcome.quota : Outcome.failed;
            result.message = turn.text;
            return result;
        }
        result.outcome = Outcome.ok;
        result.exitCode = 0;
    }
    catch (AcpError exc)
    {
        result.message = exc.msg;
        result.outcome = exc.code == acpAuthRequired || exc.msg.toLower.indexOf("auth") >= 0
            ? Outcome.auth : classifyFailure(exc.msg);
    }
    catch (AcpTimeout exc)
    {
        result.message = exc.msg;
    }
    return result;
}

private Outcome classifyFailure(string text)
{
    if (looksLikeQuota(text))
        return Outcome.quota;
    auto lower = text.toLower;
    if (lower.indexOf("not logged in") >= 0 || lower.indexOf("login") >= 0
        || lower.indexOf("authentication") >= 0 || lower.indexOf("unauthorized") >= 0)
        return Outcome.auth;
    return Outcome.failed;
}

private string tail(string text)
{
    return text.length > 1500 ? text[$ - 1500 .. $] : text;
}

unittest
{
    DoorRequest request;
    request.chatId = "abc";
    request.text = "say \"hi\" & exit";
    request.cwd = `Z:\code\x`;
    string missing;
    auto argv = fillArgv(["agent", "-p", "--resume", "{chatId}", "--workspace", "{workspace}", "{text}"],
        request, missing);
    assert(missing.length == 0);
    assert(argv == ["agent", "-p", "--resume", "abc", "--workspace", `Z:\code\x`, "say \"hi\" & exit"]);

    request.chatId = "";
    fillArgv(["agent", "--resume", "{chatId}"], request, missing);
    assert(missing == "--chat-id");

    request.chatId = "abc";
    request.model = "gemini-4-neon-high";
    auto withModel = fillArgv(["agent", "-p", "{text}"], request, missing, ["--model", "{model}"]);
    assert(missing.length == 0);
    assert(withModel == ["agent", "--model", "gemini-4-neon-high", "-p", "say \"hi\" & exit"]);
    fillArgv(["agent", "-p"], request, missing);
    assert(missing == "model_args in the profile for --model");
}

unittest
{
    assert(looksLikeQuota("You've hit your usage limit. Try again after reset."));
    assert(looksLikeQuota("Error: RESOURCE_EXHAUSTED"));
    assert(!looksLikeQuota("All tests passed."));
    assert(classifyFailure("Error: not logged in. Run cursor-agent login.") == Outcome.auth);
    assert(classifyFailure("segfault") == Outcome.failed);
}

unittest
{
    import std.json : JSONType, parseJSON;
    import agentbus.acp : ScriptedTransport, reply;

    Door door;
    door.kind = "acp";
    door.detail = "session/prompt";
    door.launch = ["fake-agent", "acp"];

    string[] delegate(JSONValue) script(string promptText)
    {
        return (JSONValue m) {
            if ("method" !in m)
                return cast(string[])[];
            switch (m["method"].str)
            {
            case "initialize":
                return [reply(m, `{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}`)];
            case "session/load":
                assert(m["params"]["sessionId"].str == "chat-1");
                return [reply(m, `null`)];
            case "session/new":
                return [reply(m, `{"sessionId":"new-1"}`)];
            case "session/prompt":
                return [`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"x","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"` ~ promptText ~ `"}}}}`,
                    reply(m, `{"stopReason":"end_turn"}`)];
            default:
                return cast(string[])[];
            }
        };
    }

    DoorRequest request;
    request.chatId = "chat-1";
    request.text = "continue";
    request.cwd = ".";
    string[] launched;
    auto ok = runAcp(door, request, (string[] launch, string cwd) {
        launched = launch;
        return cast(AcpTransport) new ScriptedTransport(script("Resumed and finished."));
    });
    assert(launched == ["fake-agent", "acp"]);
    assert(ok.outcome == Outcome.ok && ok.exitCode == 0);
    assert(ok.sessionId == "chat-1" && ok.text == "Resumed and finished.");

    auto quota = runAcp(door, request, (string[] launch, string cwd) =>
        cast(AcpTransport) new ScriptedTransport(script("You have reached your usage limit.")));
    assert(quota.outcome == Outcome.quota);

    request.chatId = "";
    auto fresh = runAcp(door, request, (string[] launch, string cwd) =>
        cast(AcpTransport) new ScriptedTransport(script("ok")));
    assert(fresh.sessionId == "new-1");

    request.text = "";
    auto missing = runAcp(door, request, (string[] launch, string cwd) =>
        cast(AcpTransport) new ScriptedTransport(script("ok")));
    assert(missing.outcome == Outcome.failed && missing.message.indexOf("--text") >= 0);
}

unittest
{
    import std.json : parseJSON;
    import agentbus.acp : ScriptedTransport, reply;

    // Auth-required, then authenticate with the profile's method, then retry.
    Door door;
    door.kind = "acp";
    door.detail = "session/new";
    door.launch = ["fake-agent", "acp"];
    door.authMethod = "cursor_login";
    string[] methods;
    bool authed;
    auto transport = new ScriptedTransport((JSONValue m) {
        if ("method" !in m)
            return cast(string[])[];
        methods ~= m["method"].str;
        switch (m["method"].str)
        {
        case "initialize":
            return [reply(m, `{"protocolVersion":1,"agentCapabilities":{"loadSession":true},"authMethods":[{"id":"cursor_login"}]}`)];
        case "authenticate":
            assert(m["params"]["methodId"].str == "cursor_login");
            authed = true;
            return [reply(m, `{}`)];
        case "session/new":
            if (!authed)
                return [`{"jsonrpc":"2.0","id":` ~ m["id"].toString() ~ `,"error":{"code":-32000,"message":"Authentication required"}}`];
            return [reply(m, `{"sessionId":"after-auth"}`)];
        default:
            return cast(string[])[];
        }
    });
    DoorRequest request;
    request.cwd = ".";
    auto result = runAcp(door, request, (string[] launch, string cwd) => cast(AcpTransport) transport);
    assert(result.outcome == Outcome.ok, result.message);
    assert(result.sessionId == "after-auth");
    assert(methods == ["initialize", "session/new", "authenticate", "session/new"]);

    // Without a profile auth method the auth error is reported, not retried.
    door.authMethod = "";
    authed = false;
    methods = null;
    auto refused = runAcp(door, request, (string[] launch, string cwd) => cast(AcpTransport) transport);
    assert(refused.outcome == Outcome.auth);
    assert(methods == ["initialize", "session/new"]);

    // session/list prints what the agent returns.
    door.detail = "session/list";
    auto lister = new ScriptedTransport((JSONValue m) {
        if (m["method"].str == "initialize")
            return [reply(m, `{"protocolVersion":1,"agentCapabilities":{"sessionCapabilities":{"list":{}}}}`)];
        return [reply(m, `{"sessions":[{"sessionId":"s1","title":"Fix CI"}]}`)];
    });
    auto listed = runAcp(door, request, (string[] launch, string cwd) => cast(AcpTransport) lister);
    assert(listed.outcome == Outcome.ok && listed.text.indexOf("Fix CI") >= 0);
}
