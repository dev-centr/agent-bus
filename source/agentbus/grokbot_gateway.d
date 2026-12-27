module agentbus.grokbot_gateway;

// Native in-process Grok Bot gateway client (WinHTTP keep-alive on Windows).
//
// Communicates directly with the Grok Bot cloud gateway API (`/api/*`) using
// the desktop app's decrypted session, falling back to `EnsureSandBox` via
// `sand-secrets.json` when the cached gateway pod hibernates (HTTP 417).

import core.thread : Thread;
import core.time : MonoTime, dur, msecs, seconds;
import std.algorithm : clamp, max, min;
import std.conv : to;
import std.file : exists, timeLastModified;
import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
import std.process : environment;
import std.string : endsWith, indexOf, lineSplitter, split, strip, toLower;
import std.uuid : randomUUID;

import agentbus.doors : Door;
import agentbus.execute : DoorRequest, DoorResult, Outcome, looksLikeQuota;
import agentbus.grokbot_session;

enum size_t gatewayMaxResponseBytes = 2 * 1024 * 1024;
enum long defaultGatewayTimeoutMs = 30_000;
enum long rosterCacheTtlMs = 60_000;

class GrokBotGatewayError : Exception
{
    int status;
    string method;
    string delivery; // "rejected" or "unknown"

    this(string message, int status = 0, string method = "", string delivery = "",
        string file = __FILE__, size_t line = __LINE__)
    {
        this.status = status;
        this.method = method;
        this.delivery = delivery;
        super(redactSecrets(message), file, line);
    }
}

struct HttpResponse
{
    int status;
    string[string] headers; // lowercase keys
    string body;
}

alias HttpTransport = HttpResponse delegate(string url, const(string[string]) headers,
    string body, long timeoutMs);

struct GrokBotAgent
{
    string id;
    string name;
    string title;
    string description;
    bool isGroup;
    string[] memberIds;
}

struct SendPromptResult
{
    GrokBotAgent target;
    string delivery; // "accepted" | "rejected" | "unknown"
    string messageId;
    string clientNonce;
    string replyText;
    string replyEntryId;
}

struct TranscriptDelta
{
    GrokBotAgent target;
    string cursor;
    JSONValue[] entries;
    size_t entryCount;
    bool gapReset;
}

/// Extracts readable text from a Grok Bot transcript entry.
/// Mirrors `grok-bot-cli/src/core/transcript.js`.
string entryText(const ref JSONValue entry)
{
    if (entry.type != JSONType.object)
        return "";
    foreach (k; ["text", "prompt"])
        if (k in entry && entry[k].type == JSONType.string && entry[k].str.length)
            return entry[k].str;
    if ("message" in entry)
    {
        auto m = entry["message"];
        if (m.type == JSONType.string && m.str.length)
            return m.str;
        if (m.type == JSONType.object && "content" in m && m["content"].type == JSONType.string)
            return m["content"].str;
    }
    if ("content" in entry)
    {
        auto c = entry["content"];
        if (c.type == JSONType.string)
            return c.str;
        if (c.type == JSONType.array)
        {
            string[] parts;
            foreach (part; c.array)
            {
                if (part.type == JSONType.string && part.str.length)
                    parts ~= part.str;
                else if (part.type == JSONType.object)
                {
                    if ("text" in part && part["text"].type == JSONType.string && part["text"].str.length)
                        parts ~= part["text"].str;
                    else if ("content" in part && part["content"].type == JSONType.string && part["content"].str.length)
                        parts ~= part["content"].str;
                }
            }
            if (parts.length)
            {
                import std.array : join;
                return parts.join("\n");
            }
        }
        else if (c.type == JSONType.object && "text" in c && c["text"].type == JSONType.string)
            return c["text"].str;
    }
    if ("preview" in entry && entry["preview"].type == JSONType.string)
        return entry["preview"].str;
    return "";
}

string entryId(const ref JSONValue entry)
{
    if (entry.type == JSONType.object && "id" in entry && entry["id"].type == JSONType.string)
        return entry["id"].str;
    return "";
}

private bool isUserEntry(const ref JSONValue entry)
{
    if (entry.type != JSONType.object)
        return false;
    if ("clientNonce" in entry && entry["clientNonce"].type == JSONType.string && entry["clientNonce"].str.length)
        return true;
    foreach (k; ["role", "sender", "author"])
        if (k in entry && entry[k].type == JSONType.string && entry[k].str.toLower == "user")
            return true;
    if ("kind" in entry && entry["kind"].type == JSONType.string)
    {
        auto kind = entry["kind"].str.toLower;
        if (kind == "user" || kind == "user-message" || kind == "prompt")
            return true;
    }
    return false;
}

JSONValue agentToJson(GrokBotAgent a)
{
    JSONValue j;
    j["id"] = a.id;
    j["name"] = a.name;
    j["title"] = a.title;
    j["description"] = a.description;
    j["isGroup"] = a.isGroup;
    JSONValue members = JSONValue(string[].init);
    foreach (m; a.memberIds)
        members.array ~= JSONValue(m);
    j["memberIds"] = members;
    return j;
}

