module agentbus.grokbot_session;

// Native Grok Bot desktop session loader and strict credential URL policy.
//
// Reads the desktop app's existing signed-in state under %APPDATA%\Grok Bot
// (Windows), ~/Library/Application Support/Grok Bot (macOS), or
// $XDG_CONFIG_HOME/Grok Bot (Linux). On Windows, decryption uses Win32 DPAPI
// (CryptUnprotectData) and CNG AES-256-GCM (BCryptDecrypt) directly in-process
// with zero PowerShell or Node startup. Tokens are never logged or printed.

import std.base64 : Base64;
import std.file : exists, readText;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.process : environment;
import std.regex : regex, replaceAll;
import std.stdio : stderr;
import std.string : endsWith, indexOf, startsWith, strip, toLower;

class GrokBotSessionError : Exception
{
    string code;

    this(string code, string message, string file = __FILE__, size_t line = __LINE__)
    {
        this.code = code;
        super(message, file, line);
    }
}

struct GrokBotDesktopStatus
{
    bool present;
    string appVersion;
    bool signedIn;
    long pid;
}

struct GrokBotGatewaySession
{
    string gatewayUrl;
    string gatewayToken;
    string[string] gatewayHeaders;
    string source; // "env" | "descriptor" | "access-token" | "sand-secrets"
    int descriptorVersion;
    string accountKey;
    string accessToken;
    string teamId;
    /// Optional unix-ms expiry hints recorded by Grok Bot descriptor v4.
    long authorizationRefreshAtMs;
    long portTokenRefreshAtMs;
}

/// Non-secret diagnostic snapshot safe to print in CLI output and logs.
struct GrokBotSessionInspection
{
    bool descriptorPresent;
    bool descriptorUsable;
    int descriptorVersion;
    string gatewayHost;
    string source;
    bool hasAppCredentials;
    string errorCode;
    string errorMessage;
    GrokBotDesktopStatus desktop;
}

private __gshared bool[string] warnedKeys;

private void warnOnce(string key, string message)
{
    synchronized
    {
        if (key in warnedKeys)
            return;
        warnedKeys[key] = true;
    }
    stderr.writeln(message);
}

private bool truthyEnv(string name)
{
    auto v = environment.get(name, "").strip.toLower;
    return v == "1" || v == "true" || v == "yes";
}

private bool isLocalHostname(string host)
{
    auto h = host.strip.toLower;
    if (h.startsWith("[") && h.endsWith("]"))
        h = h[1 .. $ - 1];
    return h == "localhost" || h == "127.0.0.1" || h == "::1";
}

private bool isCursorApiHostname(string host)
{
    auto h = host.strip.toLower;
    if (!h.length)
        return false;
    return h == "cursor.sh" || h == "cursor.com"
        || h.endsWith(".cursor.sh") || h.endsWith(".cursor.com");
}

private bool isCursorGatewayHostname(string host)
{
    auto h = host.strip.toLower;
    return isCursorApiHostname(h) || h.endsWith(".cursorvm.com");
}

/// Parsed URL components for policy checks and WinHTTP dispatch.
struct ParsedUrl
{
    string scheme;
    string host;
    ushort port;
    string pathAndQuery;
    bool hasUserInfo;
    bool valid;
}

ParsedUrl parseUrl(string rawUrl)
{
    ParsedUrl u;
    auto s = rawUrl.strip;
    auto schemeEnd = s.indexOf("://");
    if (schemeEnd <= 0)
        return u;
    u.scheme = s[0 .. schemeEnd].toLower;
    auto rest = s[schemeEnd + 3 .. $];

    auto slash = rest.indexOf('/');
    auto query = rest.indexOf('?');
    auto hash = rest.indexOf('#');
    size_t authEnd = rest.length;
    if (slash >= 0 && cast(size_t) slash < authEnd)
        authEnd = cast(size_t) slash;
    if (query >= 0 && cast(size_t) query < authEnd)
        authEnd = cast(size_t) query;
    if (hash >= 0 && cast(size_t) hash < authEnd)
        authEnd = cast(size_t) hash;

    auto authority = rest[0 .. authEnd];
    if (!authority.length)
        return u;
    if (authority.indexOf('@') >= 0)
    {
        u.hasUserInfo = true;
        return u;
    }

    if (authority.startsWith("["))
    {
        auto close = authority.indexOf(']');
        if (close <= 1)
            return u;
        u.host = authority[1 .. close].toLower;
        auto afterBracket = authority[close + 1 .. $];
        if (afterBracket.startsWith(":"))
        {
            import std.conv : to;
            try
                u.port = to!ushort(afterBracket[1 .. $]);
            catch (Exception)
                return u;
        }
        else if (afterBracket.length)
            return u;
    }
    else
    {
        auto colon = authority.indexOf(':');
        if (colon >= 0)
        {
            import std.conv : to;
            u.host = authority[0 .. colon].toLower;
            try
                u.port = to!ushort(authority[colon + 1 .. $]);
            catch (Exception)
                return u;
        }
        else
            u.host = authority.toLower;
    }
    if (!u.host.length)
        return u;
    if (u.port == 0)
        u.port = u.scheme == "https" ? 443 : (u.scheme == "http" ? 80 : 0);

    auto pathStart = authEnd;
    auto pathEnd = rest.length;
    if (hash >= 0 && cast(size_t) hash >= pathStart && cast(size_t) hash < pathEnd)
        pathEnd = cast(size_t) hash;
    u.pathAndQuery = pathStart < pathEnd ? rest[pathStart .. pathEnd] : "/";
    if (!u.pathAndQuery.startsWith("/"))
        u.pathAndQuery = "/" ~ u.pathAndQuery;
    u.valid = true;
    return u;
}

