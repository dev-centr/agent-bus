module agentbus.antigravity_ipc;

// Native local IPC bridge for the Google Antigravity App sidecar (`agentapi`).
//
// Antigravity's `agentapi` CLI shim talks to the App's local Language Server
// using environment variables (`ANTIGRAVITY_LS_ADDRESS` and
// `ANTIGRAVITY_CSRF_TOKEN`) that are only injected into Antigravity-managed
// child processes such as sidecars. Running `agent-bus antigravity-bridge serve`
// as an official `"command"` sidecar exposes an owner-only local Named Pipe
// (Windows) or `0600` Unix socket (POSIX) so external tools (such as
// `pkgpublish`, `quota-resume`, or `deliver-email`) can create and message
// visible threads inside the Antigravity App via `agentapi`.

import core.sync.mutex : Mutex;
import core.thread : msecs, Thread;
import core.time : MonoTime, seconds;
import std.algorithm : canFind;
import std.conv : to;
import std.datetime : Clock;
import std.file : exists, mkdirRecurse, readText, rename, write;
import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.process : Config, environment, execute, spawnProcess;
import std.regex : matchFirst, regex;
import std.stdio : File;
import std.string : indexOf, splitLines, startsWith, strip, toLower;
import std.uuid : randomUUID;

import agentbus.doors : Door;
import agentbus.execute : DoorRequest, DoorResult, Outcome, looksLikeQuota;
import agentbus.grokbot_session : redactSecrets;

enum size_t antigravityIpcMaxFrameBytes = 2 * 1024 * 1024;

struct AgentApiExecResult
{
    int status;
    string output;
}

alias AgentApiRunner = AgentApiExecResult delegate(string[] argv);
alias AppLauncher = bool delegate();

struct QueuedAntigravityItem
{
    string id;
    string method;
    JSONValue params;
    string enqueuedAt;
    int attempts;
    string lastError;
}

struct DrainSummary
{
    size_t attempted;
    size_t delivered;
    size_t remaining;
    string[] errors;
}

private __gshared Mutex g_queueMutex;

shared static this()
{
    g_queueMutex = new Mutex();
}

string defaultAntigravityQueuePath()
{
    auto fromEnv = environment.get("AGENT_BUS_ANTIGRAVITY_QUEUE", "").strip;
    if (fromEnv.length)
        return fromEnv;
    version (Windows)
    {
        auto localApp = environment.get("LOCALAPPDATA", "").strip;
        if (localApp.length)
            return buildPath(localApp, "DevCentr", "AgentBus", "antigravity-queue.json");
        auto up = environment.get("USERPROFILE", ".").strip;
        return buildPath(up.length ? up : ".", "AppData", "Local", "DevCentr", "AgentBus", "antigravity-queue.json");
    }
    else
    {
        auto xdg = environment.get("XDG_STATE_HOME", "").strip;
        if (xdg.length)
            return buildPath(xdg, "agent-bus", "antigravity-queue.json");
        auto home = environment.get("HOME", ".").strip;
        return buildPath(home.length ? home : ".", ".local", "state", "agent-bus", "antigravity-queue.json");
    }
}

private QueuedAntigravityItem[] loadAntigravityQueueUnlocked(string path)
{
    if (!exists(path))
        return [];
    try
    {
        auto root = parseJSON(readText(path));
        if (root.type != JSONType.array)
            return [];
        QueuedAntigravityItem[] items;
        foreach (el; root.array)
        {
            if (el.type != JSONType.object)
                continue;
            QueuedAntigravityItem it;
            it.id = extractStringField(el, "id");
            it.method = extractStringField(el, "method");
            it.enqueuedAt = extractStringField(el, "enqueuedAt");
            it.lastError = extractStringField(el, "lastError");
            if (auto p = "params" in el)
                it.params = *p;
            else
                it.params = parseJSON(`{}`);
            if (auto a = "attempts" in el)
            {
                if (a.type == JSONType.integer)
                    it.attempts = cast(int) a.integer;
                else if (a.type == JSONType.uinteger)
                    it.attempts = cast(int) a.uinteger;
            }
            if (it.id.length && it.method.length)
                items ~= it;
        }
        return items;
    }
    catch (Exception)
    {
        return [];
    }
}

private void saveAntigravityQueueUnlocked(QueuedAntigravityItem[] items, string path)
{
    auto parent = dirName(path);
    if (parent.length && !exists(parent))
        mkdirRecurse(parent);
    JSONValue arr = JSONValue(JSONValue[].init);
    foreach (it; items)
    {
        JSONValue o = JSONValue.emptyObject;
        o["id"] = it.id;
        o["method"] = it.method;
        o["params"] = it.params;
        o["enqueuedAt"] = it.enqueuedAt;
        o["attempts"] = it.attempts;
        if (it.lastError.length)
            o["lastError"] = redactSecrets(it.lastError);
        arr.array ~= o;
    }
    auto tmpPath = path ~ ".tmp." ~ randomUUID().toString()[0 .. 8];
    write(tmpPath, arr.toPrettyString(JSONOptions.doNotEscapeSlashes) ~ "\n");
    rename(tmpPath, path);
}

QueuedAntigravityItem[] loadAntigravityQueue(string queuePath = "")
{
    auto path = queuePath.length ? queuePath : defaultAntigravityQueuePath();
    synchronized (g_queueMutex)
        return loadAntigravityQueueUnlocked(path);
}

void saveAntigravityQueue(QueuedAntigravityItem[] items, string queuePath = "")
{
    auto path = queuePath.length ? queuePath : defaultAntigravityQueuePath();
    synchronized (g_queueMutex)
        saveAntigravityQueueUnlocked(items, path);
}

