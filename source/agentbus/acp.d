module agentbus.acp;

// Agent Client Protocol (ACP) client door.
//
// ACP is JSON-RPC 2.0 over the agent's stdin and stdout, one message per line.
// The client sends initialize, then session/new or session/load, then
// session/prompt. The agent streams session/update notifications while a
// prompt runs, may ask the client session/request_permission, and answers the
// prompt with a stopReason. session/cancel is a notification.
//
// This module speaks only the protocol. It knows nothing about Cursor,
// Antigravity, or any other agent. A profile supplies the launch command.

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : Duration, MonoTime, seconds;
import std.conv : to;
import std.json : JSONException, JSONOptions, JSONType, JSONValue, parseJSON;
import std.string : stripRight;

enum acpProtocolVersion = 1;

/// A JSON-RPC error the agent returned, or a broken connection.
class AcpError : Exception
{
    long code;

    this(long code, string message, string file = __FILE__, size_t line = __LINE__)
    {
        super(message, file, line);
        this.code = code;
    }
}

/// The agent did not answer in time.
class AcpTimeout : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__)
    {
        super(message, file, line);
    }
}

/// ACP reserves -32000 for "authentication required".
enum acpAuthRequired = -32_000;
/// Used here when the agent process closes before it answers.
enum acpConnectionClosed = -32_099;

/// One line-delimited JSON-RPC connection.
interface AcpTransport
{
    void send(string line);
    /// Waits up to `timeout` for one line. Returns false on timeout or when
    /// the agent closed its output; `closed` says which.
    bool receive(out string line, Duration timeout, out bool closed);
    void close();
    /// The tail of the agent's stderr, for error messages.
    string diagnostics();
}

/// Starts the agent as a child process and talks to it over pipes.
final class ProcessTransport : AcpTransport
{
    import std.process : Config, ProcessPipes, Redirect, kill, pipeProcess, tryWait, wait;

    private ProcessPipes pipes;
    private Mutex mutex;
    private Condition ready;
    private string[] queue;
    private bool outputClosed;
    private string stderrTail;
    private bool closedByUs;
    private Thread outReader;
    private Thread errReader;

    this(string[] command, string workDir)
    {
        mutex = new Mutex;
        ready = new Condition(mutex);
        pipes = pipeProcess(command, Redirect.all, null, Config.suppressConsole,
            workDir.length ? workDir : null);
        // The readers are methods on purpose. A closure that captured a File
        // local here would see that local destroyed when the constructor returns.
        outReader = new Thread(&readOutput);
        outReader.isDaemon = true;
        outReader.start();
        errReader = new Thread(&readErrors);
        errReader.isDaemon = true;
        errReader.start();
    }

    private void readOutput()
    {
        try
        {
            foreach (line; pipes.stdout.byLineCopy)
            {
                mutex.lock();
                queue ~= line.stripRight("\r");
                ready.notifyAll();
                mutex.unlock();
            }
        }
        catch (Exception)
        {
        }
        mutex.lock();
        outputClosed = true;
        ready.notifyAll();
        mutex.unlock();
    }

    private void readErrors()
    {
        try
        {
            foreach (line; pipes.stderr.byLineCopy)
            {
                mutex.lock();
                stderrTail ~= line.stripRight("\r") ~ "\n";
                if (stderrTail.length > 4000)
                    stderrTail = stderrTail[$ - 4000 .. $];
                mutex.unlock();
            }
        }
        catch (Exception)
        {
        }
    }

    void send(string line)
    {
        try
        {
            pipes.stdin.write(line, "\n");
            pipes.stdin.flush();
        }
        catch (Exception exc)
        {
            throw new AcpError(acpConnectionClosed, "Could not write to the agent: " ~ exc.msg ~ diagnosticsSuffix());
        }
    }

    bool receive(out string line, Duration timeout, out bool closed)
    {
        auto deadline = MonoTime.currTime + timeout;
        mutex.lock();
        scope (exit)
            mutex.unlock();
        while (queue.length == 0 && !outputClosed)
        {
            auto left = deadline - MonoTime.currTime;
            if (left <= Duration.zero)
                return false;
            ready.wait(left);
        }
        if (queue.length)
        {
            line = queue[0];
            queue = queue[1 .. $];
            return true;
        }
        closed = true;
        return false;
    }

