module agentbus.quotareset;

// When a stalled session is worth checking again.
//
// Three sources, in order:
//   1. A reset time the harness reports: a read-only probe (Antigravity's
//      `/usage`), or the text of the quota answer itself.
//   2. The provider table, schemas/quota-resume/quota-providers.json5: the
//      smallest published window for that harness.
//   3. fallback_hours (24) when the harness is not in the table.
//
// Antigravity meters quota per model group. A probe that shows one group
// spent and another with headroom routes the resume to a model in the open
// group instead of waiting.

import core.time : Duration, days, hours, minutes, seconds;
import std.algorithm : canFind;
import std.conv : to;
import std.datetime : Clock, DateTime, LocalTime, SysTime, UTC;
import std.file : exists, readText;
import std.json : JSONType, JSONValue, parseJSON;
import std.regex : ctRegex, matchFirst;
import std.string : indexOf, strip, toLower;

import agentbus.json5 : Json5Error, parseJson5;

enum providersSchemaId = "agent-bus/quota-providers/1";

/// The table shipped with this build.
enum embeddedProviders = import("quota-providers.json5");

class ProvidersError : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__)
    {
        super(message, file, line);
    }
}

struct GroupDef
{
    string id;
    string match;
    string[] models;
}

struct Probe
{
    string kind;
    string[] argv;
    long timeoutSeconds = 60;
}

struct ProviderInfo
{
    string app;
    string label;
    long checkHours;
    Probe probe;
    GroupDef[] groups;
    string reported;
    string[] sources;

    bool hasProbe() const { return probe.kind.length > 0 && probe.argv.length > 0; }
}

struct ProviderTable
{
    long fallbackHours = 24;
    ProviderInfo[string] providers;
    string checked;
    /// "embedded" or the override file's path.
    string source;

    const(ProviderInfo)* find(string app) const
    {
        return app in providers;
    }
}

ProviderTable parseProviders(string text, string source)
{
    JSONValue root;
    try
        root = parseJson5(text);
    catch (Json5Error exc)
        throw new ProvidersError(source ~ " is not valid JSON5: " ~ exc.msg);
    if (root.type != JSONType.object || str(root, "schema") != providersSchemaId)
        throw new ProvidersError(source ~ " needs schema: \"" ~ providersSchemaId ~ "\".");
    ProviderTable table;
    table.source = source;
    table.checked = str(root, "checked");
    if ("fallback_hours" in root && root["fallback_hours"].type == JSONType.integer && root["fallback_hours"].integer > 0)
        table.fallbackHours = root["fallback_hours"].integer;
    if ("providers" !in root || root["providers"].type != JSONType.object)
        throw new ProvidersError(source ~ " needs a providers object.");
    foreach (app, item; root["providers"].object)
    {
        auto where = source ~ " provider '" ~ app ~ "'";
        if (item.type != JSONType.object)
            throw new ProvidersError(where ~ " must be an object.");
        ProviderInfo info;
        info.app = app;
        info.label = str(item, "label");
        info.reported = str(item, "reported");
        if ("check_hours" !in item || item["check_hours"].type != JSONType.integer || item["check_hours"].integer <= 0)
            throw new ProvidersError(where ~ " needs a positive check_hours.");
        info.checkHours = item["check_hours"].integer;
        info.sources = strings(item, "sources");
        if (info.sources.length == 0)
            throw new ProvidersError(where ~ " needs sources.");
        if ("probe" in item && item["probe"].type == JSONType.object)
        {
            auto probe = item["probe"];
            info.probe.kind = str(probe, "kind");
            info.probe.argv = strings(probe, "argv");
            if (info.probe.kind != "agy-usage-json")
                throw new ProvidersError(where ~ " probe.kind must be agy-usage-json.");
            if (info.probe.argv.length == 0)
                throw new ProvidersError(where ~ " probe needs argv.");
            if ("timeout_seconds" in probe && probe["timeout_seconds"].type == JSONType.integer)
                info.probe.timeoutSeconds = probe["timeout_seconds"].integer;
        }
        if ("groups" in item && item["groups"].type == JSONType.array)
            foreach (group; item["groups"].array)
            {
                GroupDef def;
                def.id = str(group, "id");
                def.match = str(group, "match");
                def.models = strings(group, "models");
                if (def.id.length == 0 || def.match.length == 0)
                    throw new ProvidersError(where ~ " each group needs id and match.");
                info.groups ~= def;
            }
        table.providers[app] = info;
    }
    return table;
}