version (Windows)
{
    import core.sys.windows.windef : BOOL, DWORD, LPCWSTR, LPVOID, WORD;
    import core.sys.windows.winhttp;
    import std.utf : toUTF16z;

    /// Persistent WinHTTP transport with keep-alive connection reuse and disabled redirects.
    class WinHttpTransportImpl
    {
        private HINTERNET hSession = null;
        private HINTERNET hConnect = null;
        private string connectedHost;
        private ushort connectedPort;
        private bool connectedHttps;

        private void ensureSession()
        {
            if (hSession !is null)
                return;
            hSession = WinHttpOpen("agent-bus/1.0"w.ptr,
                WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                null, null, 0);
            if (hSession is null)
                throw new GrokBotGatewayError("WinHttpOpen failed.");
        }

        private HINTERNET ensureConnect(string host, ushort port, bool isHttps)
        {
            ensureSession();
            if (hConnect !is null && connectedHost == host && connectedPort == port && connectedHttps == isHttps)
                return hConnect;
            if (hConnect !is null)
            {
                WinHttpCloseHandle(hConnect);
                hConnect = null;
            }
            hConnect = WinHttpConnect(hSession, host.toUTF16z, port, 0);
            if (hConnect is null)
                throw new GrokBotGatewayError("WinHttpConnect failed for host " ~ host ~ ".");
            connectedHost = host;
            connectedPort = port;
            connectedHttps = isHttps;
            return hConnect;
        }

        HttpResponse post(string url, const(string[string]) headers, string body, long timeoutMs)
        {
            auto parsed = parseUrl(url);
            if (!parsed.valid)
                throw new GrokBotGatewayError("Invalid URL for WinHTTP POST.");
            const bool isHttps = parsed.scheme == "https";
            auto conn = ensureConnect(parsed.host, parsed.port, isHttps);

            auto timeoutInt = cast(int) clamp(timeoutMs, 1000L, 600_000L);
            WinHttpSetTimeouts(hSession, timeoutInt, timeoutInt, timeoutInt, timeoutInt);

            DWORD flags = isHttps ? WINHTTP_FLAG_SECURE : 0;
            HINTERNET hReq = WinHttpOpenRequest(conn, "POST"w.ptr, parsed.pathAndQuery.toUTF16z,
                null, null, null, flags);
            if (hReq is null)
                throw new GrokBotGatewayError("WinHttpOpenRequest failed.");
            scope (exit)
                WinHttpCloseHandle(hReq);

            // Credentials must never follow redirects.
            DWORD disableFlags = WINHTTP_DISABLE_REDIRECTS;
            WinHttpSetOption(hReq, WINHTTP_OPTION_DISABLE_FEATURE, &disableFlags, DWORD.sizeof);

            foreach (k, v; headers)
            {
                auto line = (k ~ ": " ~ v).toUTF16z;
                WinHttpAddRequestHeaders(hReq, line, cast(DWORD) -1,
                    WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE);
            }

            auto payload = cast(const(ubyte)[]) body;
            if (!WinHttpSendRequest(hReq, null, 0,
                payload.length ? cast(LPVOID) payload.ptr : null,
                cast(DWORD) payload.length, cast(DWORD) payload.length, 0))
            {
                throw new GrokBotGatewayError("WinHttpSendRequest failed.");
            }
            if (!WinHttpReceiveResponse(hReq, null))
                throw new GrokBotGatewayError("WinHttpReceiveResponse failed.");

            HttpResponse resp;
            DWORD statusCode = 0;
            DWORD statusSize = DWORD.sizeof;
            WinHttpQueryHeaders(hReq, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                null, &statusCode, &statusSize, null);
            resp.status = cast(int) statusCode;

            DWORD rawLen = 0;
            WinHttpQueryHeaders(hReq, WINHTTP_QUERY_RAW_HEADERS_CRLF, null, null, &rawLen, null);
            if (rawLen > 0)
            {
                auto wbuf = new wchar[rawLen / wchar.sizeof + 1];
                if (WinHttpQueryHeaders(hReq, WINHTTP_QUERY_RAW_HEADERS_CRLF, null, wbuf.ptr, &rawLen, null))
                {
                    import std.conv : to;
                    auto rawHdr = to!string(wbuf[0 .. rawLen / wchar.sizeof]);
                    foreach (line; rawHdr.lineSplitter)
                    {
                        auto colon = line.indexOf(':');
                        if (colon > 0)
                            resp.headers[line[0 .. colon].strip.toLower] = line[colon + 1 .. $].strip;
                    }
                }
            }

            ubyte[] collected;
            ubyte[16384] chunk;
            while (true)
            {
                DWORD bytesRead = 0;
                if (!WinHttpReadData(hReq, chunk.ptr, cast(DWORD) chunk.length, &bytesRead))
                    throw new GrokBotGatewayError("WinHttpReadData failed.");
                if (bytesRead == 0)
                    break;
                if (collected.length + bytesRead > gatewayMaxResponseBytes)
                    throw new GrokBotGatewayError("Gateway response too large (over 2 MiB).");
                collected ~= chunk[0 .. bytesRead];
            }
            resp.body = cast(string) collected;
            return resp;
        }

        void close()
        {
            if (hConnect !is null)
            {
                WinHttpCloseHandle(hConnect);
                hConnect = null;
            }
            if (hSession !is null)
            {
                WinHttpCloseHandle(hSession);
                hSession = null;
            }
        }
    }
}