    void close()
    {
        if (closedByUs)
            return;
        closedByUs = true;
        try
            pipes.stdin.close();
        catch (Exception)
        {
        }
        auto deadline = MonoTime.currTime + 3.seconds;
        bool ended;
        while (MonoTime.currTime < deadline)
        {
            if (tryWait(pipes.pid).terminated)
            {
                ended = true;
                break;
            }
            Thread.sleep(dur100ms);
        }
        if (!ended)
        {
            try
            {
                kill(pipes.pid);
                wait(pipes.pid);
            }
            catch (Exception)
            {
            }
        }
        // Let the readers reach end of file before the runtime shuts down.
        auto drain = MonoTime.currTime + 3.seconds;
        while (MonoTime.currTime < drain && (outReader.isRunning || errReader.isRunning))
            Thread.sleep(dur100ms);
    }

    string diagnostics()
    {
        mutex.lock();
        scope (exit)
            mutex.unlock();
        return stderrTail;
    }

    private string diagnosticsSuffix()
    {
        auto tail = diagnostics();
        return tail.length ? "\nAgent stderr:\n" ~ tail : "";
    }

    private static Duration dur100ms()
    {
        import core.time : msecs;
        return 100.msecs;
    }
}

/// What a prompt turn produced.
struct PromptOutcome
{
    string stopReason;
    string text;
    string[] toolCalls;
    bool cancelled;
}

/// Picks the answer to session/request_permission.
///
/// `policy` is `reject` (the default), `allow-once`, or `allow-always`.
/// The agent offers options with a `kind`; the first option of a kind the
/// policy accepts wins. With no matching option the answer is `cancelled`.
JSONValue permissionAnswer(JSONValue params, string policy)
{
    string[] wanted;
    switch (policy)
    {
    case "allow-once":
        wanted = ["allow_once"];
        break;
    case "allow-always":
        wanted = ["allow_always", "allow_once"];
        break;
    default:
        wanted = ["reject_once", "reject_always"];
        break;
    }
    JSONValue outcome;
    if (params.type == JSONType.object && "options" in params && params["options"].type == JSONType.array)
    {
        foreach (kind; wanted)
            foreach (option; params["options"].array)
            {
                if (option.type != JSONType.object || "kind" !in option || "optionId" !in option)
                    continue;
                if (option["kind"].str == kind)
                {
                    outcome["outcome"] = "selected";
                    outcome["optionId"] = option["optionId"].str;
                    JSONValue answer;
                    answer["outcome"] = outcome;
                    return answer;
                }
            }
    }
    outcome["outcome"] = "cancelled";
    JSONValue answer;
    answer["outcome"] = outcome;
    return answer;
}

/// A client for one ACP connection.
final class AcpClient
{
    AcpTransport transport;
    string permission;
    string clientVersion;
    JSONValue initResult;
    /// The result of the last session/new or session/load (modes, models).
    JSONValue lastSession;
    /// Agent text from the current prompt turn.
    string agentText;
    string[] toolTitles;
    /// Lines on stdout that were not JSON. Some agents print banners.
    string[] noise;
    private long nextId = 1;
    private bool collectText = true;

    this(AcpTransport transport, string permission = "reject", string clientVersion = "")
    {
        this.transport = transport;
        this.permission = permission;
        this.clientVersion = clientVersion;
    }

    long sendRequest(string method, JSONValue params)
    {
        auto id = nextId++;
        JSONValue message;
        message["jsonrpc"] = "2.0";
        message["id"] = id;
        message["method"] = method;
        message["params"] = params;
        transport.send(message.toString(JSONOptions.doNotEscapeSlashes));
        return id;
    }

    void notify(string method, JSONValue params)
    {
        JSONValue message;
        message["jsonrpc"] = "2.0";
        message["method"] = method;
        message["params"] = params;
        transport.send(message.toString(JSONOptions.doNotEscapeSlashes));
    }