string urlHostOnly(string rawUrl)
{
    auto p = parseUrl(rawUrl);
    return p.valid ? p.host : "";
}

/// Validates gateway/backend URLs so credentials are never sent to unexpected hosts.
/// Mirrors `grok-bot-cli/src/core/url-policy.js`.
string assertAllowedCredentialUrl(string rawUrl, string kind = "gateway")
{
    auto label = kind == "backend" ? "backend URL" : "gateway URL";
    auto p = parseUrl(rawUrl);
    if (p.hasUserInfo)
        throw new GrokBotSessionError("INVALID_URL", "Rejected " ~ label ~ ": userinfo is not allowed.");
    if (!p.valid)
        throw new GrokBotSessionError("INVALID_URL", "Invalid " ~ label ~ ".");

    auto normalized = rawUrl.strip;
    while (normalized.endsWith("/"))
        normalized = normalized[0 .. $ - 1];

    if (truthyEnv("AGENT_BUS_GROK_BOT_TEST") || truthyEnv("GROK_BOT_TEST"))
    {
        if (!isLocalHostname(p.host) || (p.scheme != "http" && p.scheme != "https"))
            throw new GrokBotSessionError("INVALID_URL",
                "Rejected " ~ label ~ " host \"" ~ p.host ~ "\": test mode allows http(s) loopback only.");
        return normalized;
    }

    if (truthyEnv("GROK_BOT_ALLOW_ANY_GATEWAY"))
    {
        warnOnce("ALLOW_ANY", "warning: GROK_BOT_ALLOW_ANY_GATEWAY is set; credential host checks are disabled.");
        return normalized;
    }

    if (isLocalHostname(p.host))
    {
        if (kind == "backend")
            throw new GrokBotSessionError("INVALID_URL",
                "Rejected backend URL host \"" ~ p.host ~ "\". EnsureSandBox backends must be https on *.cursor.sh / *.cursor.com.");
        if (!truthyEnv("GROK_BOT_ALLOW_LOCAL_GATEWAY"))
            throw new GrokBotSessionError("INVALID_URL",
                "Rejected " ~ label ~ " host \"" ~ p.host ~ "\". Set GROK_BOT_ALLOW_LOCAL_GATEWAY=1 to permit loopback gateways.");
        if (p.scheme != "http" && p.scheme != "https")
            throw new GrokBotSessionError("INVALID_URL", "Rejected " ~ label ~ ": local gateways must use http or https.");
        warnOnce("ALLOW_LOCAL", "warning: GROK_BOT_ALLOW_LOCAL_GATEWAY is set; credentials may be sent to a loopback gateway.");
        return normalized;
    }

    if (p.scheme != "https")
        throw new GrokBotSessionError("INVALID_URL", "Rejected " ~ label ~ ": only https is allowed (got " ~ p.scheme ~ ").");

    bool allowed = kind == "backend" ? isCursorApiHostname(p.host) : isCursorGatewayHostname(p.host);
    if (!allowed)
    {
        auto expected = kind == "backend"
            ? "*.cursor.sh / *.cursor.com"
            : "*.cursor.sh / *.cursor.com / *.cursorvm.com";
        throw new GrokBotSessionError("INVALID_URL",
            "Rejected " ~ label ~ " host \"" ~ p.host ~ "\". Expected " ~ expected ~ ".");
    }
    return normalized;
}