private HttpResponse posixCurlPost(string url, const(string[string]) headers, string body, long timeoutMs)
{
    import std.process : Config, execute;
    import std.conv : to;

    auto maxSec = max(1L, (timeoutMs + 999) / 1000);
    string[] argv = ["curl", "-sS", "--max-redirs", "0", "--max-time", to!string(maxSec),
        "-D", "-", "-X", "POST", url, "--data-binary", body];
    foreach (k, v; headers)
        argv ~= ["-H", k ~ ": " ~ v];
    auto run = execute(argv, null, Config.suppressConsole);
    if (run.status != 0)
        throw new GrokBotGatewayError("curl gateway call failed: " ~ run.output);
    HttpResponse resp;
    auto sep = run.output.indexOf("\r\n\r\n");
    size_t hdrEnd = sep >= 0 ? cast(size_t) sep : 0;
    size_t bodyStart = sep >= 0 ? cast(size_t) sep + 4 : 0;
    if (sep < 0)
    {
        auto sep2 = run.output.indexOf("\n\n");
        if (sep2 >= 0)
        {
            hdrEnd = cast(size_t) sep2;
            bodyStart = cast(size_t) sep2 + 2;
        }
    }
    if (hdrEnd > 0)
    {
        bool first = true;
        foreach (line; run.output[0 .. hdrEnd].lineSplitter)
        {
            if (first)
            {
                first = false;
                auto parts = line.split(" ");
                if (parts.length >= 2)
                {
                    try
                        resp.status = to!int(parts[1]);
                    catch (Exception)
                    {
                    }
                }
                continue;
            }
            auto colon = line.indexOf(':');
            if (colon > 0)
                resp.headers[line[0 .. colon].strip.toLower] = line[colon + 1 .. $].strip;
        }
    }
    resp.body = run.output[bodyStart .. $];
    return resp;
}

class GrokBotClient
{
    private string appDataDir;
    private HttpTransport transport;
    version (Windows)
        private WinHttpTransportImpl winHttp;

    private GrokBotGatewaySession session;
    private bool hasSession;
    private bool hasDescMtime;
    private long descMtimeStd;

    private GrokBotAgent[] rosterCache;
    private bool hasRosterCache;
    private MonoTime rosterCacheAt;

    this(string appDataDir = "", HttpTransport customTransport = null)
    {
        this.appDataDir = appDataDir;
        if (customTransport !is null)
        {
            this.transport = customTransport;
        }
        else
        {
            version (Windows)
            {
                this.winHttp = new WinHttpTransportImpl();
                this.transport = &this.winHttp.post;
            }
            else
            {
                this.transport = (string u, const(string[string]) h, string b, long t) =>
                    posixCurlPost(u, h, b, t);
            }
        }
    }

    void close()
    {
        version (Windows)
            if (winHttp !is null)
                winHttp.close();
    }

    private string backendBase()
    {
        auto b = environment.get("CURSOR_API_BASE_URL", "https://api2.cursor.sh").strip;
        while (b.endsWith("/"))
            b = b[0 .. $ - 1];
        return b;
    }

    private bool descriptorChanged()
    {
        if (!hasSession || session.source != "descriptor")
            return false;
        auto path = gatewayDescriptorPath(appDataDir);
        if (!exists(path))
            return false;
        try
        {
            auto cur = timeLastModified(path).stdTime;
            return !hasDescMtime || cur != descMtimeStd;
        }
        catch (Exception)
            return false;
    }

    private static bool isDescriptorExpired(const ref GrokBotGatewaySession s)
    {
        import std.datetime : Clock;
        auto nowMs = Clock.currTime.toUnixTime!long * 1000;
        if (s.authorizationRefreshAtMs > 0 && nowMs >= s.authorizationRefreshAtMs)
            return true;
        if (s.portTokenRefreshAtMs > 0 && nowMs >= s.portTokenRefreshAtMs)
            return true;
        return false;
    }

    void ensureConnected(bool forceRefresh = false)
    {
        if (hasSession && !forceRefresh && !descriptorChanged() && !isDescriptorExpired(session))
            return;

        // 1. Explicit env override.
        auto envUrl = environment.get("GROK_BOT_GATEWAY_URL", "").strip;
        auto envTok = environment.get("GROK_BOT_GATEWAY_TOKEN", "").strip;
        if (envUrl.length && envTok.length)
        {
            GrokBotGatewaySession s;
            s.gatewayUrl = assertAllowedCredentialUrl(envUrl, "gateway");
            s.gatewayToken = envTok;
            s.gatewayHeaders = envGatewayHeaders();
            s.source = "env";
            session = s;
            hasSession = true;
            hasDescMtime = false;
            return;
        }

        // 2. Cached Grok Bot desktop gateway descriptor.
        if (!forceRefresh)
        {
            auto descPath = gatewayDescriptorPath(appDataDir);
            if (exists(descPath))
            {
                auto accessEnv = environment.get("CURSOR_ACCESS_TOKEN", "").strip;
                try
                {
                    auto loaded = loadCachedGatewaySession(appDataDir);
                    if (!isDescriptorExpired(loaded))
                    {
                        session = loaded;
                        hasSession = true;
                        try
                        {
                            descMtimeStd = timeLastModified(descPath).stdTime;
                            hasDescMtime = true;
                        }
                        catch (Exception)
                            hasDescMtime = false;
                        return;
                    }
                    // Descriptor tokens are expired; fall through to EnsureSandBox
                    // using CURSOR_ACCESS_TOKEN or sand-secrets.json.
                }
                catch (GrokBotSessionError exc)
                {
                    if (!accessEnv.length && exc.code != "EMPTY_ENTRIES")
                        throw exc;
                }
            }
        }

        // 3. Explicit CURSOR_ACCESS_TOKEN -> EnsureSandBox.
        auto envAccess = environment.get("CURSOR_ACCESS_TOKEN", "").strip;
        if (envAccess.length)
        {
            session = ensureSandbox(envAccess, "", "access-token", "");
            hasSession = true;
            hasDescMtime = false;
            return;
        }

        // 4. Active desktop account in sand-secrets.json -> EnsureSandBox.
        string accessToken, accountKey, teamId;
        if (loadActiveAppCredentials(appDataDir, accessToken, accountKey, teamId))
        {
            session = ensureSandbox(accessToken, teamId, "sand-secrets", accountKey);
            hasSession = true;
            hasDescMtime = false;
            return;
        }

        throw new GrokBotSessionError("NO_SESSION",
            "No Grok Bot gateway session found. Open Grok Bot and sign in, or set GROK_BOT_GATEWAY_URL + GROK_BOT_GATEWAY_TOKEN / CURSOR_ACCESS_TOKEN.");
    }