/// The override beside the registry when present, else the embedded table.
ProviderTable loadProviders(string overridePath)
{
    if (overridePath.length && exists(overridePath))
        return parseProviders(readText(overridePath), overridePath);
    return parseProviders(embeddedProviders, "embedded");
}

/// `quota-resume.json5` -> `quota-providers.json5` in the same folder.
string providersPathFor(string registry)
{
    import std.path : buildPath, dirName;
    return buildPath(dirName(registry), "quota-providers.json5");
}

// ---------------------------------------------------------------------------
// Reset times in quota answers

/// Finds a reset time in a harness's quota answer or error. Understands an
/// ISO 8601 time near "reset", "try again", or "retry"; "in 2h 5m" and
/// "in 2 hours 5 minutes"; "Retry-After: 120"; a Unix time after "|" (Claude
/// Code's limit line); and a bare clock time ("resets 3pm", "try again at
/// 3:12 PM"), taken as the next such time in the machine's zone.
bool parseResetText(string text, SysTime now, out SysTime at)
{
    if (text.length == 0)
        return false;
    auto lower = text.toLower;

    // ISO 8601 with a zone, anywhere in a line that talks about resetting.
    enum isoRe = ctRegex!(`(\d{4}-\d{2}-\d{2}[t ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:z|[+-]\d{2}:?\d{2}))`);
    foreach (line; splitLines(lower))
    {
        if (!mentionsReset(line))
            continue;
        auto m = matchFirst(line, isoRe);
        if (!m.empty)
        {
            auto iso = m[1].dup;
            if (iso.length > 10 && iso[10] == ' ')
                iso[10] = 't';
            try
            {
                auto t = SysTime.fromISOExtString(iso.idup.toUpperT);
                if (t > now)
                {
                    at = t;
                    return true;
                }
            }
            catch (Exception)
            {
            }
        }
    }

    // Retry-After: seconds.
    enum retryAfterRe = ctRegex!(`retry-after["']?\s*[:=]\s*["']?(\d+)`);
    auto ra = matchFirst(lower, retryAfterRe);
    if (!ra.empty)
    {
        at = now + seconds(to!long(ra[1]));
        return true;
    }

    // Claude Code: "Claude AI usage limit reached|1765065600".
    enum epochRe = ctRegex!(`limit reached\|(\d{10})`);
    auto ep = matchFirst(lower, epochRe);
    if (!ep.empty)
    {
        at = SysTime.fromUnixTime(to!long(ep[1]), UTC());
        if (at > now)
            return true;
    }

    // "in 2 hours 5 minutes", "in 2h5m", "in 45 minutes", "in 3 days".
    enum inRe = ctRegex!(`(?:again|reset[s]?|retry|available)\s+in\s+((?:\d+\s*(?:days?|hours?|hrs?|minutes?|mins?|seconds?|secs?|d|h|m|s)(?![a-z])[\s,]*(?:and\s+)?)+)`);
    auto rel = matchFirst(lower, inRe);
    if (!rel.empty)
    {
        auto span = parseSpan(rel[1]);
        if (span > Duration.zero)
        {
            at = now + span;
            return true;
        }
    }

    // A clock time after reset/again: "resets 3pm", "try again at 3:12 pm".
    enum clockRe = ctRegex!(`(?:resets?|again|available)\s+(?:at\s+|after\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)?`);
    auto ck = matchFirst(lower, clockRe);
    if (!ck.empty && (ck[3].length || ck[2].length))
    {
        int hour = to!int(ck[1]);
        int minute = ck[2].length ? to!int(ck[2]) : 0;
        if (ck[3] == "pm" && hour < 12)
            hour += 12;
        if (ck[3] == "am" && hour == 12)
            hour = 0;
        if (hour <= 23 && minute <= 59)
        {
            auto local = now.toLocalTime;
            auto candidate = SysTime(DateTime(local.year, local.month, local.day, hour, minute, 0), LocalTime());
            if (candidate <= now)
                candidate += days(1);
            at = candidate;
            return true;
        }
    }
    return false;
}

private bool mentionsReset(string line)
{
    foreach (word; ["reset", "again", "retry", "available", "refresh"])
        if (line.indexOf(word) >= 0)
            return true;
    return false;
}

private string[] splitLines(string text)
{
    import std.string : lineSplitter;
    import std.array : array;
    return text.lineSplitter.array;
}

private string toUpperT(string iso)
{
    import std.string : toUpper;
    return iso.toUpper;
}