    /// Reads messages until the response to `id` arrives, handling
    /// notifications and agent requests on the way.
    JSONValue awaitResponse(long id, string method, Duration timeout)
    {
        auto deadline = MonoTime.currTime + timeout;
        while (true)
        {
            auto left = deadline - MonoTime.currTime;
            if (left <= Duration.zero)
                throw new AcpTimeout(method ~ " timed out.");
            string line;
            bool closed;
            if (!transport.receive(line, left, closed))
            {
                if (closed)
                {
                    auto tail = transport.diagnostics();
                    throw new AcpError(acpConnectionClosed, "The agent closed its output before answering "
                        ~ method ~ "." ~ (tail.length ? "\nAgent stderr:\n" ~ tail : ""));
                }
                continue;
            }
            JSONValue message;
            try
                message = parseJSON(line);
            catch (JSONException)
            {
                noise ~= line;
                continue;
            }
            if (message.type != JSONType.object)
                continue;
            if ("method" in message)
            {
                handleIncoming(message);
                continue;
            }
            if ("id" in message && sameId(message["id"], id))
            {
                if ("error" in message)
                    throw errorFrom(message["error"]);
                if ("result" in message)
                    return message["result"];
                return JSONValue(null);
            }
        }
    }

    JSONValue request(string method, JSONValue params, Duration timeout)
    {
        return awaitResponse(sendRequest(method, params), method, timeout);
    }

    JSONValue initialize(Duration timeout)
    {
        JSONValue fs;
        fs["readTextFile"] = false;
        fs["writeTextFile"] = false;
        JSONValue capabilities;
        capabilities["fs"] = fs;
        capabilities["terminal"] = false;
        JSONValue info;
        info["name"] = "agent-bus";
        info["version"] = clientVersion;
        JSONValue params;
        params["protocolVersion"] = acpProtocolVersion;
        params["clientCapabilities"] = capabilities;
        params["clientInfo"] = info;
        initResult = request("initialize", params, timeout);
        return initResult;
    }

    bool canLoadSession()
    {
        if (initResult.type != JSONType.object || "agentCapabilities" !in initResult)
            return false;
        auto caps = initResult["agentCapabilities"];
        return caps.type == JSONType.object && "loadSession" in caps
            && caps["loadSession"].type == JSONType.true_;
    }

    string[] authMethodIds()
    {
        string[] ids;
        if (initResult.type == JSONType.object && "authMethods" in initResult
            && initResult["authMethods"].type == JSONType.array)
            foreach (method; initResult["authMethods"].array)
                if (method.type == JSONType.object && "id" in method)
                    ids ~= method["id"].str;
        return ids;
    }

    /// Only called when the person passed --auth-method. agent-bus never
    /// picks a login flow on its own.
    void authenticate(string methodId, Duration timeout)
    {
        JSONValue params;
        params["methodId"] = methodId;
        request("authenticate", params, timeout);
    }

    string newSession(string cwd, Duration timeout)
    {
        auto result = request("session/new", sessionParams("", cwd), timeout);
        if (result.type != JSONType.object || "sessionId" !in result)
            throw new AcpError(-32_603, "session/new returned no sessionId.");
        lastSession = result;
        return result["sessionId"].str;
    }

    /// ACP `session/set_model`. `modelId` must be one of the ids the agent
    /// listed in the session's `models.availableModels`.
    void setModel(string sessionId, string modelId, Duration timeout)
    {
        JSONValue params;
        params["sessionId"] = sessionId;
        params["modelId"] = modelId;
        request("session/set_model", params, timeout);
    }

    /// session/load replays the history as session/update notifications.
    /// That replay is not this turn's answer, so it is not collected.
    void loadSession(string sessionId, string cwd, Duration timeout)
    {
        collectText = false;
        scope (exit)
            collectText = true;
        lastSession = request("session/load", sessionParams(sessionId, cwd), timeout);
    }

    void cancel(string sessionId)
    {
        JSONValue params;
        params["sessionId"] = sessionId;
        notify("session/cancel", params);
    }

    /// Sends one prompt turn. When `timeout` passes, sends session/cancel and
    /// waits `grace` for the agent to close the turn.
    PromptOutcome prompt(string sessionId, string text, Duration timeout, Duration grace = 15.seconds)
    {
        agentText = "";
        toolTitles = null;
        JSONValue block;
        block["type"] = "text";
        block["text"] = text;
        JSONValue params;
        params["sessionId"] = sessionId;
        params["prompt"] = JSONValue([block]);
        PromptOutcome outcome;
        auto id = sendRequest("session/prompt", params);
        JSONValue result;
        try
            result = awaitResponse(id, "session/prompt", timeout);
        catch (AcpTimeout)
        {
            outcome.cancelled = true;
            cancel(sessionId);
            try
                result = awaitResponse(id, "session/prompt", grace);
            catch (AcpTimeout)
            {
            }
        }
        if (result.type == JSONType.object && "stopReason" in result)
            outcome.stopReason = result["stopReason"].str;
        else if (outcome.cancelled)
            outcome.stopReason = "cancelled";
        outcome.text = agentText;
        outcome.toolCalls = toolTitles.dup;
        return outcome;
    }