    private GrokBotGatewaySession ensureSandbox(string accessToken, string teamId,
        string sourceName, string accountKey)
    {
        auto url = assertAllowedCredentialUrl(backendBase(), "backend")
            ~ "/aiserver.v1.GrokBotService/EnsureSandBox";
        auto desktop = readDesktopStatus(appDataDir);
        auto clientVer = environment.get("SAND_CLIENT_VERSION", "").strip;
        if (!clientVer.length)
            clientVer = desktop.appVersion.length ? desktop.appVersion : "1.15.1";
        auto ns = environment.get("SAND_BOX_NAMESPACE", "prod").strip;

        string[string] hdrs;
        hdrs["content-type"] = "application/json";
        hdrs["connect-protocol-version"] = "1";
        hdrs["authorization"] = "Bearer " ~ accessToken;
        hdrs["x-cursor-client-type"] = "sand";
        hdrs["x-cursor-client-version"] = clientVer;
        hdrs["x-sand-box-namespace"] = ns.length ? ns : "prod";
        if (teamId.length)
            hdrs["x-cursor-team-id"] = teamId;

        auto resp = transport(url, hdrs, "{}", defaultGatewayTimeoutMs);
        JSONValue data = parseJsonOrRaw(resp.body);
        if (resp.status < 200 || resp.status >= 300)
        {
            auto detail = errorDetail(data, resp.status);
            throw new GrokBotGatewayError("EnsureSandBox failed: " ~ to!string(resp.status) ~ " " ~ detail,
                resp.status, "EnsureSandBox", resp.status < 500 ? "rejected" : "unknown");
        }

        string gwUrl = pickStr(data, "gatewayUrl", "gateway_url");
        string gwTok = pickStr(data, "gatewayToken", "gateway_token");
        if (!gwUrl.length || !gwTok.length)
            throw new GrokBotGatewayError(
                "EnsureSandBox returned no gatewayUrl/gatewayToken. Auth may be a dashboard API key.",
                resp.status, "EnsureSandBox", "rejected");

        string[string] sessHdrs;
        foreach (mapKey; ["gatewayHeaders", "gateway_headers"])
            if (mapKey in data && data[mapKey].type == JSONType.object)
                foreach (k, v; data[mapKey].object)
                    if (v.type == JSONType.string && v.str.length)
                        sessHdrs[k.toLower] = v.str;
        // Grok Bot 1.15.1+ EnsureSandBox returns dedicated gateway auth headers.
        auto portTok = pickStr(data, "gatewayPortToken", "gateway_port_token");
        if (portTok.length)
            sessHdrs["x-anyrun-port-token"] = portTok;
        auto gwCred = pickStr(data, "gatewayCredential", "gateway_credential");
        if (gwCred.length)
            sessHdrs["x-sand-gateway-credential"] = gwCred;
        if (gwTok.length && ("x-sand-gateway-token" !in sessHdrs))
            sessHdrs["x-sand-gateway-token"] = gwTok;
        if (sessHdrs.length == 0)
        {
            auto netTok = pickStr(data, "anyrunNetworkToken", "anyrun_network_token", "networkToken");
            if (netTok.length)
                sessHdrs["x-anyrun-network-token"] = netTok;
        }

        GrokBotGatewaySession s;
        s.gatewayUrl = assertAllowedCredentialUrl(gwUrl, "gateway");
        s.gatewayToken = gwTok;
        s.gatewayHeaders = mergeHeaders(sessHdrs, envGatewayHeaders());
        s.source = sourceName;
        s.accountKey = accountKey;
        s.accessToken = accessToken;
        s.teamId = teamId;
        if ("gatewayCredentialExpiresAtMs" in data && data["gatewayCredentialExpiresAtMs"].type == JSONType.integer)
            s.authorizationRefreshAtMs = data["gatewayCredentialExpiresAtMs"].integer;
        else if ("credentialsRefreshAfterSeconds" in data && data["credentialsRefreshAfterSeconds"].type == JSONType.integer)
        {
            import std.datetime : Clock;
            s.authorizationRefreshAtMs = Clock.currTime.toUnixTime!long * 1000
                + data["credentialsRefreshAfterSeconds"].integer * 1000;
        }
        return s;
    }

    private void refreshHibernatedGateway()
    {
        if (session.accessToken.length)
        {
            session = ensureSandbox(session.accessToken, session.teamId, session.source, session.accountKey);
            hasSession = true;
            return;
        }
        auto envAccess = environment.get("CURSOR_ACCESS_TOKEN", "").strip;
        if (envAccess.length)
        {
            session = ensureSandbox(envAccess, "", "access-token", "");
            hasSession = true;
            return;
        }
        string accessToken, accountKey, teamId;
        if (loadActiveAppCredentials(appDataDir, accessToken, accountKey, teamId, session.accountKey))
        {
            session = ensureSandbox(accessToken, teamId, "sand-secrets", accountKey);
            hasSession = true;
            return;
        }
        throw new GrokBotGatewayError("No credentials available to refresh hibernated Grok Bot gateway.",
            417, "refreshGateway", "rejected");
    }