/// Redacts Authorization headers, cookies, Bearer tokens, and named secret JSON fields.
string redactSecrets(string text)
{
    string s = text;
    static immutable pCookie = regex(`(?i)((?:set-cookie|cookie)\s*[:=]\s*)([^\n;]+?)`);
    static immutable pAuth = regex(`(?i)((?:authorization|proxy-authorization)\s*[:=]\s*)(\S+(?:\s+\S+)?)`);
    static immutable pBearer = regex(`(?i)Bearer\s+[A-Za-z0-9._+/=-]+`);
    static immutable pJson = regex(`(?i)(["']?(?:authorization|gatewayToken|gateway_token|access_token|accessToken|refresh_token|refreshToken|token|x-anyrun-network-token|cookie|set-cookie)["']?\s*[:=]\s*["']?)([^"',\s}]+)`);
    static immutable pAnyrun = regex(`(?i)(x-anyrun-network-token\s*[=:]\s*)(\S+)`);
    s = replaceAll(s, pCookie, "$1<redacted>");
    s = replaceAll(s, pAuth, "$1<redacted>");
    s = replaceAll(s, pBearer, "Bearer <redacted>");
    s = replaceAll(s, pJson, "$1<redacted>");
    s = replaceAll(s, pAnyrun, "$1<redacted>");
    return s;
}

string grokBotAppDataPath(string overrideDir = "")
{
    if (overrideDir.length)
        return overrideDir;
    auto envOverride = environment.get("AGENT_BUS_GROK_BOT_APPDATA", "");
    if (envOverride.length)
        return envOverride;
    version (Windows)
    {
        auto appData = environment.get("APPDATA", "");
        if (appData.length)
            return buildPath(appData, "Grok Bot");
        auto profile = environment.get("USERPROFILE", "");
        return buildPath(profile, "AppData", "Roaming", "Grok Bot");
    }
    else version (OSX)
    {
        return buildPath(environment.get("HOME", "."), "Library", "Application Support", "Grok Bot");
    }
    else
    {
        auto xdg = environment.get("XDG_CONFIG_HOME", "");
        if (xdg.length)
            return buildPath(xdg, "Grok Bot");
        return buildPath(environment.get("HOME", "."), ".config", "Grok Bot");
    }
}

string gatewayDescriptorPath(string appDataDir = "")
{
    return buildPath(grokBotAppDataPath(appDataDir), "gateway-descriptor.json");
}

GrokBotDesktopStatus readDesktopStatus(string appDataDir = "")
{
    GrokBotDesktopStatus status;
    auto path = buildPath(grokBotAppDataPath(appDataDir), "desktop-status.json");
    if (!exists(path))
        return status;
    try
    {
        auto j = parseJSON(readText(path));
        if (j.type != JSONType.object)
            return status;
        status.present = true;
        if ("appVersion" in j && j["appVersion"].type == JSONType.string)
            status.appVersion = j["appVersion"].str;
        if ("signedIn" in j)
            status.signedIn = j["signedIn"].type == JSONType.true_;
        if ("pid" in j && j["pid"].type == JSONType.integer)
            status.pid = j["pid"].integer;
    }
    catch (Exception)
    {
    }
    return status;
}

