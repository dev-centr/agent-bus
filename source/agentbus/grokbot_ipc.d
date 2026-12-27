module agentbus.grokbot_ipc;

// Native local IPC bridge for Grok Bot (Windows Named Pipe / POSIX Unix socket).
//
// Keeps one warm decrypted `GrokBotClient` (persistent WinHTTP connection pool
// + cached bot roster) behind an owner-only local endpoint so repeated
// `agent-bus` calls execute in milliseconds instead of re-reading DPAPI/Safe
// Storage and re-establishing TLS on every invocation.

import core.time : MonoTime, seconds;
import std.conv : to;
import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
import std.process : environment;
import std.string : indexOf, strip;
import std.uuid : randomUUID;

import agentbus.doors : Door;
import agentbus.execute : DoorRequest, DoorResult, Outcome;
import agentbus.grokbot_gateway : GrokBotClient, GrokBotGatewayError, agentToJson;
import agentbus.grokbot_session : GrokBotSessionError, redactSecrets;

enum size_t ipcMaxFrameBytes = 2 * 1024 * 1024;

private string sanitizeToken(string raw)
{
    char[] outBuf;
    foreach (ch; raw)
        if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
            || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_')
            outBuf ~= ch;
    return outBuf.length ? cast(string) outBuf.idup : "local";
}