    JSONValue gatewayCall(string method, JSONValue body, bool readOnly,
        long timeoutMs = defaultGatewayTimeoutMs, bool reconnected = false)
    {
        ensureConnected();
        auto base = assertAllowedCredentialUrl(session.gatewayUrl, "gateway");
        auto url = base ~ "/api/" ~ method;

        string[string] hdrs;
        hdrs["content-type"] = "application/json";
        hdrs["authorization"] = "Bearer " ~ session.gatewayToken;
        // Descriptor/env headers take precedence over the default Bearer token
        // (Grok Bot v4 supplies its own authorization, x-anyrun-port-token,
        // x-sand-gateway-token, and x-sand-gateway-credential headers).
        foreach (k, v; session.gatewayHeaders)
            hdrs[k.toLower] = v;

        auto resp = transport(url, hdrs, body.toString(), timeoutMs);
        auto data = parseJsonOrRaw(resp.body);
        if (resp.status < 200 || resp.status >= 300)
        {
            if (readOnly && !reconnected && (
                (resp.status == 401 && session.source == "descriptor")
                || (resp.status == 417
                    && resp.headers.get("x-anyrun-error-source", "") == "anyrun-proxy"
                    && resp.headers.get("x-anyrun-failure-reason", "") == "pod_hibernated")))
            {
                refreshHibernatedGateway();
                return gatewayCall(method, body, readOnly, timeoutMs, true);
            }
            auto detail = errorDetail(data, resp.status);
            auto delivery = (resp.status > 0 && resp.status < 500) ? "rejected" : "unknown";
            throw new GrokBotGatewayError(method ~ " failed: " ~ to!string(resp.status) ~ " " ~ detail,
                resp.status, method, delivery);
        }
        return data;
    }

    GrokBotAgent[] listAgents(bool useCache = true)
    {
        if (useCache && hasRosterCache
            && (MonoTime.currTime - rosterCacheAt).total!"msecs" < rosterCacheTtlMs)
            return rosterCache.dup;

        auto emptyObj = parseJSON(`{}`);
        auto data = gatewayCall("listAgents", emptyObj, true);
        JSONValue[] items;
        if (data.type == JSONType.array)
            items = data.array;
        else if (data.type == JSONType.object)
        {
            if ("agents" in data && data["agents"].type == JSONType.array)
                items = data["agents"].array;
            else if ("agent" in data && data["agent"].type == JSONType.object)
                items = [data["agent"]];
        }
        GrokBotAgent[] agents;
        foreach (item; items)
        {
            if (item.type != JSONType.object)
                continue;
            GrokBotAgent a;
            a.id = pickStr(item, "id", "agentId");
            if (!a.id.length)
                continue;
            a.name = pickStr(item, "name");
            a.title = pickStr(item, "title");
            a.description = pickStr(item, "description");
            if ("memberIds" in item && item["memberIds"].type == JSONType.array)
                foreach (m; item["memberIds"].array)
                    if (m.type == JSONType.string)
                        a.memberIds ~= m.str;
            if (a.memberIds.length == 0 && "memberAgentIds" in item && item["memberAgentIds"].type == JSONType.array)
                foreach (m; item["memberAgentIds"].array)
                    if (m.type == JSONType.string)
                        a.memberIds ~= m.str;
            if ("isGroup" in item)
                a.isGroup = item["isGroup"].type == JSONType.true_;
            else
                a.isGroup = a.memberIds.length > 0;
            agents ~= a;
        }
        rosterCache = agents.dup;
        hasRosterCache = true;
        rosterCacheAt = MonoTime.currTime;
        return agents;
    }

    GrokBotAgent resolveRef(string refName)
    {
        auto needle = refName.strip.toLower;
        if (!needle.length)
            throw new GrokBotGatewayError("Target bot or group name/id is required.", 0, "resolveRef", "rejected");

        bool tryFind(GrokBotAgent[] list, out GrokBotAgent found)
        {
            foreach (a; list)
                if (a.id.toLower == needle)
                {
                    found = a;
                    return true;
                }
            GrokBotAgent[] matches;
            foreach (a; list)
                if (a.name.toLower == needle || a.title.toLower == needle)
                    matches ~= a;
            if (matches.length == 1)
            {
                found = matches[0];
                return true;
            }
            if (matches.length > 1)
                throw new GrokBotGatewayError("Ambiguous Grok Bot name \"" ~ refName ~ "\".", 0, "resolveRef", "rejected");
            return false;
        }

        GrokBotAgent found;
        if (tryFind(listAgents(true), found))
            return found;
        if (hasRosterCache && tryFind(listAgents(false), found))
            return found;
        throw new GrokBotGatewayError("No Grok Bot or group named \"" ~ refName ~ "\".", 0, "resolveRef", "rejected");
    }

    TranscriptDelta getTranscriptTail(string targetRef, int limit = 40, string afterEntryId = "")
    {
        auto rec = resolveRef(targetRef);
        auto bounded = clamp(limit > 0 ? limit : 40, 1, 200);
        JSONValue body;
        body["id"] = rec.id;
        body["limit"] = bounded;
        auto data = gatewayCall("getAgentTranscriptTail", body, true);
        return buildTranscriptDelta(rec, data, bounded, afterEntryId);
    }