/// Extracts the base64-encoded encrypted payload from `gateway-descriptor.json`
/// versions 1, 2, 3, and 4 (plus forward-compatible v5+ `entries` maps).
string extractEncryptedDescriptorPayload(JSONValue wrapped, out int versionNum, string preferredAccountKey = "")
{
    if (wrapped.type != JSONType.object)
        throw new GrokBotSessionError("MISSING_ENCRYPTED_PAYLOAD",
            "Grok Bot gateway descriptor must be a JSON object.");

    versionNum = 1;
    if ("version" in wrapped)
    {
        if (wrapped["version"].type != JSONType.integer)
            throw new GrokBotSessionError("UNSUPPORTED_VERSION",
                "Grok Bot gateway descriptor version is not an integer.");
        versionNum = cast(int) wrapped["version"].integer;
    }

    if (versionNum == 1)
    {
        if ("encrypted" in wrapped && wrapped["encrypted"].type == JSONType.string && wrapped["encrypted"].str.length)
            return wrapped["encrypted"].str;
        throw new GrokBotSessionError("MISSING_ENCRYPTED_PAYLOAD",
            "Grok Bot gateway descriptor v1 is missing an encrypted payload.");
    }

    if (versionNum >= 2)
    {
        if ("entries" !in wrapped || wrapped["entries"].type != JSONType.object)
        {
            if (versionNum > 4)
                throw new GrokBotSessionError("UNSUPPORTED_VERSION",
                    "Unsupported Grok Bot gateway descriptor version " ~ integerToStr(versionNum) ~ ".");
            throw new GrokBotSessionError("EMPTY_ENTRIES",
                "Grok Bot gateway descriptor has no saved gateway entries.");
        }

        auto entries = wrapped["entries"].object;
        if (entries.length == 0)
            throw new GrokBotSessionError("EMPTY_ENTRIES",
                "Grok Bot gateway descriptor has no saved gateway entries.");

        string pickEncrypted(JSONValue entry)
        {
            if (entry.type == JSONType.object && "encrypted" in entry
                && entry["encrypted"].type == JSONType.string && entry["encrypted"].str.length)
                return entry["encrypted"].str;
            throw new GrokBotSessionError("MISSING_ENCRYPTED_PAYLOAD",
                "Grok Bot gateway descriptor entry is missing an encrypted payload.");
        }

        if (entries.length == 1)
        {
            foreach (k, v; entries)
                return pickEncrypted(v);
        }

        if (preferredAccountKey.length)
        {
            if (auto hit = preferredAccountKey in entries)
                return pickEncrypted(*hit);
        }

        foreach (activeField; ["active", "activeKey", "activeEntry"])
        {
            if (activeField in wrapped && wrapped[activeField].type == JSONType.string)
            {
                if (auto hit = wrapped[activeField].str in entries)
                    return pickEncrypted(*hit);
            }
        }

        // Fall back to strictly newest savedAtMs if unambiguous.
        bool hasBest;
        bool tied;
        long bestMs = long.min;
        JSONValue bestVal;
        foreach (k, v; entries)
        {
            if (v.type == JSONType.object && "savedAtMs" in v && v["savedAtMs"].type == JSONType.integer)
            {
                auto ms = v["savedAtMs"].integer;
                if (!hasBest || ms > bestMs)
                {
                    hasBest = true;
                    tied = false;
                    bestMs = ms;
                    bestVal = v;
                }
                else if (ms == bestMs)
                {
                    tied = true;
                }
            }
        }
        if (hasBest && !tied)
            return pickEncrypted(bestVal);

        throw new GrokBotSessionError("AMBIGUOUS_ENTRIES",
            "Grok Bot gateway descriptor has multiple saved gateway entries and no unambiguous active selection.");
    }

    throw new GrokBotSessionError("UNSUPPORTED_VERSION",
        "Unsupported Grok Bot gateway descriptor version " ~ integerToStr(versionNum) ~ ".");
}

private string integerToStr(int v)
{
    import std.conv : to;
    return to!string(v);
}

private string[string] normalizeHeaders(JSONValue j)
{
    string[string] outMap;
    if (j.type != JSONType.object)
        return outMap;
    foreach (k, v; j.object)
    {
        if (v.type == JSONType.string && v.str.length)
            outMap[k.toLower] = v.str;
    }
    return outMap;
}

private string activeAccountKeyUnsafe(string appDataDir)
{
    auto path = buildPath(grokBotAppDataPath(appDataDir), "sand-secrets.json");
    if (!exists(path))
        return "";
    try
    {
        auto stored = parseJSON(readText(path));
        if (stored.type != JSONType.object)
            return "";
        if ("cursor-accounts" !in stored || stored["cursor-accounts"].type != JSONType.string)
            return "";
        auto accounts = parseJSON(stored["cursor-accounts"].str);
        if (accounts.type == JSONType.object && "active" in accounts && accounts["active"].type == JSONType.string)
            return accounts["active"].str;
    }
    catch (Exception)
    {
    }
    return "";
}

string[string] envGatewayHeaders()
{
    string[string] outMap;
    auto raw = environment.get("GROK_BOT_GATEWAY_HEADERS", "").strip;
    if (!raw.length)
        return outMap;
    auto j = parseJSON(raw);
    if (j.type != JSONType.object)
        throw new GrokBotSessionError("INVALID_HEADERS", "GROK_BOT_GATEWAY_HEADERS must be a JSON object.");
    return normalizeHeaders(j);
}

string[string] mergeHeaders(const(string[string]) base, const(string[string]) overrides)
{
    string[string] merged;
    foreach (k, v; base)
        merged[k.toLower] = v;
    foreach (k, v; overrides)
        merged[k.toLower] = v;
    return merged;
}