private Duration parseSpan(string text)
{
    enum partRe = ctRegex!(`(\d+)\s*(days?|hours?|hrs?|minutes?|mins?|seconds?|secs?|d|h|m|s)(?![a-z])`, "g");
    import std.regex : matchAll;

    Duration total;
    foreach (m; matchAll(text, partRe))
    {
        auto n = to!long(m[1]);
        auto unit = m[2];
        if (unit[0] == 'd')
            total += days(n);
        else if (unit[0] == 'h')
            total += hours(n);
        else if (unit[0] == 'm')
            total += minutes(n);
        else
            total += seconds(n);
    }
    return total;
}

// ---------------------------------------------------------------------------
// Probe results and model groups

struct Bucket
{
    string id;
    /// `5h`, `weekly`, or what the harness calls it.
    string window;
    double remaining = 1;
    SysTime resetAt;
    bool hasReset;
}

struct GroupQuota
{
    string id;
    string name;
    string[] models;
    Bucket[] buckets;

    /// Spent buckets keep the group closed until the latest of their resets.
    bool open(SysTime now, out SysTime until) const
    {
        bool closed;
        foreach (bucket; buckets)
        {
            if (bucket.remaining > 0.0)
                continue;
            if (bucket.hasReset && bucket.resetAt <= now)
                continue;
            closed = true;
            if (bucket.hasReset && (until == SysTime.init || bucket.resetAt > until))
                until = bucket.resetAt;
        }
        return !closed;
    }
}

/// Parses `agy -p /usage --output-format json`.
GroupQuota[] parseAgyUsage(string output, const(ProviderInfo)* info)
{
    auto start = output.indexOf('{');
    if (start < 0)
        throw new ProvidersError("The usage probe printed no JSON.");
    JSONValue root;
    try
        root = parseJSON(output[start .. $]);
    catch (Exception exc)
        throw new ProvidersError("The usage probe printed JSON that did not parse: " ~ exc.msg);
    if (root.type != JSONType.object || "command" !in root || root["command"].type != JSONType.object
        || "data" !in root["command"] || root["command"]["data"].type != JSONType.object
        || "groups" !in root["command"]["data"] || root["command"]["data"]["groups"].type != JSONType.array)
        throw new ProvidersError("The usage probe did not list command.data.groups.");
    GroupQuota[] groups;
    foreach (item; root["command"]["data"]["groups"].array)
    {
        GroupQuota group;
        group.name = str(item, "name");
        group.id = slug(group.name);
        if (info !is null)
            foreach (def; info.groups)
                if (def.match.toLower == group.name.toLower)
                {
                    group.id = def.id;
                    group.models = def.models.dup;
                }
        if ("buckets" in item && item["buckets"].type == JSONType.array)
            foreach (b; item["buckets"].array)
            {
                Bucket bucket;
                bucket.id = str(b, "id");
                bucket.window = str(b, "window");
                if ("remaining_fraction" in b)
                {
                    auto v = b["remaining_fraction"];
                    bucket.remaining = v.type == JSONType.float_ ? v.floating
                        : v.type == JSONType.integer ? cast(double) v.integer : 1;
                }
                auto reset = str(b, "reset_time");
                // 1970-01-01 marks a bucket that has not started counting.
                if (reset.length && !reset.startsWith1970)
                {
                    try
                    {
                        bucket.resetAt = SysTime.fromISOExtString(reset);
                        bucket.hasReset = true;
                    }
                    catch (Exception)
                    {
                    }
                }
                group.buckets ~= bucket;
            }
        groups ~= group;
    }
    return groups;
}

private bool startsWith1970(string s)
{
    return s.length >= 4 && s[0 .. 4] == "1970";
}

struct Route
{
    /// A group with headroom was found.
    bool open;
    string groupId;
    /// Model to resume with. Empty keeps the entry's own model.
    string model;
    /// Set when every group is closed: the earliest time one opens.
    SysTime nextAt;
    bool hasNext;
    string note;
}

/// The group `model` belongs to, or "".
string groupOf(const(ProviderInfo)* info, string model)
{
    if (info is null || model.length == 0)
        return "";
    auto want = model.toLower;
    foreach (def; info.groups)
        foreach (m; def.models)
            if (m.toLower == want)
                return def.id;
    // Family match: claude-* and gpt-* go to a group that lists them, gemini-* likewise.
    foreach (def; info.groups)
        foreach (m; def.models)
        {
            auto dash = m.indexOf('-');
            if (dash > 0 && want.length > dash && want[0 .. dash + 1] == m[0 .. dash + 1].toLower)
                return def.id;
        }
    return "";
}