    private TranscriptDelta buildTranscriptDelta(GrokBotAgent rec, JSONValue data, int bounded, string afterId)
    {
        JSONValue[] entries;
        if (data.type == JSONType.object && "entries" in data && data["entries"].type == JSONType.array)
            entries = data["entries"].array;
        if (entries.length > cast(size_t) bounded)
            entries = entries[$ - bounded .. $];

        TranscriptDelta d;
        d.target = rec;
        if (!afterId.length)
        {
            d.entries = entries;
            d.entryCount = entries.length;
            d.gapReset = entries.length > 0 && entryId(entries[$ - 1]).length == 0;
            d.cursor = lastEntryId(entries, "");
            return d;
        }
        ptrdiff_t idx = -1;
        foreach (i, e; entries)
            if (entryId(e) == afterId)
            {
                idx = cast(ptrdiff_t) i;
                break;
            }
        if (idx < 0)
        {
            d.entries = entries;
            d.entryCount = entries.length;
            d.gapReset = true;
            d.cursor = lastEntryId(entries, "");
            return d;
        }
        auto tail = entries[idx + 1 .. $];
        d.entries = tail;
        d.entryCount = tail.length;
        d.gapReset = tail.length > 0 && entryId(tail[$ - 1]).length == 0;
        d.cursor = lastEntryId(tail, afterId);
        return d;
    }

    JSONValue getThread(string targetRef, string rootId)
    {
        auto rec = resolveRef(targetRef);
        JSONValue body;
        body["id"] = rec.id;
        body["rootId"] = rootId;
        return gatewayCall("getAgentThread", body, true);
    }

    SendPromptResult sendPrompt(string targetRef, string prompt, string replyToId = "",
        bool waitReply = false, long timeoutSeconds = 120)
    {
        SendPromptResult res;
        res.target = resolveRef(targetRef);
        res.clientNonce = randomUUID().toString();

        JSONValue body;
        body["agentId"] = res.target.id;
        body["prompt"] = prompt;
        body["clientNonce"] = res.clientNonce;
        if (replyToId.length)
            body["replyToId"] = replyToId;

        JSONValue data;
        try
        {
            data = gatewayCall("sendPrompt", body, false, defaultGatewayTimeoutMs);
        }
        catch (GrokBotGatewayError exc)
        {
            if (exc.delivery == "rejected")
                throw exc;
            throw new GrokBotGatewayError(
                exc.msg ~ " (delivery unknown; check the thread before resending)",
                exc.status, "sendPrompt", "unknown");
        }
        catch (Exception exc)
        {
            throw new GrokBotGatewayError(
                exc.msg ~ " (delivery unknown; check the thread before resending)",
                0, "sendPrompt", "unknown");
        }

        if (data.type == JSONType.object)
        {
            if ("messageId" in data && data["messageId"].type == JSONType.string && data["messageId"].str.length)
                res.messageId = data["messageId"].str;
            else if ("accepted" in data && data["accepted"].type == JSONType.true_)
                res.messageId = lookupNonceEntryId(res.target.id, res.clientNonce);
        }
        res.delivery = res.messageId.length ? "accepted" : "unknown";

        if (waitReply && res.delivery == "accepted")
            pollForReply(res, timeoutSeconds);
        return res;
    }

    private string lookupNonceEntryId(string agentId, string nonce)
    {
        try
        {
            JSONValue body;
            body["id"] = agentId;
            body["limit"] = 20;
            auto data = gatewayCall("getAgentTranscriptTail", body, true, 10_000);
            if (data.type == JSONType.object && "entries" in data && data["entries"].type == JSONType.array)
            {
                foreach (e; data["entries"].array)
                    if (e.type == JSONType.object && "clientNonce" in e
                        && e["clientNonce"].type == JSONType.string
                        && e["clientNonce"].str == nonce)
                    {
                        auto id = entryId(e);
                        if (id.length)
                            return id;
                    }
            }
        }
        catch (Exception)
        {
        }
        return "";
    }

    private void pollForReply(ref SendPromptResult res, long timeoutSeconds)
    {
        auto deadline = MonoTime.currTime + seconds(max(1L, timeoutSeconds));
        long sleepMs = 500;
        while (MonoTime.currTime < deadline)
        {
            Thread.sleep(msecs(sleepMs));
            sleepMs = min(2000L, sleepMs + 500);
            try
            {
                JSONValue body;
                body["id"] = res.target.id;
                body["limit"] = 40;
                auto data = gatewayCall("getAgentTranscriptTail", body, true, 15_000);
                if (data.type != JSONType.object || "entries" !in data || data["entries"].type != JSONType.array)
                    continue;
                auto entries = data["entries"].array;
                ptrdiff_t startIdx = -1;
                foreach (i, e; entries)
                    if (entryId(e) == res.messageId)
                    {
                        startIdx = cast(ptrdiff_t) i;
                        break;
                    }
                if (startIdx < 0)
                    continue;
                foreach (e; entries[startIdx + 1 .. $])
                {
                    if (isUserEntry(e))
                        continue;
                    auto t = entryText(e).strip;
                    if (t.length)
                    {
                        res.replyText = t;
                        res.replyEntryId = entryId(e);
                        return;
                    }
                }
            }
            catch (Exception)
            {
            }
        }
    }