GrokBotGatewaySession loadCachedGatewaySession(string appDataDir = "")
{
    auto path = gatewayDescriptorPath(appDataDir);
    if (!exists(path))
        throw new GrokBotSessionError("NO_SESSION", "Grok Bot gateway-descriptor.json was not found at " ~ path ~ ".");

    JSONValue wrapped;
    try
        wrapped = parseJSON(readText(path));
    catch (Exception exc)
        throw new GrokBotSessionError("INVALID_DESCRIPTOR", "Could not parse gateway-descriptor.json: " ~ exc.msg);

    auto preferredKey = activeAccountKeyUnsafe(appDataDir);
    int versionNum;
    auto encrypted = extractEncryptedDescriptorPayload(wrapped, versionNum, preferredKey);
    auto clear = decryptAppSecret(encrypted, appDataDir);
    scope (exit)
        wipeString(clear);

    JSONValue desc;
    try
        desc = parseJSON(clear);
    catch (Exception)
        throw new GrokBotSessionError("INCOMPLETE_DESCRIPTOR", "Decrypted Grok Bot gateway descriptor is not valid JSON.");

    string baseUrl;
    foreach (key; ["baseUrl", "gatewayUrl", "gateway_url"])
        if (key in desc && desc[key].type == JSONType.string && desc[key].str.length)
        {
            baseUrl = desc[key].str;
            break;
        }
    string token;
    foreach (key; ["token", "gatewayToken", "gateway_token"])
        if (key in desc && desc[key].type == JSONType.string && desc[key].str.length)
        {
            token = desc[key].str;
            break;
        }
    if (!baseUrl.length || !token.length)
        throw new GrokBotSessionError("INCOMPLETE_DESCRIPTOR", "Decrypted Grok Bot gateway descriptor is incomplete.");

    GrokBotGatewaySession session;
    session.gatewayUrl = assertAllowedCredentialUrl(baseUrl, "gateway");
    session.gatewayToken = token;
    if ("headers" in desc)
        session.gatewayHeaders = mergeHeaders(normalizeHeaders(desc["headers"]), envGatewayHeaders());
    else
        session.gatewayHeaders = envGatewayHeaders();
    session.source = "descriptor";
    session.descriptorVersion = versionNum;
    session.accountKey = preferredKey;
    if ("authorizationRefreshAtMs" in desc && desc["authorizationRefreshAtMs"].type == JSONType.integer)
        session.authorizationRefreshAtMs = desc["authorizationRefreshAtMs"].integer;
    if ("portTokenRefreshAtMs" in desc && desc["portTokenRefreshAtMs"].type == JSONType.integer)
        session.portTokenRefreshAtMs = desc["portTokenRefreshAtMs"].integer;
    return session;
}

bool loadActiveAppCredentials(string appDataDir, out string accessToken, out string accountKey,
    out string teamId, string expectedAccountKey = "")
{
    accessToken = "";
    accountKey = "";
    teamId = "";
    auto path = buildPath(grokBotAppDataPath(appDataDir), "sand-secrets.json");
    if (!exists(path))
        return false;

    auto stored = parseJSON(readText(path));
    if (stored.type != JSONType.object)
        return false;
    if ("version" in stored && stored["version"].type == JSONType.integer && stored["version"].integer != 1)
        throw new GrokBotSessionError("UNSUPPORTED_CREDENTIALS", "Unsupported Grok Bot account storage version.");
    if ("cursor-accounts" !in stored || stored["cursor-accounts"].type != JSONType.string)
        return false;
    auto accounts = parseJSON(stored["cursor-accounts"].str);
    if (accounts.type != JSONType.object || "active" !in accounts || accounts["active"].type != JSONType.string)
        return false;
    if ("accounts" !in accounts || accounts["accounts"].type != JSONType.object)
        return false;

    auto active = accounts["active"].str;
    auto entryPtr = active in accounts["accounts"].object;
    if (entryPtr is null || entryPtr.type != JSONType.object)
        return false;
    if (expectedAccountKey.length && active != expectedAccountKey)
        throw new GrokBotSessionError("ACCOUNT_CHANGED", "Grok Bot active account changed; reconnect refused.");

    auto encTokenPtr = "cursor-access-token" in entryPtr.object;
    if (encTokenPtr is null || encTokenPtr.type != JSONType.string || !encTokenPtr.str.length)
        throw new GrokBotSessionError("INCOMPLETE_CREDENTIALS", "Grok Bot active account has no access token.");

    accessToken = decryptAppSecret(encTokenPtr.str, appDataDir).strip;
    if (!accessToken.length)
        throw new GrokBotSessionError("INCOMPLETE_CREDENTIALS", "Grok Bot active account has no access token.");

    if (auto encTeamPtr = "cursor-selected-team-id" in entryPtr.object)
    {
        if (encTeamPtr.type == JSONType.string && encTeamPtr.str.length)
        {
            teamId = decryptAppSecret(encTeamPtr.str, appDataDir).strip;
            if (!isPositiveDecimalInt(teamId))
                throw new GrokBotSessionError("INVALID_TEAM", "Grok Bot active account has an invalid selected team.");
        }
    }
    accountKey = active;
    return true;
}