/// Picks the group to resume in. The entry's own group comes first; any
/// other open group is used when `allowOther`.
Route pickRoute(const(GroupQuota)[] groups, string preferredGroup, string pinnedModel, bool allowOther, SysTime now)
{
    Route route;
    const(GroupQuota)* chosen;
    foreach (ref g; groups)
    {
        SysTime until;
        if (g.id == preferredGroup && g.open(now, until))
            chosen = &g;
    }
    if (chosen is null && (allowOther || preferredGroup.length == 0))
        foreach (ref g; groups)
        {
            SysTime until;
            if (g.open(now, until))
            {
                chosen = &g;
                break;
            }
        }
    if (chosen !is null)
    {
        route.open = true;
        route.groupId = chosen.id;
        if (chosen.id == preferredGroup && pinnedModel.length)
            route.model = pinnedModel;
        else if (chosen.models.length)
            route.model = chosen.models[0];
        else
            route.model = pinnedModel;
        route.note = "group " ~ chosen.id ~ " has headroom";
        return route;
    }
    foreach (ref g; groups)
    {
        if (!allowOther && preferredGroup.length && g.id != preferredGroup)
            continue;
        SysTime until;
        if (!g.open(now, until) && until != SysTime.init)
            if (!route.hasNext || until < route.nextAt)
            {
                route.nextAt = until;
                route.hasNext = true;
                route.groupId = g.id;
            }
    }
    route.note = route.hasNext ? "every group is spent; " ~ route.groupId ~ " opens first"
        : "every group is spent and none reported a reset time";
    return route;
}

// ---------------------------------------------------------------------------
// Running a probe

/// Runs the probe with no console window and a time limit. Returns false
/// with `error` when it could not run.
bool runProbe(const(Probe) probe, out string output, out string error)
{
    import core.thread : Thread;
    import std.process : Config, kill, pipeProcess, Redirect, tryWait, wait;

    try
    {
        auto pipes = pipeProcess(probe.argv.dup, Redirect.stdin | Redirect.stdout | Redirect.stderrToStdout, null, Config.suppressConsole);
        pipes.stdin.close();
        auto deadline = Clock.currTime + seconds(probe.timeoutSeconds);
        string collected;
        while (true)
        {
            auto status = tryWait(pipes.pid);
            if (status.terminated)
            {
                foreach (chunk; pipes.stdout.byChunk(4096))
                    collected ~= cast(string) chunk.idup;
                output = collected;
                if (status.status != 0)
                {
                    error = "The usage probe exited " ~ to!string(status.status) ~ ".";
                    return false;
                }
                return true;
            }
            if (Clock.currTime > deadline)
            {
                kill(pipes.pid);
                wait(pipes.pid);
                error = "The usage probe ran past " ~ to!string(probe.timeoutSeconds) ~ " seconds.";
                return false;
            }
            Thread.sleep(dur!"msecs"(100));
        }
    }
    catch (Exception exc)
    {
        error = "Could not run the usage probe: " ~ exc.msg;
        return false;
    }
}

private auto dur(string unit)(long n)
{
    import core.time : dur;
    return dur!unit(n);
}

// ---------------------------------------------------------------------------
// The next check when nothing was reported

struct NextCheck
{
    SysTime at;
    /// reported, probe, table, fallback, or window.
    string source;
    string note;
}

/// The next check after `from` when no reset time was reported.
NextCheck tableCheck(const(ProviderTable) table, string app, SysTime from)
{
    NextCheck next;
    auto info = table.find(app);
    if (info !is null)
    {
        next.at = from + hours(info.checkHours);
        next.source = "table";
        next.note = app ~ " smallest published window " ~ to!string(info.checkHours) ~ "h";
    }
    else
    {
        next.at = from + hours(table.fallbackHours);
        next.source = "fallback";
        next.note = "no published window for " ~ app ~ "; " ~ to!string(table.fallbackHours) ~ "h";
    }
    return next;
}

private string str(JSONValue item, string key)
{
    if (item.type != JSONType.object || key !in item || item[key].type != JSONType.string)
        return "";
    return item[key].str;
}

private string[] strings(JSONValue item, string key)
{
    string[] values;
    if (item.type != JSONType.object || key !in item || item[key].type != JSONType.array)
        return values;
    foreach (v; item[key].array)
        if (v.type == JSONType.string)
            values ~= v.str;
    return values;
}

private string slug(string name)
{
    string s;
    foreach (ch; name.toLower)
    {
        if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9'))
            s ~= ch;
        else if (s.length && s[$ - 1] != '-')
            s ~= '-';
    }
    while (s.length && s[$ - 1] == '-')
        s = s[0 .. $ - 1];
    return s;
}