    private JSONValue sessionParams(string sessionId, string cwd)
    {
        JSONValue params;
        if (sessionId.length)
            params["sessionId"] = sessionId;
        params["cwd"] = cwd;
        JSONValue[] none;
        params["mcpServers"] = JSONValue(none);
        return params;
    }

    private void handleIncoming(JSONValue message)
    {
        auto method = message["method"].type == JSONType.string ? message["method"].str : "";
        bool isRequest = ("id" in message) !is null;
        if (method == "session/update")
        {
            if ("params" in message)
                onUpdate(message["params"]);
            return;
        }
        if (!isRequest)
            return;
        if (method == "session/request_permission")
        {
            respond(message["id"], permissionAnswer("params" in message ? message["params"] : JSONValue(null),
                permission));
            return;
        }
        respondError(message["id"], -32_601, "agent-bus does not offer " ~ method ~ ".");
    }

    private void onUpdate(JSONValue params)
    {
        if (params.type != JSONType.object || "update" !in params)
            return;
        auto update = params["update"];
        if (update.type != JSONType.object || "sessionUpdate" !in update)
            return;
        auto kind = update["sessionUpdate"].str;
        if (kind == "agent_message_chunk" && collectText && "content" in update)
        {
            auto content = update["content"];
            if (content.type == JSONType.object && "text" in content && content["text"].type == JSONType.string)
                agentText ~= content["text"].str;
        }
        else if (kind == "tool_call" && collectText && "title" in update && update["title"].type == JSONType.string)
            toolTitles ~= update["title"].str;
    }

    private void respond(JSONValue id, JSONValue result)
    {
        JSONValue message;
        message["jsonrpc"] = "2.0";
        message["id"] = id;
        message["result"] = result;
        transport.send(message.toString(JSONOptions.doNotEscapeSlashes));
    }

    private void respondError(JSONValue id, long code, string text)
    {
        JSONValue error;
        error["code"] = code;
        error["message"] = text;
        JSONValue message;
        message["jsonrpc"] = "2.0";
        message["id"] = id;
        message["error"] = error;
        transport.send(message.toString(JSONOptions.doNotEscapeSlashes));
    }
}

private bool sameId(JSONValue value, long id)
{
    if (value.type == JSONType.integer)
        return value.integer == id;
    if (value.type == JSONType.uinteger)
        return value.uinteger == id;
    if (value.type == JSONType.string)
    {
        try
            return to!long(value.str) == id;
        catch (Exception)
            return false;
    }
    return false;
}

private AcpError errorFrom(JSONValue error)
{
    long code = -32_603;
    string text = "The agent returned an error.";
    if (error.type == JSONType.object)
    {
        if ("code" in error && error["code"].type == JSONType.integer)
            code = error["code"].integer;
        if ("message" in error && error["message"].type == JSONType.string)
            text = error["message"].str;
        if ("data" in error && error["data"].type != JSONType.null_)
            text ~= " " ~ error["data"].toString();
    }
    return new AcpError(code, text);
}

version (unittest)
{
    /// Plays an agent from a script. Each client line is answered by the
    /// handler, which returns the lines the agent sends back.
    final class ScriptedTransport : AcpTransport
    {
        string[] sent;
        string[] pending;
        bool closed;
        string[] delegate(JSONValue message) handler;

        this(string[] delegate(JSONValue message) handler)
        {
            this.handler = handler;
        }

        void send(string line)
        {
            sent ~= line;
            pending ~= handler(parseJSON(line));
        }

        bool receive(out string line, Duration timeout, out bool closedOut)
        {
            if (pending.length)
            {
                line = pending[0];
                pending = pending[1 .. $];
                return true;
            }
            if (closed)
            {
                closedOut = true;
                return false;
            }
            return false;
        }

        void close()
        {
            closed = true;
        }

        string diagnostics()
        {
            return "";
        }
    }

    string reply(JSONValue request, string resultJson)
    {
        return `{"jsonrpc":"2.0","id":` ~ request["id"].toString() ~ `,"result":` ~ resultJson ~ `}`;
    }
}