private bool isPositiveDecimalInt(string s)
{
    if (!s.length || s[0] < '1' || s[0] > '9')
        return false;
    foreach (ch; s)
        if (ch < '0' || ch > '9')
            return false;
    return true;
}

/// Read-only, non-secret diagnostic summary of the local Grok Bot desktop state.
GrokBotSessionInspection inspectGrokBotSession(string appDataDir = "")
{
    GrokBotSessionInspection info;
    info.desktop = readDesktopStatus(appDataDir);
    info.descriptorPresent = exists(gatewayDescriptorPath(appDataDir));
    if (info.descriptorPresent)
    {
        try
        {
            auto s = loadCachedGatewaySession(appDataDir);
            info.descriptorUsable = true;
            info.descriptorVersion = s.descriptorVersion;
            info.gatewayHost = urlHostOnly(s.gatewayUrl);
            info.source = s.source;
        }
        catch (GrokBotSessionError exc)
        {
            info.errorCode = exc.code;
            info.errorMessage = redactSecrets(exc.msg);
        }
        catch (Exception exc)
        {
            info.errorCode = "UNUSABLE_SESSION";
            info.errorMessage = redactSecrets(exc.msg);
        }
    }
    info.hasAppCredentials = activeAccountKeyUnsafe(appDataDir).length > 0;
    return info;
}

private void wipeString(ref string s)
{
    // Best-effort clear of mutable backing buffers we allocated.
    s = "";
}

private void wipeBytes(ubyte[] buf)
{
    foreach (ref b; buf)
        b = 0;
}