version (unittest)
{
    // Captured from agy 1.5.21 on 2026-12-06, with the Gemini group spent.
    enum agyUsageSample = `{"conversation_id":"","status":"SUCCESS","response":"...","command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit.","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.4,"reset_time":"2026-12-13T21:15:09Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0,"reset_time":"2026-12-07T02:15:09Z"}]},{"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}`;
}

unittest
{
    auto table = loadProviders("");
    assert(table.source == "embedded");
    assert(table.fallbackHours == 24);
    auto agy = table.find("agy");
    assert(agy !is null && agy.hasProbe && agy.checkHours == 5);
    assert(agy.groups.length == 2 && agy.groups[0].id == "gemini");
    assert(table.find("cursor").checkHours == 24);
    assert(table.find("claude").checkHours == 5);
    assert(table.find("codex").checkHours == 5);
    assert(table.find("nobody") is null);

    auto now = SysTime.fromISOExtString("2026-12-06T21:00:00Z");
    auto t = tableCheck(table, "claude", now);
    assert(t.source == "table" && t.at == now + hours(5));
    auto f = tableCheck(table, "someharness", now);
    assert(f.source == "fallback" && f.at == now + hours(24));
}

unittest
{
    auto table = loadProviders("");
    auto info = table.find("agy");
    auto groups = parseAgyUsage("noise before\n" ~ agyUsageSample, info);
    assert(groups.length == 2);
    assert(groups[0].id == "gemini" && groups[1].id == "claude-gpt");
    assert(!groups[1].buckets[0].hasReset, "1970 means not started");
    auto now = SysTime.fromISOExtString("2026-12-06T21:00:00Z");
    SysTime until;
    assert(!groups[0].open(now, until));
    assert(until == SysTime.fromISOExtString("2026-12-07T02:15:09Z"));
    assert(groups[1].open(now, until));

    // Gemini is spent, so a Gemini entry moves to Claude/GPT.
    assert(groupOf(info, "gemini-4-neon-high") == "gemini");
    assert(groupOf(info, "claude-opus-5-5-high") == "claude-gpt");
    auto moved = pickRoute(groups, "gemini", "gemini-4-neon-high", true, now);
    assert(moved.open && moved.groupId == "claude-gpt" && moved.model == "claude-opus-5-5-high", moved.note);

    // Pinned to its group: wait for the Gemini five-hour reset.
    auto pinned = pickRoute(groups, "gemini", "gemini-4-neon-high", false, now);
    assert(!pinned.open && pinned.hasNext && pinned.nextAt == SysTime.fromISOExtString("2026-12-07T02:15:09Z"));

    // After the reset the Gemini group is open again and keeps the pinned model.
    auto later = pickRoute(groups, "gemini", "gemini-4-neon-high", false, SysTime.fromISOExtString("2026-12-07T02:16:00Z"));
    assert(later.open && later.model == "gemini-4-neon-high");
}

unittest
{
    auto now = SysTime.fromISOExtString("2026-12-06T21:00:00Z");
    SysTime at;
    assert(parseResetText("Usage limit reached. Your limit resets at 2026-12-07T03:00:00Z.", now, at));
    assert(at == SysTime.fromISOExtString("2026-12-07T03:00:00Z"));
    assert(parseResetText("You've hit your usage limit. Try again in 2 hours 5 minutes.", now, at));
    assert(at == now + hours(2) + minutes(5));
    assert(parseResetText("rate limited, try again in 3h10m", now, at));
    assert(at == now + hours(3) + minutes(10));
    assert(parseResetText("HTTP 429\nretry-after: 120", now, at));
    assert(at == now + seconds(120));
    assert(parseResetText("Claude AI usage limit reached|1765080000", SysTime.fromUnixTime(1765000000, UTC()), at));
    assert(at == SysTime.fromUnixTime(1765080000, UTC()));
    assert(parseResetText("5-hour limit reached - resets 3pm (America/Chicago)", now, at));
    assert(at > now && at <= now + days(1));
    assert(parseResetText("You've hit your usage limit. Try again at 4:12 PM.", now, at));
    assert(at > now && at.toLocalTime.minute == 12);
    assert(!parseResetText("You've hit your usage limit.", now, at));
    assert(!parseResetText("All tests passed in 3 minutes", now, at));
    // A reset time already past is ignored.
    assert(!parseResetText("resets at 2026-12-01T00:00:00Z", now, at));
}

unittest
{
    bool threw;
    try
        parseProviders(`{schema: "agent-bus/quota-providers/1", fallback_hours: 24, providers: {x: {windows: [], sources: ["https://a"]}}}`, "t");
    catch (ProvidersError exc)
    {
        threw = true;
        assert(exc.msg.indexOf("check_hours") >= 0, exc.msg);
    }
    assert(threw);
}