string enqueueAntigravityMessage(string method, JSONValue params, string queuePath = "")
{
    auto path = queuePath.length ? queuePath : defaultAntigravityQueuePath();
    QueuedAntigravityItem it;
    it.id = randomUUID().toString();
    it.method = method;
    it.params = params;
    it.enqueuedAt = Clock.currTime().toISOExtString();
    it.attempts = 0;
    synchronized (g_queueMutex)
    {
        auto items = loadAntigravityQueueUnlocked(path);
        items ~= it;
        saveAntigravityQueueUnlocked(items, path);
    }
    return it.id;
}

JSONValue queueItemToJson(const ref QueuedAntigravityItem it)
{
    JSONValue o = JSONValue.emptyObject;
    o["id"] = it.id;
    o["method"] = it.method;
    o["params"] = it.params;
    o["enqueuedAt"] = it.enqueuedAt;
    o["attempts"] = it.attempts;
    if (it.lastError.length)
        o["lastError"] = redactSecrets(it.lastError);
    return o;
}

JSONValue drainSummaryToJson(const ref DrainSummary s)
{
    JSONValue o = JSONValue.emptyObject;
    o["attempted"] = cast(long) s.attempted;
    o["delivered"] = cast(long) s.delivered;
    o["remaining"] = cast(long) s.remaining;
    JSONValue errs = JSONValue(JSONValue[].init);
    foreach (e; s.errors)
        errs.array ~= JSONValue(redactSecrets(e));
    o["errors"] = errs;
    return o;
}

string findAntigravityAppExe()
{
    auto fromEnv = environment.get("AGENT_BUS_ANTIGRAVITY_APP_EXE", "").strip;
    if (fromEnv.length)
        return fromEnv;

    version (Windows)
    {
        auto localApp = environment.get("LOCALAPPDATA", "").strip;
        if (localApp.length)
        {
            auto cand = buildPath(localApp, "Programs", "Antigravity", "Antigravity.exe");
            if (exists(cand))
                return cand;
        }
        return "";
    }
    else version (OSX)
    {
        if (exists("/Applications/Antigravity.app"))
            return "/Applications/Antigravity.app";
        return "";
    }
    else
    {
        return findOnPath("antigravity");
    }
}

bool isAntigravityAppRunning()
{
    version (Windows)
    {
        try
        {
            auto r = execute(["tasklist", "/FI", "IMAGENAME eq Antigravity.exe", "/NH"], null, Config.suppressConsole);
            return r.status == 0 && r.output.toLower.indexOf("antigravity.exe") >= 0;
        }
        catch (Exception)
        {
            return false;
        }
    }
    else
    {
        try
        {
            auto r = execute(["pgrep", "-f", "Antigravity"], null, Config.suppressConsole);
            return r.status == 0 && r.output.strip.length > 0;
        }
        catch (Exception)
        {
            return false;
        }
    }
}

bool launchAntigravityApp()
{
    if (isAntigravityAppRunning())
        return true;
    auto appExe = findAntigravityAppExe();
    if (!appExe.length)
        return false;
    try
    {
        version (Windows)
        {
            auto inFile = File("NUL", "rb");
            auto outFile = File("NUL", "wb");
            spawnProcess([appExe], inFile, outFile, outFile, null, Config.suppressConsole | Config.detached);
            return true;
        }
        else version (OSX)
        {
            auto inFile = File("/dev/null", "rb");
            auto outFile = File("/dev/null", "wb");
            spawnProcess(["open", "-a", appExe], inFile, outFile, outFile, null, Config.detached);
            return true;
        }
        else
        {
            auto inFile = File("/dev/null", "rb");
            auto outFile = File("/dev/null", "wb");
            spawnProcess([appExe], inFile, outFile, outFile, null, Config.detached);
            return true;
        }
    }
    catch (Exception)
    {
        return false;
    }
}

bool waitForBridgeReady(string ipcPath, long timeoutSeconds = 20)
{
    auto deadline = MonoTime.currTime + seconds(timeoutSeconds > 0 ? timeoutSeconds : 1);
    while (MonoTime.currTime < deadline)
    {
        auto ping = antigravityIpcCall(ipcPath, "ping", parseJSON(`{}`), 250);
        if (ping.ok)
            return true;
        Thread.sleep(msecs(500));
    }
    auto last = antigravityIpcCall(ipcPath, "ping", parseJSON(`{}`), 250);
    return last.ok;
}

DrainSummary drainAntigravityQueue(string queuePath = "", AgentApiRunner runner = null)
{
    auto path = queuePath.length ? queuePath : defaultAntigravityQueuePath();
    DrainSummary summary;
    synchronized (g_queueMutex)
    {
        auto items = loadAntigravityQueueUnlocked(path);
        if (!items.length)
            return summary;
        QueuedAntigravityItem[] remaining;
        foreach (it; items)
        {
            summary.attempted++;
            JSONValue req = JSONValue.emptyObject;
            req["id"] = it.id;
            req["method"] = it.method;
            req["params"] = it.params;
            bool ignoredStop;
            auto resp = dispatchAntigravityRequest(req, runner, ignoredStop, path);
            if ("ok" in resp && resp["ok"].type == JSONType.true_)
            {
                summary.delivered++;
            }
            else
            {
                it.attempts++;
                string msg = "dispatch failed";
                if ("error" in resp && resp["error"].type == JSONType.object)
                {
                    auto m = extractStringField(resp["error"], "message");
                    if (m.length)
                        msg = m;
                }
                it.lastError = redactSecrets(msg);
                summary.errors ~= it.id ~ ": " ~ it.lastError;
                remaining ~= it;
            }
        }
        summary.remaining = remaining.length;
        saveAntigravityQueueUnlocked(remaining, path);
    }
    return summary;
}