    /// Non-secret diagnostic JSON safe for IPC status and CLI probe output.
    JSONValue statusJson()
    {
        auto info = inspectGrokBotSession(appDataDir);
        JSONValue j;
        j["desktopPresent"] = info.desktop.present;
        j["desktopVersion"] = info.desktop.appVersion;
        j["desktopSignedIn"] = info.desktop.signedIn;
        j["descriptorPresent"] = info.descriptorPresent;
        j["descriptorUsable"] = info.descriptorUsable;
        j["descriptorVersion"] = info.descriptorVersion;
        j["gatewayHost"] = info.gatewayHost;
        j["source"] = hasSession ? session.source : info.source;
        j["hasAppCredentials"] = info.hasAppCredentials;
        j["cachedBotCount"] = cast(long) rosterCache.length;
        if (info.errorCode.length)
            j["errorCode"] = info.errorCode;
        if (info.errorMessage.length)
            j["errorMessage"] = info.errorMessage;
        return j;
    }
}

/// Runs a native `gateway` door operation through `GrokBotClient`.
DoorResult runGrokBotGatewayDoor(Door door, DoorRequest request, GrokBotClient client = null)
{
    DoorResult res;
    res.doorKind = "gateway";
    bool ownsClient;
    if (client is null)
    {
        client = new GrokBotClient();
        ownsClient = true;
    }
    scope (exit)
        if (ownsClient)
            client.close();

    try
    {
        switch (door.detail)
        {
        case "status":
            res.text = client.statusJson().toPrettyString(JSONOptions.doNotEscapeSlashes);
            res.outcome = Outcome.ok;
            res.exitCode = 0;
            return res;

        case "listAgents":
            auto agents = client.listAgents(false);
            JSONValue arr = JSONValue(JSONValue[].init);
            foreach (a; agents)
                arr.array ~= agentToJson(a);
            JSONValue outObj;
            outObj["agents"] = arr;
            res.text = outObj.toPrettyString(JSONOptions.doNotEscapeSlashes);
            res.outcome = Outcome.ok;
            res.exitCode = 0;
            return res;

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
            auto sent = client.sendPrompt(request.chatId, request.text, "",
                request.waitReply, request.timeoutSeconds > 0 ? request.timeoutSeconds : 120);
            res.sessionId = sent.target.id;
            res.delivery = sent.delivery;
            res.messageId = sent.messageId;
            if (sent.replyText.length)
                res.text = sent.replyText;
            else
            {
                JSONValue summary;
                summary["targetId"] = sent.target.id;
                summary["targetName"] = sent.target.name;
                summary["delivery"] = sent.delivery;
                if (sent.messageId.length)
                    summary["messageId"] = sent.messageId;
                res.text = summary.toPrettyString(JSONOptions.doNotEscapeSlashes);
            }
            if (sent.delivery == "accepted")
            {
                res.outcome = Outcome.ok;
                res.exitCode = 0;
            }
            else
            {
                res.outcome = Outcome.failed;
                res.message = "sendPrompt returned without a confirmed messageId (delivery unknown; check the thread before resending).";
            }
            return res;

        case "getTranscriptTail":
            if (!request.chatId.length)
            {
                res.outcome = Outcome.failed;
                res.message = "Grok Bot read-thread needs --chat-id <bot-or-group-name-or-id>.";
                return res;
            }
            auto delta = client.getTranscriptTail(request.chatId, request.limit, request.afterEntryId);
            res.sessionId = delta.target.id;
            JSONValue outObj;
            outObj["targetId"] = delta.target.id;
            outObj["targetName"] = delta.target.name;
            outObj["cursor"] = delta.cursor;
            outObj["entryCount"] = cast(long) delta.entryCount;
            outObj["gapReset"] = delta.gapReset;
            JSONValue arr = JSONValue(JSONValue[].init);
            foreach (e; delta.entries)
                arr.array ~= e;
            outObj["entries"] = arr;
            res.text = outObj.toPrettyString(JSONOptions.doNotEscapeSlashes);
            res.outcome = Outcome.ok;
            res.exitCode = 0;
            return res;

        case "getThread":
            if (!request.chatId.length || !request.threadRootId.length)
            {
                res.outcome = Outcome.failed;
                res.message = "Grok Bot get-thread needs --chat-id and --after/--entry root id.";
                return res;
            }
            res.text = client.getThread(request.chatId, request.threadRootId)
                .toPrettyString(JSONOptions.doNotEscapeSlashes);
            res.outcome = Outcome.ok;
            res.exitCode = 0;
            return res;

        default:
            res.outcome = Outcome.unavailable;
            res.message = "Unknown gateway method '" ~ door.detail ~ "'.";
            return res;
        }
    }
    catch (GrokBotSessionError exc)
    {
        res.outcome = Outcome.unavailable;
        res.message = exc.code ~ ": " ~ redactSecrets(exc.msg);
        return res;
    }
    catch (GrokBotGatewayError exc)
    {
        res.delivery = exc.delivery;
        if (exc.status == 401 || exc.status == 403)
            res.outcome = Outcome.auth;
        else if (exc.status == 429 || looksLikeQuota(exc.msg))
            res.outcome = Outcome.quota;
        else if (exc.delivery == "unknown")
            res.outcome = Outcome.failed;
        else
            res.outcome = Outcome.failed;
        res.message = exc.msg;
        return res;
    }
    catch (Exception exc)
    {
        res.outcome = Outcome.failed;
        res.message = redactSecrets(exc.msg);
        return res;
    }
}