version (Windows)
{
    import core.sys.windows.bcrypt;
    import core.sys.windows.winbase : LocalFree;
    import core.sys.windows.wincrypt : DATA_BLOB;
    import core.sys.windows.windef : BOOL, DWORD, LPWSTR, PUCHAR, PVOID, ULONG;

    private extern (Windows) nothrow @nogc BOOL CryptUnprotectData(
        DATA_BLOB* pDataIn,
        LPWSTR* ppszDataDescr,
        DATA_BLOB* pOptionalEntropy,
        PVOID pvReserved,
        void* pPromptStruct,
        DWORD dwFlags,
        DATA_BLOB* pDataOut);

    private enum uint CRYPTPROTECT_UI_FORBIDDEN = 0x1;

    private ubyte[] dpapiUnprotect(const(ubyte)[] blob)
    {
        DATA_BLOB inBlob;
        inBlob.cbData = cast(DWORD) blob.length;
        inBlob.pbData = cast(ubyte*) blob.ptr;
        DATA_BLOB outBlob;
        if (!CryptUnprotectData(&inBlob, null, null, null, null, CRYPTPROTECT_UI_FORBIDDEN, &outBlob))
            throw new GrokBotSessionError("DECRYPT_FAILED", "Windows DPAPI CryptUnprotectData failed.");
        scope (exit)
            if (outBlob.pbData !is null)
                LocalFree(outBlob.pbData);
        auto key = new ubyte[outBlob.cbData];
        key[] = outBlob.pbData[0 .. outBlob.cbData];
        return key;
    }

    private ubyte[] readWindowsSafeStorageKey(string appDataDir)
    {
        auto path = buildPath(grokBotAppDataPath(appDataDir), "Local State");
        if (!exists(path))
            throw new GrokBotSessionError("MISSING_SAFE_STORAGE_KEY",
                "Grok Bot Local State file was not found.");
        JSONValue j;
        try
            j = parseJSON(readText(path));
        catch (Exception)
            throw new GrokBotSessionError("MISSING_SAFE_STORAGE_KEY",
                "Grok Bot Local State is not valid JSON.");
        if ("os_crypt" !in j || j["os_crypt"].type != JSONType.object
            || "encrypted_key" !in j["os_crypt"] || j["os_crypt"]["encrypted_key"].type != JSONType.string)
            throw new GrokBotSessionError("MISSING_SAFE_STORAGE_KEY",
                "Grok Bot Local State has no os_crypt.encrypted_key.");
        auto raw = Base64.decode(j["os_crypt"]["encrypted_key"].str);
        if (raw.length <= 5 || cast(const(char)[]) raw[0 .. 5] != "DPAPI")
            throw new GrokBotSessionError("MISSING_SAFE_STORAGE_KEY",
                "Grok Bot Local State key does not start with DPAPI prefix.");
        return dpapiUnprotect(raw[5 .. $]);
    }

    /// Decrypts Chromium Windows Safe Storage string: `"v10" || nonce[12] || ct || tag[16]`.
    string decryptWindowsSafeStorageString(string encryptedBase64, const(ubyte)[] key)
    {
        ubyte[] raw;
        try
            raw = Base64.decode(encryptedBase64);
        catch (Exception)
            throw new GrokBotSessionError("DECRYPT_FAILED", "Safe Storage payload is not valid base64.");
        if (raw.length < 3 + 12 + 16 || cast(const(char)[]) raw[0 .. 3] != "v10")
            throw new GrokBotSessionError("DECRYPT_FAILED", "Unsupported Grok Bot Safe Storage format.");

        auto nonce = raw[3 .. 15];
        auto ciphertext = raw[15 .. $ - 16];
        auto tag = raw[$ - 16 .. $];

        BCRYPT_ALG_HANDLE hAlg = null;
        if (BCryptOpenAlgorithmProvider(&hAlg, BCRYPT_AES_ALGORITHM.ptr, null, 0) != 0)
            throw new GrokBotSessionError("DECRYPT_FAILED", "BCryptOpenAlgorithmProvider(AES) failed.");
        scope (exit)
            BCryptCloseAlgorithmProvider(hAlg, 0);

        wstring mode = BCRYPT_CHAIN_MODE_GCM;
        if (BCryptSetProperty(hAlg, BCRYPT_CHAINING_MODE.ptr,
            cast(PUCHAR) mode.ptr, cast(ULONG)((mode.length + 1) * wchar.sizeof), 0) != 0)
            throw new GrokBotSessionError("DECRYPT_FAILED", "BCryptSetProperty(GCM) failed.");

        BCRYPT_KEY_HANDLE hKey = null;
        if (BCryptGenerateSymmetricKey(hAlg, &hKey, null, 0,
            cast(PUCHAR) key.ptr, cast(ULONG) key.length, 0) != 0)
            throw new GrokBotSessionError("DECRYPT_FAILED", "BCryptGenerateSymmetricKey failed.");
        scope (exit)
            BCryptDestroyKey(hKey);

        BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO authInfo;
        BCRYPT_INIT_AUTH_MODE_INFO(authInfo);
        authInfo.pbNonce = cast(PUCHAR) nonce.ptr;
        authInfo.cbNonce = cast(ULONG) nonce.length;
        authInfo.pbTag = cast(PUCHAR) tag.ptr;
        authInfo.cbTag = cast(ULONG) tag.length;

        auto plain = new ubyte[ciphertext.length];
        ULONG outLen = 0;
        auto status = BCryptDecrypt(hKey,
            cast(PUCHAR) ciphertext.ptr, cast(ULONG) ciphertext.length,
            &authInfo, null, 0,
            plain.ptr, cast(ULONG) plain.length,
            &outLen, 0);
        if (status != 0)
        {
            wipeBytes(plain);
            throw new GrokBotSessionError("DECRYPT_FAILED",
                "AES-256-GCM decryption failed (tag mismatch or bad key).");
        }
        return cast(string) plain[0 .. outLen].idup;
    }

    string decryptAppSecret(string encryptedBase64, string appDataDir = "")
    {
        auto key = readWindowsSafeStorageKey(appDataDir);
        scope (exit)
            wipeBytes(key);
        return decryptWindowsSafeStorageString(encryptedBase64, key);
    }

    version (unittest)
    {
        private string encryptWindowsSafeStorageString(string plaintext, const(ubyte)[] key, const(ubyte)[12] nonce)
        {
            BCRYPT_ALG_HANDLE hAlg = null;
            assert(BCryptOpenAlgorithmProvider(&hAlg, BCRYPT_AES_ALGORITHM.ptr, null, 0) == 0);
            scope (exit)
                BCryptCloseAlgorithmProvider(hAlg, 0);
            wstring mode = BCRYPT_CHAIN_MODE_GCM;
            assert(BCryptSetProperty(hAlg, BCRYPT_CHAINING_MODE.ptr,
                cast(PUCHAR) mode.ptr, cast(ULONG)((mode.length + 1) * wchar.sizeof), 0) == 0);
            BCRYPT_KEY_HANDLE hKey = null;
            assert(BCryptGenerateSymmetricKey(hAlg, &hKey, null, 0,
                cast(PUCHAR) key.ptr, cast(ULONG) key.length, 0) == 0);
            scope (exit)
                BCryptDestroyKey(hKey);

            ubyte[16] tag;
            BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO authInfo;
            BCRYPT_INIT_AUTH_MODE_INFO(authInfo);
            authInfo.pbNonce = cast(PUCHAR) nonce.ptr;
            authInfo.cbNonce = cast(ULONG) nonce.length;
            authInfo.pbTag = tag.ptr;
            authInfo.cbTag = cast(ULONG) tag.length;

            auto pt = cast(const(ubyte)[]) plaintext;
            auto ct = new ubyte[pt.length];
            ULONG outLen = 0;
            assert(BCryptEncrypt(hKey, cast(PUCHAR) pt.ptr, cast(ULONG) pt.length,
                &authInfo, null, 0, ct.ptr, cast(ULONG) ct.length, &outLen, 0) == 0);

            ubyte[] combined;
            combined ~= cast(const(ubyte)[]) "v10";
            combined ~= nonce[];
            combined ~= ct[0 .. outLen];
            combined ~= tag[];
            return cast(string) Base64.encode(combined);
        }
    }
}
else
{
    string decryptAppSecret(string encryptedBase64, string appDataDir = "")
    {
        throw new GrokBotSessionError("UNSUPPORTED_PLATFORM",
            "Native Safe Storage decryption is implemented on Windows; use `gbot` CLI or GROK_BOT_GATEWAY_URL + GROK_BOT_GATEWAY_TOKEN on POSIX.");
    }
}