struct AntigravityIpcCallResult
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

private string sanitizeToken(string raw)
{
    char[] outBuf;
    foreach (ch; raw)
        if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
            || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_')
            outBuf ~= ch;
    return outBuf.length ? cast(string) outBuf.idup : "local";
}

string defaultAntigravityIpcPath(string logicalName = "agent-bus-antigravity")
{
    auto fromEnv = environment.get("AGENT_BUS_ANTIGRAVITY_IPC", "").strip;
    if (fromEnv.length)
        return fromEnv;
    auto base = sanitizeToken(logicalName.length ? logicalName : "agent-bus-antigravity");
    version (Windows)
    {
        auto user = sanitizeToken(environment.get("USERNAME", "local"));
        return `\\.\pipe\` ~ base ~ "-" ~ user;
    }
    else
    {
        auto rt = environment.get("XDG_RUNTIME_DIR", "").strip;
        if (rt.length)
            return buildPath(rt, "agent-bus", base ~ ".sock");
        return buildPath(environment.get("HOME", "."), ".local", "state", "agent-bus", base ~ ".sock");
    }
}

string defaultAntigravitySidecarsDir()
{
    version (Windows)
    {
        auto up = environment.get("USERPROFILE", "").strip;
        if (up.length)
            return buildPath(up, ".gemini", "config", "sidecars");
    }
    auto home = environment.get("HOME", ".").strip;
    return buildPath(home.length ? home : ".", ".gemini", "config", "sidecars");
}

/// Extracts the quoted executable path from Antigravity's `agentapi.bat` shim
/// (for example `"C:\...\language_server.exe" agentapi %*`) so we can invoke
/// the binary directly via `CreateProcess` without `cmd.exe` mangling newlines,
/// quotes, or `%`/`&` characters.
string parseAgentApiBatTarget(string batContent)
{
    foreach (rawLine; batContent.splitLines)
    {
        auto line = rawLine.strip;
        if (!line.length)
            continue;
        auto low = line.toLower;
        if (low.startsWith("@echo") || low.startsWith("echo ") || low.startsWith("rem ") || low.startsWith("::"))
            continue;
        if (line[0] == '"')
        {
            auto close = line.indexOf('"', 1);
            if (close > 1)
                return line[1 .. close].strip;
        }
        auto sp = line.indexOf(' ');
        auto tok = sp > 0 ? line[0 .. sp] : line;
        if (tok.length && tok.toLower.indexOf(".exe") >= 0)
            return tok.strip;
    }
    return "";
}

private string findOnPath(string name)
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

/// Resolves the `agentapi` command vector. On Windows, prefers invoking
/// `language_server.exe agentapi` directly rather than going through `agentapi.bat`.
string[] resolveAgentApiArgv()
{
    auto fromEnv = environment.get("AGENT_BUS_AGENTAPI_BIN", "").strip;
    if (fromEnv.length)
        return [fromEnv];

    version (Windows)
    {
        string[] batCandidates;
        auto onPath = findOnPath("agentapi.bat");
        if (onPath.length)
            batCandidates ~= onPath;
        auto up = environment.get("USERPROFILE", "").strip;
        if (up.length)
            batCandidates ~= buildPath(up, ".gemini", "antigravity", "bin", "agentapi.bat");

        foreach (bat; batCandidates)
        {
            if (!exists(bat))
                continue;
            try
            {
                auto target = parseAgentApiBatTarget(readText(bat));
                if (target.length && exists(target))
                    return [target, "agentapi"];
            }
            catch (Exception)
            {
            }
        }

        auto localApp = environment.get("LOCALAPPDATA", "").strip;
        if (localApp.length)
        {
            auto lsExe = buildPath(localApp, "Programs", "Antigravity", "resources", "bin", "language_server.exe");
            if (exists(lsExe))
                return [lsExe, "agentapi"];
        }

        auto exeOnPath = findOnPath("agentapi.exe");
        if (exeOnPath.length)
            return [exeOnPath];
    }
    else
    {
        auto onPath = findOnPath("agentapi");
        if (onPath.length)
            return [onPath];
        auto home = environment.get("HOME", "").strip;
        if (home.length)
        {
            auto cand = buildPath(home, ".gemini", "antigravity", "bin", "agentapi");
            if (exists(cand))
                return [cand];
        }
    }
    return [];
}

private AgentApiExecResult defaultAgentApiRunner(string[] argv)
{
    AgentApiExecResult res;
    try
    {
        auto r = execute(argv, null, Config.suppressConsole);
        res.status = r.status;
        res.output = r.output;
    }
    catch (Exception exc)
    {
        res.status = -1;
        res.output = exc.msg;
    }
    return res;
}

private string extractStringField(JSONValue obj, string key)
{
    if (obj.type != JSONType.object)
        return "";
    if (auto p = key in obj)
        if (p.type == JSONType.string)
            return p.str.strip;
    return "";
}

/// Extracts a conversation ID from `agentapi` output (JSON fields or UUID fallback).
string extractConversationId(string output)
{
    auto trimmed = output.strip;
    if (!trimmed.length)
        return "";
    try
    {
        auto j = parseJSON(trimmed);
        if (j.type == JSONType.object)
        {
            foreach (k; ["conversationId", "conversation_id", "id"])
            {
                auto v = extractStringField(j, k);
                if (v.length)
                    return v;
            }
            if (auto conv = "conversation" in j)
            {
                foreach (k; ["id", "conversationId", "conversation_id"])
                {
                    auto v = extractStringField(*conv, k);
                    if (v.length)
                        return v;
                }
            }
            if (auto resp = "response" in j)
            {
                foreach (k; ["conversationId", "conversation_id", "id"])
                {
                    auto v = extractStringField(*resp, k);
                    if (v.length)
                        return v;
                }
                if (auto conv2 = "conversation" in *resp)
                {
                    auto v = extractStringField(*conv2, "id");
                    if (v.length)
                        return v;
                }
            }
        }
    }
    catch (Exception)
    {
    }
    auto uuidPat = regex(`[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}`);
    auto hit = matchFirst(trimmed, uuidPat);
    if (!hit.empty)
        return hit[0];
    return "";
}

private string classifyAgentApiError(string output)
{
    if (looksLikeQuota(output))
        return "quota";
    auto low = output.toLower;
    if (low.indexOf("unauthenticated") >= 0 || low.indexOf("unauthorized") >= 0
        || low.indexOf("csrf") >= 0 || low.indexOf("not logged in") >= 0
        || low.indexOf("authentication") >= 0)
        return "auth";
    if (low.indexOf("connection refused") >= 0 || low.indexOf("antigravity_ls_address") >= 0
        || low.indexOf("not set") >= 0 || low.indexOf("no such file") >= 0
        || low.indexOf("cannot find the file") >= 0)
        return "unavailable";
    return "failed";
}

/// Dispatches one NDJSON request against `agentapi`. Never logs or returns secret values.
JSONValue dispatchAntigravityRequest(JSONValue req, AgentApiRunner runner, out bool shouldStop, string queuePath = "")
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

    bool paramBool(string key, bool fallback)
    {
        if (key in params)
        {
            if (params[key].type == JSONType.true_)
                return true;
            if (params[key].type == JSONType.false_)
                return false;
        }
        return fallback;
    }

    const bool hasLsAddress = environment.get("ANTIGRAVITY_LS_ADDRESS", "").strip.length > 0;
    const bool hasCsrfToken = environment.get("ANTIGRAVITY_CSRF_TOKEN", "").strip.length > 0;
    const string sidecarId = environment.get("ANTIGRAVITY_SIDECAR_ID", "").strip;
    const string dataDir = environment.get("ANTIGRAVITY_EXECUTABLE_DATA_DIR", "").strip;

    AgentApiRunner execFn = runner !is null
        ? runner
        : (string[] argv) => defaultAgentApiRunner(argv);

    try
    {
        JSONValue result;
        switch (method)
        {
        case "ping":
            result["pong"] = true;
            result["hasLsAddress"] = hasLsAddress;
            result["hasCsrfToken"] = hasCsrfToken;
            result["sidecarId"] = sidecarId;
            break;
        case "shutdown":
            result["stopping"] = true;
            shouldStop = true;
            break;
        case "status":
            auto baseArgv = resolveAgentApiArgv();
            JSONValue argvJson = JSONValue(JSONValue[].init);
            foreach (a; baseArgv)
                argvJson.array ~= JSONValue(a);
            result["ok"] = true;
            result["agentApiArgv"] = argvJson;
            result["hasLsAddress"] = hasLsAddress;
            result["hasCsrfToken"] = hasCsrfToken;
            result["sidecarId"] = sidecarId;
            result["dataDir"] = dataDir;
            result["queuePath"] = queuePath.length ? queuePath : defaultAntigravityQueuePath();
            result["queueCount"] = cast(long) loadAntigravityQueue(queuePath).length;
            break;
        case "drainQueue":
            auto drained = drainAntigravityQueue(queuePath, runner);
            result = drainSummaryToJson(drained);
            break;
        case "newConversation":
            auto text = paramStr("text");
            if (!text.length)
                return makeErr("MISSING_TEXT", "failed", "newConversation needs text.", "rejected");
            auto baseArgv = runner !is null ? ["agentapi"] : resolveAgentApiArgv();
            if (!baseArgv.length)
                return makeErr("AGENTAPI_NOT_FOUND", "unavailable", "Could not locate agentapi or language_server executable.");
            string[] argv = baseArgv ~ ["new-conversation"];
            auto model = paramStr("model").strip;
            auto title = paramStr("title").strip;
            auto profile = paramStr("profile").strip;
            if (model.length)
                argv ~= "--model=" ~ model;
            if (title.length)
                argv ~= "--title=" ~ title;
            if (profile.length)
                argv ~= "--profile=" ~ profile;
            argv ~= "--";
            argv ~= text;

            auto run = execFn(argv);
            if (run.status != 0)
            {
                auto outCls = classifyAgentApiError(run.output);
                return makeErr("AGENTAPI_ERROR", outCls,
                    run.output.strip.length ? run.output.strip : ("agentapi exited with status " ~ to!string(run.status)),
                    "rejected");
            }
            auto convId = extractConversationId(run.output);
            result["delivery"] = "accepted";
            result["conversationId"] = convId;
            result["rawOutput"] = run.output;
            break;
        case "sendMessage":
            auto convId = paramStr("conversationId").strip;
            auto text = paramStr("text");
            if (!convId.length)
                return makeErr("MISSING_CONVERSATION_ID", "failed", "sendMessage needs conversationId.", "rejected");
            if (!text.length)
                return makeErr("MISSING_TEXT", "failed", "sendMessage needs text.", "rejected");
            auto baseArgv = runner !is null ? ["agentapi"] : resolveAgentApiArgv();
            if (!baseArgv.length)
                return makeErr("AGENTAPI_NOT_FOUND", "unavailable", "Could not locate agentapi or language_server executable.");
            string[] argv = baseArgv ~ ["send-message"];
            auto title = paramStr("title").strip;
            auto model = paramStr("model").strip;
            auto asUser = paramBool("asUser", true);
            if (title.length)
                argv ~= "--title=" ~ title;
            if (asUser)
            {
                argv ~= "--as-user";
                if (model.length)
                    argv ~= "--model=" ~ model;
            }
            argv ~= "--";
            argv ~= convId;
            argv ~= text;

            auto run = execFn(argv);
            if (run.status != 0)
            {
                auto outCls = classifyAgentApiError(run.output);
                return makeErr("AGENTAPI_ERROR", outCls,
                    run.output.strip.length ? run.output.strip : ("agentapi exited with status " ~ to!string(run.status)),
                    "rejected");
            }
            result["delivery"] = "accepted";
            result["conversationId"] = convId;
            result["rawOutput"] = run.output;
            break;
        case "getConversationMetadata":
            auto convId = paramStr("conversationId").strip;
            if (!convId.length)
                return makeErr("MISSING_CONVERSATION_ID", "failed", "getConversationMetadata needs conversationId.", "rejected");
            auto baseArgv = runner !is null ? ["agentapi"] : resolveAgentApiArgv();
            if (!baseArgv.length)
                return makeErr("AGENTAPI_NOT_FOUND", "unavailable", "Could not locate agentapi or language_server executable.");
            string[] argv = baseArgv ~ ["get-conversation-metadata", convId];
            auto run = execFn(argv);
            if (run.status != 0)
            {
                auto outCls = classifyAgentApiError(run.output);
                return makeErr("AGENTAPI_ERROR", outCls,
                    run.output.strip.length ? run.output.strip : ("agentapi exited with status " ~ to!string(run.status)));
            }
            auto trimmed = run.output.strip;
            try
            {
                result = parseJSON(trimmed);
            }
            catch (Exception)
            {
                result["rawOutput"] = run.output;
            }
            break;
        default:
            return makeErr("UNKNOWN_METHOD", "unavailable", "Unknown Antigravity IPC method '" ~ method ~ "'.");
        }
        resp["ok"] = true;
        resp["result"] = result;
        resp["latencyMs"] = (MonoTime.currTime - start).total!"msecs";
        return resp;
    }
    catch (Exception exc)
    {
        return makeErr("INTERNAL_ERROR", "failed", exc.msg);
    }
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
        while (buf.length < antigravityIpcMaxFrameBytes)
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

    AntigravityIpcCallResult antigravityIpcCall(string ipcPath, string method, JSONValue params, uint connectWaitMs = 200)
    {
        auto start = MonoTime.currTime;
        AntigravityIpcCallResult res;
        auto wpath = ipcPath.toUTF16z;
        if (!WaitNamedPipeW(wpath, connectWaitMs))
        {
            auto err = GetLastError();
            res.reachable = false;
            res.outcome = "unavailable";
            res.errorCode = "PIPE_UNAVAILABLE";
            res.message = err == ERROR_FILE_NOT_FOUND
                ? "Antigravity sidecar bridge is not running (" ~ ipcPath ~ ")."
                : "Antigravity sidecar bridge is busy or unreachable (win32 error " ~ to!string(err) ~ ").";
            return res;
        }
        HANDLE h = CreateFileW(wpath, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
        if (h == INVALID_HANDLE_VALUE)
        {
            res.reachable = false;
            res.outcome = "unavailable";
            res.errorCode = "PIPE_OPEN_FAILED";
            res.message = "Could not open Antigravity sidecar bridge pipe (" ~ ipcPath ~ ").";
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
        const bool isMutating = (method == "newConversation" || method == "sendMessage");
        if (!rawLine.length)
        {
            res.outcome = isMutating ? "failed" : "unavailable";
            res.delivery = isMutating ? "unknown" : "";
            res.errorCode = "EMPTY_RESPONSE";
            res.message = "Antigravity sidecar bridge closed connection without responding.";
            return res;
        }
        JSONValue parsed;
        try
            parsed = parseJSON(rawLine);
        catch (Exception)
        {
            res.outcome = "failed";
            res.delivery = isMutating ? "unknown" : "";
            res.errorCode = "BAD_RESPONSE";
            res.message = "Invalid JSON response from Antigravity sidecar bridge.";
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
            res.message = "Antigravity sidecar bridge returned an error.";
        }
        return res;
    }

    private void spawnStartupDrain(string queuePath, AgentApiRunner runner)
    {
        auto qPath = queuePath.length ? queuePath : defaultAntigravityQueuePath();
        if (!loadAntigravityQueue(qPath).length)
            return;
        auto drainer = new Thread(() {
            Thread.sleep(msecs(150));
            drainAntigravityQueue(qPath, runner);
        });
        drainer.isDaemon = true;
        drainer.start();
    }

    int serveAntigravityBridge(string ipcPath, long idleTimeoutSeconds = 0, AgentApiRunner runner = null, string queuePath = "")
    {
        auto sd = buildOwnerOnlySecurityDescriptor();
        scope (exit)
            if (sd !is null)
                LocalFree(sd);

        SECURITY_ATTRIBUTES sa;
        sa.nLength = SECURITY_ATTRIBUTES.sizeof;
        sa.lpSecurityDescriptor = sd;
        sa.bInheritHandle = FALSE;

        spawnStartupDrain(queuePath, runner);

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
                    resp = dispatchAntigravityRequest(req, runner, shouldStop, queuePath);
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
    import std.file : remove;
    import std.socket : Socket, SocketType, AddressFamily, UnixAddress;

    AntigravityIpcCallResult antigravityIpcCall(string ipcPath, string method, JSONValue params, uint connectWaitMs = 200)
    {
        auto start = MonoTime.currTime;
        AntigravityIpcCallResult res;
        if (!exists(ipcPath))
        {
            res.reachable = false;
            res.outcome = "unavailable";
            res.errorCode = "SOCKET_ABSENT";
            res.message = "Antigravity sidecar bridge is not running (" ~ ipcPath ~ ").";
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
            while (acc.length < antigravityIpcMaxFrameBytes)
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

    int serveAntigravityBridge(string ipcPath, long idleTimeoutSeconds = 0, AgentApiRunner runner = null, string queuePath = "")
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

        auto qPath = queuePath.length ? queuePath : defaultAntigravityQueuePath();
        if (loadAntigravityQueue(qPath).length)
        {
            auto drainer = new Thread(() {
                Thread.sleep(msecs(150));
                drainAntigravityQueue(qPath, runner);
            });
            drainer.isDaemon = true;
            drainer.start();
        }

        while (true)
        {
            auto conn = listener.accept();
            scope (exit)
                conn.close();
            char[4096] buf;
            string acc;
            while (acc.length < antigravityIpcMaxFrameBytes)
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
            auto resp = dispatchAntigravityRequest(req, runner, shouldStop, queuePath);
            conn.send(resp.toString() ~ "\n");
            if (shouldStop)
                return 0;
        }
    }
}

/// Runs a local `ipc` door request against the Antigravity sidecar bridge.
///
/// Option 1 fallback policy for mutating operations (`newConversation` / `sendMessage`):
/// when the bridge pipe is unreachable, attempts to launch the Antigravity App and
/// wait briefly for the sidecar pipe; if still unreachable, persists the request to
/// `antigravity-queue.json` so it drains automatically when `Agent Bus Bridge` starts.
DoorResult runAntigravityIpcDoor(
    Door door,
    DoorRequest request,
    AppLauncher launcher = null,
    string queuePathOverride = "",
    long launchWaitOverride = -1
)
{
    DoorResult res;
    res.doorKind = "ipc";
    auto ipcPath = request.ipcPath.length
        ? request.ipcPath
        : defaultAntigravityIpcPath(door.ipcEndpoint.length ? door.ipcEndpoint : "agent-bus-antigravity");

    JSONValue params = parseJSON(`{}`);
    switch (door.detail)
    {
    case "status":
        break;
    case "newConversation":
        if (!request.text.length)
        {
            res.outcome = Outcome.failed;
            res.delivery = "rejected";
            res.message = "Antigravity new-conversation needs --text or --prompt-file.";
            return res;
        }
        params["text"] = request.text;
        if (request.title.length)
            params["title"] = request.title;
        if (request.model.length)
            params["model"] = request.model;
        break;
    case "sendMessage":
        if (!request.chatId.length)
        {
            res.outcome = Outcome.failed;
            res.delivery = "rejected";
            res.message = "Antigravity send-message needs --chat-id <conversation-id>.";
            return res;
        }
        if (!request.text.length)
        {
            res.outcome = Outcome.failed;
            res.delivery = "rejected";
            res.message = "Antigravity send-message needs --text or --prompt-file.";
            return res;
        }
        params["conversationId"] = request.chatId;
        params["text"] = request.text;
        params["asUser"] = true;
        if (request.title.length)
            params["title"] = request.title;
        if (request.model.length)
            params["model"] = request.model;
        break;
    case "getConversationMetadata":
        if (!request.chatId.length)
        {
            res.outcome = Outcome.failed;
            res.message = "Antigravity get-conversation needs --chat-id <conversation-id>.";
            return res;
        }
        params["conversationId"] = request.chatId;
        break;
    default:
        res.outcome = Outcome.unavailable;
        res.message = "Unknown Antigravity IPC method '" ~ door.detail ~ "'.";
        return res;
    }

    auto call = antigravityIpcCall(ipcPath, door.detail, params);
    const bool isMutating = (door.detail == "newConversation" || door.detail == "sendMessage");
    if (!call.reachable && isMutating)
    {
        const bool allowLaunch = environment.get("AGENT_BUS_ANTIGRAVITY_NO_AUTO_LAUNCH", "").strip != "1";
        long waitSec = 20;
        if (launchWaitOverride >= 0)
        {
            waitSec = launchWaitOverride;
        }
        else
        {
            auto envWait = environment.get("AGENT_BUS_ANTIGRAVITY_LAUNCH_WAIT_SECONDS", "").strip;
            if (envWait.length)
            {
                try
                {
                    auto parsed = to!long(envWait);
                    if (parsed >= 0)
                        waitSec = parsed;
                }
                catch (Exception)
                {
                }
            }
        }

        if (allowLaunch || launcher !is null)
        {
            bool launched = launcher !is null ? launcher() : launchAntigravityApp();
            if (launched && waitSec > 0 && waitForBridgeReady(ipcPath, waitSec))
                call = antigravityIpcCall(ipcPath, door.detail, params);
        }

        if (!call.reachable)
        {
            auto qPath = queuePathOverride.length ? queuePathOverride : defaultAntigravityQueuePath();
            auto queuedId = enqueueAntigravityMessage(door.detail, params, qPath);
            JSONValue qSummary = JSONValue.emptyObject;
            qSummary["queued"] = true;
            qSummary["queueId"] = queuedId;
            qSummary["queuePath"] = qPath;
            qSummary["method"] = door.detail;
            res.outcome = Outcome.ok;
            res.exitCode = 0;
            res.doorKind = "ipc";
            res.delivery = "queued";
            res.messageId = queuedId;
            res.message = "Antigravity sidecar bridge is not reachable yet; queued as "
                ~ queuedId ~ " (will deliver automatically when Agent Bus Bridge starts).";
            res.text = qSummary.toPrettyString(JSONOptions.doNotEscapeSlashes);
            return res;
        }
    }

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
        auto convId = extractStringField(call.result, "conversationId");
        if (convId.length)
            res.sessionId = convId;
        auto deliv = extractStringField(call.result, "delivery");
        if (deliv.length)
            res.delivery = deliv;
        if (door.detail == "newConversation" || door.detail == "sendMessage")
        {
            auto rawOut = extractStringField(call.result, "rawOutput");
            res.text = rawOut.strip.length ? rawOut.strip : call.result.toPrettyString(JSONOptions.doNotEscapeSlashes);
            return res;
        }
    }
    res.text = call.result.toPrettyString(JSONOptions.doNotEscapeSlashes);
    return res;
}

/// Builds the official Antigravity `sidecar.json` manifest (snake_case fields).
string buildSidecarManifestJson(string binaryPath, string ipcPath = "")
{
    JSONValue obj = JSONValue.emptyObject;
    obj["display_name"] = "Agent Bus Bridge";
    obj["description"] = "Local owner-only IPC bridge allowing agent-bus and local developer daemons to create and message visible Antigravity App threads via agentapi.";
    obj["command"] = binaryPath;
    JSONValue argsArr = JSONValue(JSONValue[].init);
    argsArr.array ~= JSONValue("antigravity-bridge");
    argsArr.array ~= JSONValue("serve");
    if (ipcPath.length)
    {
        argsArr.array ~= JSONValue("--ipc-path");
        argsArr.array ~= JSONValue(ipcPath);
    }
    obj["args"] = argsArr;
    obj["restart_policy"] = "always";
    return obj.toPrettyString(JSONOptions.doNotEscapeSlashes) ~ "\n";
}

/// Writes `<sidecarsDir>/<sidecarId>/sidecar.json`. Never touches `config.json`.
string installAntigravitySidecar(
    string binaryPath,
    string sidecarId = "agent-bus-bridge",
    string sidecarsDir = "",
    string ipcPath = "",
    bool dryRun = false
)
{
    auto root = sidecarsDir.length ? sidecarsDir : defaultAntigravitySidecarsDir();
    auto targetDir = buildPath(root, sidecarId);
    auto manifestPath = buildPath(targetDir, "sidecar.json");
    if (!dryRun)
    {
        mkdirRecurse(targetDir);
        write(manifestPath, buildSidecarManifestJson(binaryPath, ipcPath));
    }
    return manifestPath;
}

unittest
{
    // Parse Windows agentapi.bat shim target.
    const bat = "@echo off\r\n\"C:\\Users\\alice\\AppData\\Local\\Programs\\Antigravity\\resources\\bin\\language_server.exe\" agentapi %*\r\n";
    assert(parseAgentApiBatTarget(bat) == `C:\Users\alice\AppData\Local\Programs\Antigravity\resources\bin\language_server.exe`);

    // Conversation ID extraction from JSON and free text.
    assert(extractConversationId(`{"conversationId":"11111111-2222-3333-4444-555555555555"}`) == "11111111-2222-3333-4444-555555555555");
    assert(extractConversationId(`{"conversation":{"id":"aaaa-bbbb"}}`) == "aaaa-bbbb");
    assert(extractConversationId(`{"response":{"conversationId":"resp-99"}}`) == "resp-99");
    assert(extractConversationId("Created conversation 12345678-1234-1234-1234-1234567890ab successfully.") == "12345678-1234-1234-1234-1234567890ab");

    // Nonexistent pipe fails fast as unavailable.
    auto missing = antigravityIpcCall(defaultAntigravityIpcPath("agent-bus-ag-missing-" ~ randomUUID().toString()),
        "ping", parseJSON(`{}`), 50);
    assert(!missing.reachable && missing.outcome == "unavailable");

    // Full round-trip over a real Named Pipe (Windows) / Unix socket (POSIX).
    import core.thread : msecs, Thread;

    string[][] recorded;
    bool failNext;
    AgentApiRunner mockRunner = (string[] argv) {
        recorded ~= argv.dup;
        AgentApiExecResult r;
        if (failNext)
        {
            failNext = false;
            r.status = 1;
            r.output = "connection refused";
            return r;
        }
        r.status = 0;
        if (argv.canFind("new-conversation"))
            r.output = `{"conversationId":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"}`;
        else if (argv.canFind("send-message"))
            r.output = `{"ok":true}`;
        else if (argv.canFind("get-conversation-metadata"))
            r.output = `{"response":{"conversationMetadata":{"title":"Test"}}}`;
        return r;
    };

    auto testPipe = defaultAntigravityIpcPath("agent-bus-ag-test-" ~ randomUUID().toString()[0 .. 8]);
    int serverExit = -1;
    auto srv = new Thread(() { serverExit = serveAntigravityBridge(testPipe, 10, mockRunner); });
    srv.start();
    Thread.sleep(msecs(60));

    auto ping = antigravityIpcCall(testPipe, "ping", parseJSON(`{}`), 500);
    assert(ping.ok && ping.result["pong"].type == JSONType.true_);

    auto st = antigravityIpcCall(testPipe, "status", parseJSON(`{}`), 500);
    assert(st.ok && "hasLsAddress" in st.result && "hasCsrfToken" in st.result);

    Door d;
    d.kind = "ipc";
    d.ipcEndpoint = "agent-bus-antigravity";
    d.detail = "newConversation";
    DoorRequest req;
    req.ipcPath = testPipe;
    req.title = "WinGet submit: Foo v1.0";
    req.model = "flash";
    req.text = "line1\nline2 & 100%";
    auto created = runAntigravityIpcDoor(d, req);
    assert(created.outcome == Outcome.ok && created.delivery == "accepted");
    assert(created.sessionId == "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee");
    assert(recorded[$ - 1] == [
        "agentapi", "new-conversation", "--model=flash", "--title=WinGet submit: Foo v1.0", "--", "line1\nline2 & 100%"
    ]);

    d.detail = "sendMessage";
    req.chatId = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
    req.title = "Follow-up";
    req.model = "pro";
    req.text = "continue please";
    auto sent = runAntigravityIpcDoor(d, req);
    assert(sent.outcome == Outcome.ok && sent.delivery == "accepted");
    assert(recorded[$ - 1] == [
        "agentapi", "send-message", "--title=Follow-up", "--as-user", "--model=pro", "--",
        "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", "continue please"
    ]);

    d.detail = "getConversationMetadata";
    auto meta = runAntigravityIpcDoor(d, req);
    assert(meta.outcome == Outcome.ok && meta.text.indexOf("conversationMetadata") >= 0);

    failNext = true;
    d.detail = "newConversation";
    auto failed = runAntigravityIpcDoor(d, req);
    assert(failed.outcome == Outcome.unavailable && failed.delivery == "rejected");

    auto stop = antigravityIpcCall(testPipe, "shutdown", parseJSON(`{}`), 500);
    assert(stop.ok);
    srv.join();
    assert(serverExit == 0);

    // Sidecar manifest installer writes valid snake_case JSON and never touches config.json.
    import std.file : rmdirRecurse, tempDir;
    auto tmpRoot = buildPath(tempDir, "agent-bus-sidecar-test-" ~ randomUUID().toString()[0 .. 8]);
    scope (exit)
    {
        if (exists(tmpRoot))
            rmdirRecurse(tmpRoot);
    }
    auto written = installAntigravitySidecar(`Z:\code\agent-bus.exe`, "agent-bus-bridge", tmpRoot);
    assert(exists(written));
    assert(!exists(buildPath(tmpRoot, "config.json")));
    auto manifest = parseJSON(readText(written));
    assert(manifest["display_name"].str == "Agent Bus Bridge");
    assert(manifest["command"].str == `Z:\code\agent-bus.exe`);
    assert(manifest["restart_policy"].str == "always");
    assert(manifest["args"].array.length == 2);
    assert(manifest["args"].array[0].str == "antigravity-bridge");
    assert(manifest["args"].array[1].str == "serve");

    // Option 1 test 1: auto-launch brings up bridge and delivers immediately.
    auto launchPipe = defaultAntigravityIpcPath("agent-bus-ag-launch-" ~ randomUUID().toString()[0 .. 8]);
    auto launchQueue = buildPath(tmpRoot, "launch-queue.json");
    int launchSrvExit = -1;
    Thread launchSrv;
    d.detail = "newConversation";
    req.ipcPath = launchPipe;
    req.title = "Auto-launched";
    req.model = "flash";
    req.text = "hello after launch";
    bool launcherCalled = false;
    auto autoLaunched = runAntigravityIpcDoor(d, req, () {
        launcherCalled = true;
        launchSrv = new Thread(() { launchSrvExit = serveAntigravityBridge(launchPipe, 10, mockRunner, launchQueue); });
        launchSrv.start();
        return true;
    }, launchQueue, 5);
    assert(launcherCalled);
    assert(autoLaunched.outcome == Outcome.ok && autoLaunched.delivery == "accepted");
    assert(autoLaunched.sessionId == "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee");
    assert(loadAntigravityQueue(launchQueue).length == 0);
    antigravityIpcCall(launchPipe, "shutdown", parseJSON(`{}`), 500);
    launchSrv.join();
    assert(launchSrvExit == 0);

    // Option 1 test 2: queue fallback when unreachable + auto-drain when bridge starts.
    auto offlinePipe = defaultAntigravityIpcPath("agent-bus-ag-offline-" ~ randomUUID().toString()[0 .. 8]);
    auto drainQueue = buildPath(tmpRoot, "drain-queue.json");
    recorded = null;
    req.ipcPath = offlinePipe;
    req.title = "Queued Job";
    req.text = "deliver on next start";
    auto queued = runAntigravityIpcDoor(d, req, () => false, drainQueue, 1);
    assert(queued.outcome == Outcome.ok && queued.delivery == "queued" && queued.messageId.length > 0);
    assert(loadAntigravityQueue(drainQueue).length == 1);

    auto drainPipe = defaultAntigravityIpcPath("agent-bus-ag-drain-" ~ randomUUID().toString()[0 .. 8]);
    int drainSrvExit = -1;
    auto drainSrv = new Thread(() { drainSrvExit = serveAntigravityBridge(drainPipe, 10, mockRunner, drainQueue); });
    drainSrv.start();
    bool drainedOk = false;
    foreach (_; 0 .. 40)
    {
        if (loadAntigravityQueue(drainQueue).length == 0 && recorded.length > 0)
        {
            drainedOk = true;
            break;
        }
        Thread.sleep(msecs(50));
    }
    assert(drainedOk, "Expected startup auto-drain to deliver queued item and empty queue");
    assert(recorded[$ - 1].canFind("deliver on next start"));

    // Explicit drainQueue RPC returns clean zero summary when already drained.
    auto rpcDrain = antigravityIpcCall(drainPipe, "drainQueue", parseJSON(`{}`), 500);
    assert(rpcDrain.ok && rpcDrain.result["attempted"].integer == 0 && rpcDrain.result["remaining"].integer == 0);

    antigravityIpcCall(drainPipe, "shutdown", parseJSON(`{}`), 500);
    drainSrv.join();
    assert(drainSrvExit == 0);
}