private JSONValue parseJsonOrRaw(string text)
{
    if (!text.strip.length)
        return parseJSON(`{}`);
    try
        return parseJSON(text);
    catch (Exception)
    {
        JSONValue v;
        v["raw"] = text.length > 1000 ? text[0 .. 1000] : text;
        return v;
    }
}

private string pickStr(JSONValue obj, string[] keys...)
{
    if (obj.type != JSONType.object)
        return "";
    foreach (k; keys)
        if (k in obj && obj[k].type == JSONType.string && obj[k].str.length)
            return obj[k].str;
    return "";
}

private string errorDetail(JSONValue data, int status)
{
    auto d = pickStr(data, "message", "error", "raw");
    if (!d.length)
        d = "HTTP " ~ to!string(status);
    if (d.length > 300)
        d = d[0 .. 300];
    return redactSecrets(d);
}

private string lastEntryId(JSONValue[] entries, string fallback)
{
    for (ptrdiff_t i = cast(ptrdiff_t) entries.length - 1; i >= 0; i--)
    {
        auto id = entryId(entries[i]);
        if (id.length)
            return id;
    }
    return fallback;
}

unittest
{
    import std.process : environment;

    auto prevTest = environment.get("AGENT_BUS_GROK_BOT_TEST", "");
    auto prevUrl = environment.get("GROK_BOT_GATEWAY_URL", "");
    auto prevTok = environment.get("GROK_BOT_GATEWAY_TOKEN", "");
    auto prevAccess = environment.get("CURSOR_ACCESS_TOKEN", "");
    auto prevApi = environment.get("CURSOR_API_BASE_URL", "");
    scope (exit)
    {
        if (prevTest.length) environment["AGENT_BUS_GROK_BOT_TEST"] = prevTest; else environment.remove("AGENT_BUS_GROK_BOT_TEST");
        if (prevUrl.length) environment["GROK_BOT_GATEWAY_URL"] = prevUrl; else environment.remove("GROK_BOT_GATEWAY_URL");
        if (prevTok.length) environment["GROK_BOT_GATEWAY_TOKEN"] = prevTok; else environment.remove("GROK_BOT_GATEWAY_TOKEN");
        if (prevAccess.length) environment["CURSOR_ACCESS_TOKEN"] = prevAccess; else environment.remove("CURSOR_ACCESS_TOKEN");
        if (prevApi.length) environment["CURSOR_API_BASE_URL"] = prevApi; else environment.remove("CURSOR_API_BASE_URL");
    }
    environment["AGENT_BUS_GROK_BOT_TEST"] = "1";
    environment["GROK_BOT_GATEWAY_URL"] = "http://127.0.0.1:49999";
    environment["GROK_BOT_GATEWAY_TOKEN"] = "tok-unit";
    environment["CURSOR_ACCESS_TOKEN"] = "acc-unit";
    environment["CURSOR_API_BASE_URL"] = "http://127.0.0.1:49999";

    int tailCalls;
    bool hibernatedOnce;
    string lastNonce;
    auto client = new GrokBotClient("", (string url, const(string[string]) hdrs, string body, long timeoutMs) {
        HttpResponse r;
        r.status = 200;
        if (url.indexOf("/api/listAgents") >= 0)
        {
            if (!hibernatedOnce)
            {
                hibernatedOnce = true;
                r.status = 417;
                r.headers["x-anyrun-error-source"] = "anyrun-proxy";
                r.headers["x-anyrun-failure-reason"] = "pod_hibernated";
                r.body = `{"error":"hibernated"}`;
                return r;
            }
            r.body = `{"agents":[{"id":"bot-1","name":"General","title":"General","isGroup":false}]}`;
        }
        else if (url.indexOf("EnsureSandBox") >= 0)
        {
            r.body = `{"gatewayUrl":"http://127.0.0.1:49999","gatewayToken":"tok-fresh"}`;
        }
        else if (url.indexOf("/api/sendPrompt") >= 0)
        {
            auto req = parseJSON(body);
            lastNonce = req["clientNonce"].str;
            r.body = `{"accepted":true}`;
        }
        else if (url.indexOf("/api/getAgentTranscriptTail") >= 0)
        {
            tailCalls++;
            if (tailCalls == 1)
                r.body = `{"entries":[{"id":"e-1","clientNonce":"` ~ lastNonce ~ `","text":"hello"}]}`;
            else
                r.body = `{"entries":[{"id":"e-1","clientNonce":"` ~ lastNonce ~ `","text":"hello"},{"id":"e-2","kind":"send-message","message":{"type":"text","content":"world"}}]}`;
        }
        return r;
    });

    // listAgents triggers 417 pod_hibernated -> EnsureSandBox -> retry.
    auto bots = client.listAgents();
    assert(bots.length == 1 && bots[0].name == "General");

    // sendPrompt with `{accepted:true}` resolves receipt via nonce lookup, then waitReply gets bot answer.
    auto sent = client.sendPrompt("General", "hello", "", true, 5);
    assert(sent.delivery == "accepted" && sent.messageId == "e-1");
    assert(sent.replyText == "world" && sent.replyEntryId == "e-2");

    // Delta cursor works cleanly.
    auto delta = client.getTranscriptTail("General", 40, "e-1");
    assert(delta.entryCount == 1 && !delta.gapReset && delta.cursor == "e-2");
    auto reset = client.getTranscriptTail("General", 40, "missing-id");
    assert(reset.gapReset && reset.entryCount == 2);
}