string defaultGrokBotIpcPath(string logicalName = "agent-bus-grok-bot")
{
    auto fromEnv = environment.get("AGENT_BUS_GROK_BOT_IPC", "").strip;
    if (fromEnv.length)
        return fromEnv;
    auto base = sanitizeToken(logicalName.length ? logicalName : "agent-bus-grok-bot");
    version (Windows)
    {
        auto user = sanitizeToken(environment.get("USERNAME", "local"));
        return `\\.\pipe\` ~ base ~ "-" ~ user;
    }
    else
    {
        import std.path : buildPath;
        auto rt = environment.get("XDG_RUNTIME_DIR", "").strip;
        if (rt.length)
            return buildPath(rt, "agent-bus", base ~ ".sock");
        return buildPath(environment.get("HOME", "."), ".local", "state", "agent-bus", base ~ ".sock");
    }
}

/// Dispatches one JSON-RPC-like NDJSON request against the shared warm `GrokBotClient`.
private JSONValue dispatchRequest(JSONValue req, GrokBotClient client, out bool shouldStop)
{
    shouldStop = false;
    auto start = MonoTime.currTime;
    JSONValue resp;
    resp["id"] = ("id" in req && req["id"].type == JSONType.string) ? req["id"].str : "";

    auto method = ("method" in req && req["method"].type == JSONType.string) ? req["method"].str : "";
    JSONValue params = ("params" in req && req["params"].type == JSONType.object) ? req["params"] : parseJSON(`{}`);

    JSONValue makeErr(string code, string outcome, string message, string delivery = "")
    {
        JSONValue err;
        err["code"] = code;
        err["outcome"] = outcome;
        err["message"] = redactSecrets(message);
        if (delivery.length)
            err["delivery"] = delivery;
        resp["ok"] = false;
        resp["error"] = err;
        resp["latencyMs"] = (MonoTime.currTime - start).total!"msecs";
        return resp;
    }

    string paramStr(string key, string fallback = "")
    {
        if (key in params && params[key].type == JSONType.string)
            return params[key].str;
        return fallback;
    }

    try
    {
        JSONValue result;
        switch (method)
        {
        case "ping":
            result["pong"] = true;
            break;
        case "shutdown":
            result["stopping"] = true;
            shouldStop = true;
            break;
        case "status":
            result = client.statusJson();
            break;
        case "listAgents":
            auto useCache = !("refresh" in params && params["refresh"].type == JSONType.true_);
            auto agents = client.listAgents(useCache);
            JSONValue arr = JSONValue(JSONValue[].init);
            foreach (a; agents)
                arr.array ~= agentToJson(a);
            result["agents"] = arr;
            break;
        case "sendPrompt":
            auto target = paramStr("target");
            auto text = paramStr("text");
            if (!target.length)
                return makeErr("MISSING_TARGET", "failed", "sendPrompt needs target bot/group name or id.", "rejected");
            if (!text.length)
                return makeErr("MISSING_TEXT", "failed", "sendPrompt needs text.", "rejected");
            bool waitReply = "waitReply" in params && params["waitReply"].type == JSONType.true_;
            long timeoutSec = 120;
            if ("timeoutSeconds" in params && params["timeoutSeconds"].type == JSONType.integer && params["timeoutSeconds"].integer > 0)
                timeoutSec = params["timeoutSeconds"].integer;
            auto sent = client.sendPrompt(target, text, paramStr("replyToId"), waitReply, timeoutSec);
            result["targetId"] = sent.target.id;
            result["targetName"] = sent.target.name;
            result["delivery"] = sent.delivery;
            if (sent.messageId.length)
                result["messageId"] = sent.messageId;
            if (sent.replyText.length)
                result["replyText"] = sent.replyText;
            if (sent.replyEntryId.length)
                result["replyEntryId"] = sent.replyEntryId;
            break;
        case "getTranscriptTail":
            auto target = paramStr("target");
            if (!target.length)
                return makeErr("MISSING_TARGET", "failed", "getTranscriptTail needs target.", "rejected");
            int limit = 40;
            if ("limit" in params && params["limit"].type == JSONType.integer)
                limit = cast(int) params["limit"].integer;
            auto delta = client.getTranscriptTail(target, limit, paramStr("after"));
            result["targetId"] = delta.target.id;
            result["targetName"] = delta.target.name;
            result["cursor"] = delta.cursor;
            result["entryCount"] = cast(long) delta.entryCount;
            result["gapReset"] = delta.gapReset;
            JSONValue arr = JSONValue(JSONValue[].init);
            foreach (e; delta.entries)
                arr.array ~= e;
            result["entries"] = arr;
            break;
        case "getThread":
            auto target = paramStr("target");
            auto rootId = paramStr("rootId");
            if (!target.length || !rootId.length)
                return makeErr("MISSING_PARAMS", "failed", "getThread needs target and rootId.", "rejected");
            result = client.getThread(target, rootId);
            break;
        default:
            return makeErr("UNKNOWN_METHOD", "unavailable", "Unknown IPC method '" ~ method ~ "'.");
        }
        resp["ok"] = true;
        resp["result"] = result;
        resp["latencyMs"] = (MonoTime.currTime - start).total!"msecs";
        return resp;
    }
    catch (GrokBotSessionError exc)
    {
        return makeErr(exc.code, "unavailable", exc.msg);
    }
    catch (GrokBotGatewayError exc)
    {
        auto outcome = (exc.status == 401 || exc.status == 403) ? "auth"
            : (exc.status == 429 ? "quota" : "failed");
        return makeErr("GATEWAY_ERROR", outcome, exc.msg, exc.delivery);
    }
    catch (Exception exc)
    {
        return makeErr("INTERNAL_ERROR", "failed", exc.msg);
    }
}

struct IpcCallResult
{
    bool reachable;
    bool ok;
    string errorCode;
    string outcome;
    string delivery;
    string message;
    JSONValue result;
    long latencyMs;
}

version (Windows)
{
    import core.sys.windows.winbase;
    import core.sys.windows.windef;
    import core.sys.windows.winerror;
    import core.sys.windows.winnt;
    import std.utf : toUTF16z;

    private enum uint SDDL_REVISION_1 = 1;
    private enum uint PIPE_REJECT_REMOTE_CLIENTS_FLAG = 0x00000008;

    private extern (Windows) nothrow @nogc
    {
        BOOL OpenProcessToken(HANDLE ProcessHandle, DWORD DesiredAccess, PHANDLE TokenHandle);
        BOOL GetTokenInformation(HANDLE TokenHandle, TOKEN_INFORMATION_CLASS TokenInformationClass,
            LPVOID TokenInformation, DWORD TokenInformationLength, PDWORD ReturnLength);
        BOOL ConvertSidToStringSidW(PSID Sid, LPWSTR* StringSid);
        BOOL ConvertStringSecurityDescriptorToSecurityDescriptorW(
            LPCWSTR StringSecurityDescriptor, DWORD StringSDRevision,
            PSECURITY_DESCRIPTOR* SecurityDescriptor, PULONG SecurityDescriptorSize);
    }

    private PSECURITY_DESCRIPTOR buildOwnerOnlySecurityDescriptor()
    {
        HANDLE hToken = null;
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &hToken))
            return null;
        scope (exit)
            CloseHandle(hToken);

        DWORD needed = 0;
        GetTokenInformation(hToken, TOKEN_INFORMATION_CLASS.TokenUser, null, 0, &needed);
        if (needed == 0)
            return null;
        auto buf = new ubyte[needed];
        if (!GetTokenInformation(hToken, TOKEN_INFORMATION_CLASS.TokenUser, buf.ptr, needed, &needed))
            return null;
        auto tu = cast(TOKEN_USER*) buf.ptr;
        LPWSTR sidW = null;
        if (!ConvertSidToStringSidW(tu.User.Sid, &sidW) || sidW is null)
            return null;
        scope (exit)
            LocalFree(sidW);

        import core.stdc.wchar_ : wcslen;
        auto sidStr = to!string(sidW[0 .. wcslen(sidW)]);
        auto sddl = "D:(A;;GA;;;" ~ sidStr ~ ")";
        PSECURITY_DESCRIPTOR sd = null;
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.toUTF16z, SDDL_REVISION_1, &sd, null))
            return null;
        return sd;
    }

    private string readLineFromHandle(HANDLE h)
    {
        ubyte[] buf;
        ubyte[4096] tmp;
        while (buf.length < ipcMaxFrameBytes)
        {
            DWORD nread = 0;
            if (!ReadFile(h, tmp.ptr, cast(DWORD) tmp.length, &nread, null) || nread == 0)
                break;
            auto slice = tmp[0 .. nread];
            auto nl = (cast(const(char)[]) slice).indexOf('\n');
            if (nl >= 0)
            {
                buf ~= slice[0 .. nl];
                break;
            }
            buf ~= slice;
        }
        return cast(string) buf.idup;
    }

    private void writeAllHandle(HANDLE h, string data)
    {
        auto bytes = cast(const(ubyte)[]) data;
        size_t sent = 0;
        while (sent < bytes.length)
        {
            DWORD wrote = 0;
            if (!WriteFile(h, bytes.ptr + sent, cast(DWORD)(bytes.length - sent), &wrote, null) || wrote == 0)
                break;
            sent += wrote;
        }
        FlushFileBuffers(h);
    }

    IpcCallResult ipcCall(string ipcPath, string method, JSONValue params, uint connectWaitMs = 150)
    {
        auto start = MonoTime.currTime;
        IpcCallResult res;
        auto wpath = ipcPath.toUTF16z;
        if (!WaitNamedPipeW(wpath, connectWaitMs))
        {
            auto err = GetLastError();
            res.reachable = false;
            res.outcome = "unavailable";
            res.errorCode = "PIPE_UNAVAILABLE";
            res.message = err == ERROR_FILE_NOT_FOUND
                ? "Grok Bot IPC bridge is not running (" ~ ipcPath ~ ")."
                : "Grok Bot IPC bridge is busy or unreachable (win32 error " ~ to!string(err) ~ ").";
            return res;
        }
        HANDLE h = CreateFileW(wpath, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
        if (h == INVALID_HANDLE_VALUE)
        {
            res.reachable = false;
            res.outcome = "unavailable";
            res.errorCode = "PIPE_OPEN_FAILED";
            res.message = "Could not open Grok Bot IPC pipe (" ~ ipcPath ~ ").";
            return res;
        }
        scope (exit)
            CloseHandle(h);

        res.reachable = true;
        JSONValue req;
        req["id"] = randomUUID().toString();
        req["method"] = method;
        req["params"] = params;
        writeAllHandle(h, req.toString() ~ "\n");

        auto rawLine = readLineFromHandle(h).strip;
        res.latencyMs = (MonoTime.currTime - start).total!"msecs";
        if (!rawLine.length)
        {
            res.outcome = method == "sendPrompt" ? "failed" : "unavailable";
            res.delivery = method == "sendPrompt" ? "unknown" : "";
            res.errorCode = "EMPTY_RESPONSE";
            res.message = "Grok Bot IPC bridge closed connection without responding.";
            return res;
        }
        JSONValue parsed;
        try
            parsed = parseJSON(rawLine);
        catch (Exception)
        {
            res.outcome = "failed";
            res.delivery = method == "sendPrompt" ? "unknown" : "";
            res.errorCode = "BAD_RESPONSE";
            res.message = "Invalid JSON response from Grok Bot IPC bridge.";
            return res;
        }
        if ("ok" in parsed && parsed["ok"].type == JSONType.true_)
        {
            res.ok = true;
            res.outcome = "ok";
            if ("result" in parsed)
                res.result = parsed["result"];
            return res;
        }
        if ("error" in parsed && parsed["error"].type == JSONType.object)
        {
            auto e = parsed["error"];
            if ("code" in e && e["code"].type == JSONType.string)
                res.errorCode = e["code"].str;
            if ("outcome" in e && e["outcome"].type == JSONType.string)
                res.outcome = e["outcome"].str;
            else
                res.outcome = "failed";
            if ("delivery" in e && e["delivery"].type == JSONType.string)
                res.delivery = e["delivery"].str;
            if ("message" in e && e["message"].type == JSONType.string)
                res.message = e["message"].str;
        }
        else
        {
            res.outcome = "failed";
            res.message = "Grok Bot IPC bridge returned an error.";
        }
        return res;
    }

    int serveBridge(string ipcPath, GrokBotClient client, long idleTimeoutSeconds = 0)
    {
        auto sd = buildOwnerOnlySecurityDescriptor();
        scope (exit)
            if (sd !is null)
                LocalFree(sd);

        SECURITY_ATTRIBUTES sa;
        sa.nLength = SECURITY_ATTRIBUTES.sizeof;
        sa.lpSecurityDescriptor = sd;
        sa.bInheritHandle = FALSE;

        auto wpath = ipcPath.toUTF16z;
        auto lastActivity = MonoTime.currTime;
        while (true)
        {
            HANDLE hPipe = CreateNamedPipeW(
                wpath,
                PIPE_ACCESS_DUPLEX,
                PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS_FLAG,
                PIPE_UNLIMITED_INSTANCES,
                65536,
                65536,
                0,
                sd !is null ? &sa : null);
            if (hPipe == INVALID_HANDLE_VALUE)
                return 1;

            BOOL connected = ConnectNamedPipe(hPipe, null)
                ? TRUE
                : (GetLastError() == ERROR_PIPE_CONNECTED ? TRUE : FALSE);
            if (!connected)
            {
                CloseHandle(hPipe);
                continue;
            }

            bool shouldStop = false;
            auto line = readLineFromHandle(hPipe).strip;
            if (line.length)
            {
                lastActivity = MonoTime.currTime;
                JSONValue resp;
                try
                {
                    auto req = parseJSON(line);
                    resp = dispatchRequest(req, client, shouldStop);
                }
                catch (Exception exc)
                {
                    resp["ok"] = false;
                    JSONValue e;
                    e["code"] = "BAD_JSON";
                    e["outcome"] = "failed";
                    e["message"] = redactSecrets(exc.msg);
                    resp["error"] = e;
                }
                writeAllHandle(hPipe, resp.toString() ~ "\n");
            }
            DisconnectNamedPipe(hPipe);
            CloseHandle(hPipe);

            if (shouldStop)
                return 0;
            if (idleTimeoutSeconds > 0 && (MonoTime.currTime - lastActivity) >= seconds(idleTimeoutSeconds))
                return 0;
        }
    }
}
else
{
    import core.sys.posix.sys.stat : chmod;
    import std.file : exists, mkdirRecurse, remove;
    import std.path : dirName;
    import std.socket : Socket, SocketType, AddressFamily, UnixAddress;

    IpcCallResult ipcCall(string ipcPath, string method, JSONValue params, uint connectWaitMs = 150)
    {
        auto start = MonoTime.currTime;
        IpcCallResult res;
        if (!exists(ipcPath))
        {
            res.reachable = false;
            res.outcome = "unavailable";
            res.errorCode = "SOCKET_ABSENT";
            res.message = "Grok Bot IPC bridge is not running (" ~ ipcPath ~ ").";
            return res;
        }
        try
        {
            auto sock = new Socket(AddressFamily.UNIX, SocketType.STREAM);
            scope (exit)
                sock.close();
            sock.connect(new UnixAddress(ipcPath));
            res.reachable = true;
            JSONValue req;
            req["id"] = randomUUID().toString();
            req["method"] = method;
            req["params"] = params;
            sock.send(req.toString() ~ "\n");
            char[4096] buf;
            string acc;
            while (acc.length < ipcMaxFrameBytes)
            {
                auto n = sock.receive(buf);
                if (n <= 0)
                    break;
                auto chunk = cast(string) buf[0 .. n];
                auto nl = chunk.indexOf('\n');
                if (nl >= 0)
                {
                    acc ~= chunk[0 .. nl];
                    break;
                }
                acc ~= chunk;
            }
            res.latencyMs = (MonoTime.currTime - start).total!"msecs";
            auto parsed = parseJSON(acc.strip);
            if ("ok" in parsed && parsed["ok"].type == JSONType.true_)
            {
                res.ok = true;
                res.outcome = "ok";
                if ("result" in parsed)
                    res.result = parsed["result"];
                return res;
            }
            auto e = parsed["error"];
            res.errorCode = ("code" in e && e["code"].type == JSONType.string) ? e["code"].str : "";
            res.outcome = ("outcome" in e && e["outcome"].type == JSONType.string) ? e["outcome"].str : "failed";
            res.delivery = ("delivery" in e && e["delivery"].type == JSONType.string) ? e["delivery"].str : "";
            res.message = ("message" in e && e["message"].type == JSONType.string) ? e["message"].str : "IPC error";
            return res;
        }
        catch (Exception exc)
        {
            res.reachable = false;
            res.outcome = "unavailable";
            res.errorCode = "SOCKET_CONNECT_FAILED";
            res.message = exc.msg;
            return res;
        }
    }

    int serveBridge(string ipcPath, GrokBotClient client, long idleTimeoutSeconds = 0)
    {
        import std.string : toStringz;
        auto parent = dirName(ipcPath);
        mkdirRecurse(parent);
        chmod(parent.toStringz, 0x1C0); // 0700
        if (exists(ipcPath))
            remove(ipcPath);
        auto listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);
        scope (exit)
        {
            listener.close();
            if (exists(ipcPath))
                remove(ipcPath);
        }
        listener.bind(new UnixAddress(ipcPath));
        chmod(ipcPath.toStringz, 0x180); // 0600
        listener.listen(8);

        while (true)
        {
            auto conn = listener.accept();
            scope (exit)
                conn.close();
            char[4096] buf;
            string acc;
            while (acc.length < ipcMaxFrameBytes)
            {
                auto n = conn.receive(buf);
                if (n <= 0)
                    break;
                auto chunk = cast(string) buf[0 .. n];
                auto nl = chunk.indexOf('\n');
                if (nl >= 0)
                {
                    acc ~= chunk[0 .. nl];
                    break;
                }
                acc ~= chunk;
            }
            bool shouldStop = false;
            auto req = parseJSON(acc.strip);
            auto resp = dispatchRequest(req, client, shouldStop);
            conn.send(resp.toString() ~ "\n");
            if (shouldStop)
                return 0;
        }
    }
}

/// Runs a local `ipc` door request against the warm Grok Bot IPC bridge.
DoorResult runGrokBotIpcDoor(Door door, DoorRequest request)
{
    DoorResult res;
    res.doorKind = "ipc";
    auto ipcPath = request.ipcPath.length
        ? request.ipcPath
        : defaultGrokBotIpcPath(door.ipcEndpoint.length ? door.ipcEndpoint : "agent-bus-grok-bot");

    JSONValue params = parseJSON(`{}`);
    switch (door.detail)
    {
    case "status":
        break;
    case "listAgents":
        break;
    case "sendPrompt":
        if (!request.chatId.length)
        {
            res.outcome = Outcome.failed;
            res.delivery = "rejected";
            res.message = "Grok Bot send-prompt needs --chat-id <bot-or-group-name-or-id>.";
            return res;
        }
        if (!request.text.length)
        {
            res.outcome = Outcome.failed;
            res.delivery = "rejected";
            res.message = "Grok Bot send-prompt needs --text or --prompt-file.";
            return res;
        }
        params["target"] = request.chatId;
        params["text"] = request.text;
        params["waitReply"] = request.waitReply;
        params["timeoutSeconds"] = request.timeoutSeconds > 0 ? request.timeoutSeconds : 120;
        break;
    case "getTranscriptTail":
        if (!request.chatId.length)
        {
            res.outcome = Outcome.failed;
            res.message = "Grok Bot read-thread needs --chat-id <bot-or-group-name-or-id>.";
            return res;
        }
        params["target"] = request.chatId;
        params["limit"] = request.limit > 0 ? request.limit : 40;
        if (request.afterEntryId.length)
            params["after"] = request.afterEntryId;
        break;
    case "getThread":
        if (!request.chatId.length || !request.threadRootId.length)
        {
            res.outcome = Outcome.failed;
            res.message = "Grok Bot get-thread needs --chat-id and --after root id.";
            return res;
        }
        params["target"] = request.chatId;
        params["rootId"] = request.threadRootId;
        break;
    default:
        res.outcome = Outcome.unavailable;
        res.message = "Unknown IPC method '" ~ door.detail ~ "'.";
        return res;
    }

    auto call = ipcCall(ipcPath, door.detail, params);
    res.latencyMs = call.latencyMs;
    res.delivery = call.delivery;
    if (!call.ok)
    {
        switch (call.outcome)
        {
        case "unavailable":
            res.outcome = Outcome.unavailable;
            break;
        case "auth":
            res.outcome = Outcome.auth;
            break;
        case "quota":
            res.outcome = Outcome.quota;
            break;
        default:
            res.outcome = Outcome.failed;
            break;
        }
        res.message = call.message;
        return res;
    }

    res.outcome = Outcome.ok;
    res.exitCode = 0;
    if (call.result.type == JSONType.object)
    {
        if ("targetId" in call.result && call.result["targetId"].type == JSONType.string)
            res.sessionId = call.result["targetId"].str;
        if ("delivery" in call.result && call.result["delivery"].type == JSONType.string)
            res.delivery = call.result["delivery"].str;
        if ("messageId" in call.result && call.result["messageId"].type == JSONType.string)
            res.messageId = call.result["messageId"].str;
        if (door.detail == "sendPrompt" && "replyText" in call.result && call.result["replyText"].type == JSONType.string)
        {
            res.text = call.result["replyText"].str;
            return res;
        }
    }
    res.text = call.result.toPrettyString(JSONOptions.doNotEscapeSlashes);
    if (door.detail == "sendPrompt" && res.delivery != "accepted")
    {
        res.outcome = Outcome.failed;
        res.exitCode = 1;
        res.message = "sendPrompt returned without a confirmed messageId (delivery unknown).";
    }
    return res;
}

unittest
{
    import core.thread : Thread;
    import std.process : environment;
    import agentbus.grokbot_gateway : HttpResponse;

    // Nonexistent pipe fails fast as unavailable.
    auto missing = ipcCall(defaultGrokBotIpcPath("agent-bus-missing-" ~ randomUUID().toString()),
        "ping", parseJSON(`{}`), 50);
    assert(!missing.reachable && missing.outcome == "unavailable");

    // Full round-trip over a real Named Pipe (Windows) / Unix socket (POSIX).
    auto prevTest = environment.get("AGENT_BUS_GROK_BOT_TEST", "");
    auto prevUrl = environment.get("GROK_BOT_GATEWAY_URL", "");
    auto prevTok = environment.get("GROK_BOT_GATEWAY_TOKEN", "");
    scope (exit)
    {
        if (prevTest.length) environment["AGENT_BUS_GROK_BOT_TEST"] = prevTest; else environment.remove("AGENT_BUS_GROK_BOT_TEST");
        if (prevUrl.length) environment["GROK_BOT_GATEWAY_URL"] = prevUrl; else environment.remove("GROK_BOT_GATEWAY_URL");
        if (prevTok.length) environment["GROK_BOT_GATEWAY_TOKEN"] = prevTok; else environment.remove("GROK_BOT_GATEWAY_TOKEN");
    }
    environment["AGENT_BUS_GROK_BOT_TEST"] = "1";
    environment["GROK_BOT_GATEWAY_URL"] = "http://127.0.0.1:49998";
    environment["GROK_BOT_GATEWAY_TOKEN"] = "tok-ipc";

    auto mockClient = new GrokBotClient("", (string url, const(string[string]) hdrs, string body, long timeoutMs) {
        HttpResponse r;
        r.status = 200;
        if (url.indexOf("/api/listAgents") >= 0)
            r.body = `{"agents":[{"id":"b1","name":"General","title":"General","isGroup":false}]}`;
        else if (url.indexOf("/api/sendPrompt") >= 0)
            r.body = `{"messageId":"m-42"}`;
        return r;
    });

    auto testPipe = defaultGrokBotIpcPath("agent-bus-test-" ~ randomUUID().toString()[0 .. 8]);
    int serverExit = -1;
    auto srv = new Thread(() { serverExit = serveBridge(testPipe, mockClient, 10); });
    srv.start();
    // Brief wait for pipe/socket bind.
    import core.thread : msecs;
    Thread.sleep(msecs(60));

    auto ping = ipcCall(testPipe, "ping", parseJSON(`{}`), 500);
    assert(ping.ok && ping.result["pong"].type == JSONType.true_);

    Door d;
    d.kind = "ipc";
    d.detail = "listAgents";
    DoorRequest req;
    req.ipcPath = testPipe;
    auto listed = runGrokBotIpcDoor(d, req);
    assert(listed.outcome == Outcome.ok && listed.text.indexOf("General") >= 0);

    d.detail = "sendPrompt";
    req.chatId = "General";
    req.text = "hi over ipc";
    auto sent = runGrokBotIpcDoor(d, req);
    assert(sent.outcome == Outcome.ok && sent.delivery == "accepted" && sent.messageId == "m-42");

    auto stop = ipcCall(testPipe, "shutdown", parseJSON(`{}`), 500);
    assert(stop.ok);
    srv.join();
    assert(serverExit == 0);
}