unittest
{
    // URL policy parity.
    assert(assertAllowedCredentialUrl("https://abc-pod-1.us12.cursorvm.com/", "gateway")
        == "https://abc-pod-1.us12.cursorvm.com");
    assert(assertAllowedCredentialUrl("https://api2.cursor.sh", "backend") == "https://api2.cursor.sh");
    assert(urlHostOnly("https://api2.cursor.sh/aiserver.v1") == "api2.cursor.sh");

    bool rejected;
    try
        assertAllowedCredentialUrl("https://abc.cursorvm.com", "backend");
    catch (GrokBotSessionError)
        rejected = true;
    assert(rejected, "cursorvm.com must be rejected for backend tokens");

    rejected = false;
    try
        assertAllowedCredentialUrl("https://evil.example.com", "gateway");
    catch (GrokBotSessionError)
        rejected = true;
    assert(rejected, "unknown host must be rejected");

    rejected = false;
    try
        assertAllowedCredentialUrl("https://user:pass@api2.cursor.sh", "gateway");
    catch (GrokBotSessionError)
        rejected = true;
    assert(rejected, "userinfo must be rejected");

    // Redaction.
    auto r = redactSecrets(`Authorization: Bearer secret123 {"gatewayToken":"tok_abc","ok":1}`);
    assert(r.indexOf("secret123") < 0 && r.indexOf("tok_abc") < 0 && r.indexOf("<redacted>") >= 0);
}

unittest
{
    int ver;
    auto v1 = parseJSON(`{"version":1,"encrypted":"AAA"}`);
    assert(extractEncryptedDescriptorPayload(v1, ver) == "AAA" && ver == 1);

    auto v4 = parseJSON(`{"version":4,"entries":{"acct-1":{"savedAtMs":100,"encrypted":"BBB"}}}`);
    assert(extractEncryptedDescriptorPayload(v4, ver) == "BBB" && ver == 4);

    auto multi = parseJSON(`{"version":4,"entries":{"a":{"savedAtMs":10,"encrypted":"E1"},"b":{"savedAtMs":20,"encrypted":"E2"}}}`);
    assert(extractEncryptedDescriptorPayload(multi, ver, "a") == "E1");
    assert(extractEncryptedDescriptorPayload(multi, ver) == "E2");

    bool emptyErr;
    try
        extractEncryptedDescriptorPayload(parseJSON(`{"version":4,"entries":{}}`), ver);
    catch (GrokBotSessionError exc)
        emptyErr = exc.code == "EMPTY_ENTRIES";
    assert(emptyErr);

    bool ambigErr;
    try
        extractEncryptedDescriptorPayload(
            parseJSON(`{"version":4,"entries":{"a":{"savedAtMs":50,"encrypted":"E1"},"b":{"savedAtMs":50,"encrypted":"E2"}}}`),
            ver);
    catch (GrokBotSessionError exc)
        ambigErr = exc.code == "AMBIGUOUS_ENTRIES";
    assert(ambigErr);
}

version (Windows) unittest
{
    ubyte[32] key;
    foreach (i; 0 .. 32)
        key[i] = cast(ubyte)(i * 7 + 3);
    ubyte[12] nonce = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
    const msg = `{"baseUrl":"https://demo.us12.cursorvm.com","token":"test-tok-123"}`;
    auto enc = encryptWindowsSafeStorageString(msg, key[], nonce);
    assert(decryptWindowsSafeStorageString(enc, key[]) == msg);

    // Tampered key must fail authentication tag verification.
    auto badKey = key;
    badKey[0] ^= 0xFF;
    bool failed;
    try
        decryptWindowsSafeStorageString(enc, badKey[]);
    catch (GrokBotSessionError exc)
        failed = exc.code == "DECRYPT_FAILED";
    assert(failed);
}