unittest
{
    // Permission policy picks by option kind, never by position.
    auto params = parseJSON(`{"sessionId":"s","options":[
        {"optionId":"yes","name":"Allow","kind":"allow_once"},
        {"optionId":"always","name":"Always","kind":"allow_always"},
        {"optionId":"no","name":"Reject","kind":"reject_once"}]}`);
    assert(permissionAnswer(params, "reject")["outcome"]["optionId"].str == "no");
    assert(permissionAnswer(params, "allow-once")["outcome"]["optionId"].str == "yes");
    assert(permissionAnswer(params, "allow-always")["outcome"]["optionId"].str == "always");
    assert(permissionAnswer(parseJSON(`{"options":[]}`), "reject")["outcome"]["outcome"].str == "cancelled");
}

unittest
{
    // initialize, session/load (history replay ignored), session/prompt with a
    // permission request in the middle of the turn.
    string[] permissionReplies;
    ScriptedTransport transport;
    transport = new ScriptedTransport((JSONValue m) {
        if ("method" !in m)
        {
            permissionReplies ~= m.toString();
            return [`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done."}}}}`,
                `{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}`];
        }
        switch (m["method"].str)
        {
        case "initialize":
            assert(m["params"]["protocolVersion"].integer == 1);
            assert(m["params"]["clientCapabilities"]["terminal"].type == JSONType.false_);
            return ["banner text that is not json",
                reply(m, `{"protocolVersion":1,"agentCapabilities":{"loadSession":true},"authMethods":[{"id":"cursor_login","name":"Login"}]}`)];
        case "session/load":
            return [`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"old history"}}}}`,
                reply(m, `null`)];
        case "session/prompt":
            assert(m["params"]["prompt"][0]["text"].str == "continue");
            return [`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Run tests"}}}`,
                `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All "}}}}`,
                `{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"s1","options":[{"optionId":"ok","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}]}}`];
        default:
            assert(false, m["method"].str);
        }
    });
    auto client = new AcpClient(transport, "reject", "test");
    client.initialize(5.seconds);
    assert(client.canLoadSession());
    assert(client.authMethodIds() == ["cursor_login"]);
    assert(client.noise == ["banner text that is not json"]);
    client.loadSession("s1", "/tmp", 5.seconds);
    assert(client.agentText == "");
    auto outcome = client.prompt("s1", "continue", 5.seconds);
    assert(outcome.stopReason == "end_turn");
    assert(outcome.text == "All done.");
    assert(outcome.toolCalls == ["Run tests"]);
    assert(!outcome.cancelled);
    assert(permissionReplies.length == 1);
    auto answer = parseJSON(permissionReplies[0]);
    assert(answer["id"].str == "p1");
    assert(answer["result"]["outcome"]["optionId"].str == "no");
}

unittest
{
    // Auth errors surface with ACP's code, and unknown agent requests get -32601.
    string[] errors;
    auto transport = new ScriptedTransport((JSONValue m) {
        if ("method" !in m)
        {
            errors ~= m.toString();
            return [`{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}`];
        }
        if (m["method"].str == "initialize")
            return [reply(m, `{"protocolVersion":1,"agentCapabilities":{}}`)];
        return [`{"jsonrpc":"2.0","id":99,"method":"fs/read_text_file","params":{"path":"x"}}`];
    });
    auto client = new AcpClient(transport);
    client.initialize(5.seconds);
    assert(!client.canLoadSession());
    bool threw;
    try
        client.newSession("/tmp", 5.seconds);
    catch (AcpError exc)
    {
        threw = true;
        assert(exc.code == acpAuthRequired);
    }
    assert(threw);
    assert(errors.length == 1 && parseJSON(errors[0])["error"]["code"].integer == -32_601);
}

unittest
{
    // A prompt that never answers is cancelled with session/cancel.
    import core.time : msecs;

    auto transport = new ScriptedTransport((JSONValue m) {
        if (m["method"].str == "session/cancel")
            return [`{"jsonrpc":"2.0","id":1,"result":{"stopReason":"cancelled"}}`];
        return cast(string[])[];
    });
    auto client = new AcpClient(transport);
    auto outcome = client.prompt("s9", "go", 20.msecs, 20.msecs);
    assert(outcome.cancelled);
    assert(outcome.stopReason == "cancelled");
    assert(parseJSON(transport.sent[$ - 1])["method"].str == "session/cancel");
}
