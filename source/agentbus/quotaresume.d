module agentbus.quotaresume;

// Queue of harness sessions that stalled when a usage window ran out.
//
// The registry is a JSON5 file a person or agent edits. It is checked against
// schemas/quota-resume/quota-resume.schema.json. The state file beside it is
// JSON that only this command writes, so the registry keeps its comments.

import core.time : Duration, days, hours, minutes;
import std.conv : to;
import std.datetime : DayOfWeek, LocalTime, SimpleTimeZone, SysTime, TimeZone, UTC;
import std.datetime.date : DateTime;
import std.file : exists, mkdirRecurse, readText, write;
import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.string : indexOf, split, strip, toLower;
import std.typecons : Rebindable;

import agentbus.json5 : Json5Error, parseJson5;

enum registrySchemaId = "agent-bus/quota-resume/1";
enum stateSchemaId = "agent-bus/quota-resume-state/1";

class RegistryError : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__)
    {
        super(message, file, line);
    }
}

struct Window
{
    /// `at`, `rolling`, or `weekly`.
    string kind;
    SysTime resetAt;
    long hoursLong;
    DayOfWeek weekday;
    int hour;
    int minute;
    Rebindable!(immutable(TimeZone)) zone;
}

struct Retry
{
    long everyMinutes = 60;
    int maxAttempts = 3;
    int maxQuotaHits = 24;
}

struct ResumeEntry
{
    string id;
    string app;
    string versionText;
    string operation;
    string chatId;
    string cwd;
    string prompt;
    string permission = "reject";
    string note;
    bool enabled = true;
    long timeoutSeconds = 1800;
    SysTime queuedAt;
    string queuedAtText;
    Window window;
    Retry retry;
}

struct EntryState
{
    string queuedAt;
    int attempts;
    int quotaHits;
    string lastAttemptAt;
    string lastResult;
    string lastMessage;
    string doneAt;
    string sessionId;
}

/// Harnesses with no external door. Their stalled chats resume through that
/// harness's own scheduler (for Grok Bot, a routine).
immutable string[] noExternalDoor = ["grok-bot"];

ResumeEntry[] parseRegistry(string text)
{
    JSONValue root;
    try
        root = parseJson5(text);
    catch (Json5Error exc)
        throw new RegistryError("The registry is not valid JSON5: " ~ exc.msg);
    if (root.type != JSONType.object)
        throw new RegistryError("The registry must be an object.");
    if ("schema" !in root || root["schema"].type != JSONType.string || root["schema"].str != registrySchemaId)
        throw new RegistryError("The registry needs schema: \"" ~ registrySchemaId ~ "\".");
    if ("entries" !in root || root["entries"].type != JSONType.array)
        throw new RegistryError("The registry needs an entries array.");
    ResumeEntry[] entries;
    bool[string] seen;
    foreach (index, item; root["entries"].array)
    {
        auto entry = parseEntry(item, index);
        if (entry.id in seen)
            throw new RegistryError("Entry id '" ~ entry.id ~ "' appears twice.");
        seen[entry.id] = true;
        entries ~= entry;
    }
    return entries;
}

ResumeEntry[] loadRegistry(string path)
{
    if (!exists(path))
        throw new RegistryError("No registry at " ~ path ~ ". Copy schemas/quota-resume/quota-resume.example.json5 there.");
    return parseRegistry(readText(path));
}

private ResumeEntry parseEntry(JSONValue item, size_t index)
{
    auto where = "entries[" ~ to!string(index) ~ "]";
    if (item.type != JSONType.object)
        throw new RegistryError(where ~ " must be an object.");
    ResumeEntry entry;
    entry.id = need(item, "id", where);
    where = "entry '" ~ entry.id ~ "'";
    entry.app = need(item, "app", where);
    entry.versionText = need(item, "version", where);
    entry.operation = need(item, "operation", where);
    entry.prompt = need(item, "prompt", where);
    entry.queuedAtText = need(item, "queued_at", where);
    entry.queuedAt = parseTime(entry.queuedAtText, where ~ " queued_at");
    entry.chatId = optional(item, "chat_id");
    entry.cwd = optional(item, "cwd");
    entry.note = optional(item, "note");
    auto permission = optional(item, "permission");
    if (permission.length)
    {
        if (permission != "reject" && permission != "allow-once" && permission != "allow-always")
            throw new RegistryError(where ~ " permission must be reject, allow-once, or allow-always.");
        entry.permission = permission;
    }
    if ("enabled" in item)
        entry.enabled = item["enabled"].type == JSONType.true_;
    if ("timeout_seconds" in item)
        entry.timeoutSeconds = positive(item["timeout_seconds"], where ~ " timeout_seconds");
    if ("window" !in item || item["window"].type != JSONType.object)
        throw new RegistryError(where ~ " needs a window object.");
    entry.window = parseWindow(item["window"], where);
    if ("retry" in item)
    {
        auto retry = item["retry"];
        if (retry.type != JSONType.object)
            throw new RegistryError(where ~ " retry must be an object.");
        if ("every_minutes" in retry)
            entry.retry.everyMinutes = positive(retry["every_minutes"], where ~ " retry.every_minutes");
        if ("max_attempts" in retry)
            entry.retry.maxAttempts = cast(int) positive(retry["max_attempts"], where ~ " retry.max_attempts");
        if ("max_quota_hits" in retry)
            entry.retry.maxQuotaHits = cast(int) positive(retry["max_quota_hits"], where ~ " retry.max_quota_hits");
    }
    return entry;
}

private Window parseWindow(JSONValue value, string where)
{
    Window window;
    window.kind = need(value, "kind", where ~ " window");
    switch (window.kind)
    {
    case "at":
        window.resetAt = parseTime(need(value, "reset_at", where ~ " window"), where ~ " window.reset_at");
        break;
    case "rolling":
        if ("hours" !in value)
            throw new RegistryError(where ~ " rolling window needs hours.");
        window.hoursLong = positive(value["hours"], where ~ " window.hours");
        break;
    case "weekly":
        window.weekday = parseWeekday(need(value, "weekday", where ~ " window"), where);
        auto clock = need(value, "time", where ~ " window").split(":");
        if (clock.length != 2)
            throw new RegistryError(where ~ " window.time must be HH:MM.");
        try
        {
            window.hour = to!int(clock[0]);
            window.minute = to!int(clock[1]);
        }
        catch (Exception)
            throw new RegistryError(where ~ " window.time must be HH:MM.");
        if (window.hour < 0 || window.hour > 23 || window.minute < 0 || window.minute > 59)
            throw new RegistryError(where ~ " window.time must be HH:MM.");
        auto offset = optional(value, "utc_offset");
        window.zone = offset.length ? parseOffset(offset, where) : LocalTime();
        break;
    default:
        throw new RegistryError(where ~ " window.kind must be at, rolling, or weekly.");
    }
    return window;
}

/// The first reset strictly after the session stalled.
SysTime resetAfter(Window window, SysTime queuedAt)
{
    final switch (window.kind == "at" ? 0 : window.kind == "rolling" ? 1 : 2)
    {
    case 0:
        return window.resetAt;
    case 1:
        return queuedAt + hours(window.hoursLong);
    case 2:
        auto local = queuedAt.toOtherTZ(window.zone);
        auto candidate = SysTime(DateTime(local.year, local.month, local.day, window.hour, window.minute, 0),
            window.zone);
        auto ahead = (cast(int) window.weekday - cast(int) local.dayOfWeek + 7) % 7;
        candidate += days(ahead);
        if (candidate <= queuedAt)
            candidate += days(7);
        return candidate;
    }
}

struct Decision
{
    bool due;
    string reason;
    SysTime nextAt;
    bool hasNext;
}

/// Decides whether `entry` should be re-prompted at `now`. `state` is null
/// when the entry has never run, or was re-queued with a new queued_at.
Decision decide(ResumeEntry entry, const(EntryState)* state, SysTime now)
{
    import std.algorithm : canFind;

    Decision decision;
    if (!entry.enabled)
    {
        decision.reason = "disabled";
        return decision;
    }
    if (noExternalDoor.canFind(entry.app))
    {
        decision.reason = entry.app ~ " has no external door; resume it with that harness's own routine";
        return decision;
    }
    if (state !is null && state.doneAt.length)
    {
        decision.reason = "done at " ~ state.doneAt;
        return decision;
    }
    auto reset = resetAfter(entry.window, entry.queuedAt);
    if (now < reset)
    {
        decision.reason = "waiting for the window to reset";
        decision.nextAt = reset;
        decision.hasNext = true;
        return decision;
    }
    if (state !is null && state.attempts >= entry.retry.maxAttempts)
    {
        decision.reason = "gave up after " ~ to!string(state.attempts) ~ " failed attempts";
        return decision;
    }
    if (state !is null && state.quotaHits >= entry.retry.maxQuotaHits)
    {
        decision.reason = "gave up after " ~ to!string(state.quotaHits) ~ " quota answers";
        return decision;
    }
    if (state !is null && state.lastAttemptAt.length)
    {
        auto next = SysTime.fromISOExtString(state.lastAttemptAt) + minutes(entry.retry.everyMinutes);
        if (now < next)
        {
            decision.reason = "last try was " ~ state.lastResult ~ "; retry later";
            decision.nextAt = next;
            decision.hasNext = true;
            return decision;
        }
    }
    decision.due = true;
    decision.reason = "window reset at " ~ reset.toUTC.toISOExtString();
    return decision;
}

/// Records one attempt. `outcome` is ok, quota, auth, failed, or skipped.
void record(ref EntryState state, ResumeEntry entry, string outcome, string message, string sessionId, SysTime now)
{
    state.queuedAt = entry.queuedAtText;
    state.lastAttemptAt = now.toUTC.toISOExtString();
    state.lastResult = outcome;
    state.lastMessage = message.length > 800 ? message[0 .. 800] : message;
    if (sessionId.length)
        state.sessionId = sessionId;
    if (outcome == "ok")
        state.doneAt = state.lastAttemptAt;
    else if (outcome == "quota")
        state.quotaHits++;
    else
        state.attempts++;
}

/// The state for `entry`, or null when it was never run for this queued_at.
EntryState* stateFor(ref EntryState[string] all, ResumeEntry entry)
{
    auto found = entry.id in all;
    if (found is null || found.queuedAt != entry.queuedAtText)
        return null;
    return found;
}

EntryState[string] loadState(string path)
{
    EntryState[string] all;
    if (!exists(path))
        return all;
    auto root = parseJSON(readText(path));
    if (root.type != JSONType.object || "entries" !in root || root["entries"].type != JSONType.object)
        return all;
    foreach (id, item; root["entries"].object)
    {
        EntryState state;
        state.queuedAt = optional(item, "queued_at");
        state.attempts = "attempts" in item ? cast(int) item["attempts"].integer : 0;
        state.quotaHits = "quota_hits" in item ? cast(int) item["quota_hits"].integer : 0;
        state.lastAttemptAt = optional(item, "last_attempt_at");
        state.lastResult = optional(item, "last_result");
        state.lastMessage = optional(item, "last_message");
        state.doneAt = optional(item, "done_at");
        state.sessionId = optional(item, "session_id");
        all[id] = state;
    }
    return all;
}

void saveState(string path, EntryState[string] all)
{
    import std.algorithm : sort;

    JSONValue entries = JSONValue(string[string].init);
    foreach (id; all.keys.sort)
    {
        auto state = all[id];
        JSONValue item;
        item["queued_at"] = state.queuedAt;
        item["attempts"] = state.attempts;
        item["quota_hits"] = state.quotaHits;
        item["last_attempt_at"] = state.lastAttemptAt;
        item["last_result"] = state.lastResult;
        item["last_message"] = state.lastMessage;
        item["done_at"] = state.doneAt;
        item["session_id"] = state.sessionId;
        entries[id] = item;
    }
    JSONValue root;
    root["schema"] = stateSchemaId;
    root["entries"] = entries;
    mkdirRecurse(dirName(path));
    write(path, root.toPrettyString(JSONOptions.doNotEscapeSlashes) ~ "\n");
}

/// `AGENT_BUS_QUOTA_RESUME`, else the machine-local agent workspace.
string defaultRegistryPath()
{
    import std.process : environment;

    auto fromEnv = environment.get("AGENT_BUS_QUOTA_RESUME", "");
    if (fromEnv.length)
        return fromEnv;
    version (Windows)
    {
        auto local = environment.get("LOCALAPPDATA", "");
        return buildPath(local, "AgentWorkspace", "coordination", "agent-bus", "quota-resume.json5");
    }
    else
    {
        auto stateHome = environment.get("XDG_STATE_HOME", "");
        if (stateHome.length == 0)
            stateHome = buildPath(environment.get("HOME", "."), ".local", "state");
        return buildPath(stateHome, "agent-bus", "quota-resume.json5");
    }
}

/// `quota-resume.json5` keeps its state in `quota-resume.state.json`.
string statePathFor(string registry)
{
    import std.path : stripExtension;
    return stripExtension(registry) ~ ".state.json";
}

SysTime parseTime(string text, string where)
{
    try
        return SysTime.fromISOExtString(text.strip);
    catch (Exception)
        throw new RegistryError(where ~ " must be an ISO 8601 time with a zone, like 2026-12-05T06:00:00-06:00.");
}

private immutable(TimeZone) parseOffset(string text, string where)
{
    auto t = text.strip;
    if (t == "Z" || t == "+00:00" || t == "-00:00")
        return UTC();
    if (t.length != 6 || (t[0] != '+' && t[0] != '-') || t[3] != ':')
        throw new RegistryError(where ~ " window.utc_offset must look like -06:00.");
    int h, m;
    try
    {
        h = to!int(t[1 .. 3]);
        m = to!int(t[4 .. 6]);
    }
    catch (Exception)
        throw new RegistryError(where ~ " window.utc_offset must look like -06:00.");
    auto offset = hours(h) + minutes(m);
    return new immutable SimpleTimeZone(t[0] == '-' ? -offset : offset);
}

private DayOfWeek parseWeekday(string text, string where)
{
    switch (text.toLower)
    {
    case "sunday": return DayOfWeek.sun;
    case "monday": return DayOfWeek.mon;
    case "tuesday": return DayOfWeek.tue;
    case "wednesday": return DayOfWeek.wed;
    case "thursday": return DayOfWeek.thu;
    case "friday": return DayOfWeek.fri;
    case "saturday": return DayOfWeek.sat;
    default:
        throw new RegistryError(where ~ " window.weekday must be a day name like monday.");
    }
}

private string need(JSONValue item, string key, string where)
{
    if (key !in item || item[key].type != JSONType.string || item[key].str.strip.length == 0)
        throw new RegistryError(where ~ " needs " ~ key ~ ".");
    return item[key].str;
}

private string optional(JSONValue item, string key)
{
    if (item.type != JSONType.object || key !in item || item[key].type != JSONType.string)
        return "";
    return item[key].str;
}

private long positive(JSONValue value, string where)
{
    if (value.type != JSONType.integer || value.integer <= 0)
        throw new RegistryError(where ~ " must be a positive integer.");
    return value.integer;
}

version (unittest)
{
    enum sample = `// stalled on Nov 30
    {
      $schema: "https://raw.githubusercontent.com/dev-centr/agent-bus/main/schemas/quota-resume/quota-resume.schema.json",
      schema: "agent-bus/quota-resume/1",
      entries: [
        {
          id: "jobtangent-env",
          app: "cursor",
          version: "3.33.23",
          operation: "acp-session-prompt",
          chat_id: "chat-1",
          cwd: "Z:\\code\\github.com\\LinxPhotos\\jobtangent",
          prompt: "The usage window reset. Continue where you stopped.",
          queued_at: "2026-11-30T01:50:00-06:00",
          window: { kind: "weekly", weekday: "monday", time: "00:00", utc_offset: "-06:00" },
          retry: { every_minutes: 30, max_attempts: 2 },
        },
        {
          id: "rolling",
          app: "agy",
          version: "1.5.21",
          operation: "acp-session-prompt",
          prompt: "go",
          queued_at: "2026-12-05T01:00:00Z",
          window: { kind: "rolling", hours: 5 },
        },
        {
          id: "grok",
          app: "grok-bot",
          version: "0.0.0",
          operation: "none",
          prompt: "go",
          queued_at: "2026-11-30T01:50:00-06:00",
          window: { kind: "at", reset_at: "2026-12-05T06:00:00-06:00" },
        },
      ],
    }`;
}

unittest
{
    auto entries = parseRegistry(sample);
    assert(entries.length == 3);
    assert(entries[0].cwd == `Z:\code\github.com\LinxPhotos\jobtangent`);
    assert(entries[0].retry.everyMinutes == 30 && entries[0].retry.maxAttempts == 2);
    assert(entries[1].retry.everyMinutes == 60);

    // Weekly: stalled Monday 01:50 -06:00, so the next Monday 00:00 is a week later.
    auto weekly = resetAfter(entries[0].window, entries[0].queuedAt);
    assert(weekly == SysTime.fromISOExtString("2026-12-07T00:00:00-06:00"), weekly.toISOExtString());
    // Rolling: five hours after it stalled.
    assert(resetAfter(entries[1].window, entries[1].queuedAt) == SysTime.fromISOExtString("2026-12-05T06:00:00Z"));
}

unittest
{
    auto entries = parseRegistry(sample);
    auto before = SysTime.fromISOExtString("2026-12-06T12:00:00-06:00");
    auto after = SysTime.fromISOExtString("2026-12-07T00:05:00-06:00");

    auto waiting = decide(entries[0], null, before);
    assert(!waiting.due && waiting.hasNext);
    auto due = decide(entries[0], null, after);
    assert(due.due, due.reason);
    assert(!decide(entries[2], null, after).due, "grok-bot has no external door");

    EntryState[string] all;
    EntryState fresh;
    record(fresh, entries[0], "quota", "usage limit", "", after);
    all[entries[0].id] = fresh;
    auto retryLater = decide(entries[0], stateFor(all, entries[0]), after + minutes(10));
    assert(!retryLater.due && retryLater.hasNext);
    assert(decide(entries[0], stateFor(all, entries[0]), after + minutes(31)).due);

    record(all[entries[0].id], entries[0], "failed", "boom", "", after + minutes(31));
    record(all[entries[0].id], entries[0], "failed", "boom", "", after + minutes(62));
    assert(!decide(entries[0], stateFor(all, entries[0]), after + hours(5)).due, "max_attempts reached");

    record(all[entries[0].id], entries[0], "ok", "", "chat-1", after + hours(6));
    assert(all[entries[0].id].doneAt.length);

    // A new queued_at starts the entry over.
    auto requeued = entries[0];
    requeued.queuedAtText = "2026-12-08T03:00:00-06:00";
    requeued.queuedAt = SysTime.fromISOExtString(requeued.queuedAtText);
    assert(stateFor(all, requeued) is null);
}

unittest
{
    import std.file : rmdirRecurse, tempDir;
    import std.uuid : randomUUID;

    auto dir = buildPath(tempDir, "agent-bus-quota-" ~ randomUUID.toString());
    scope (exit)
        rmdirRecurse(dir);
    auto path = buildPath(dir, "quota-resume.state.json");
    auto entries = parseRegistry(sample);
    EntryState[string] all;
    EntryState state;
    record(state, entries[0], "auth", "log in first", "", SysTime.fromISOExtString("2026-12-07T01:00:00Z"));
    all[entries[0].id] = state;
    saveState(path, all);
    auto back = loadState(path);
    assert(back[entries[0].id].attempts == 1);
    assert(back[entries[0].id].lastResult == "auth");
    assert(statePathFor(`C:\x\quota-resume.json5`) == `C:\x\quota-resume.state.json`);
}

unittest
{
    bool threw;
    try
        parseRegistry(`{schema: "agent-bus/quota-resume/1", entries: [{id: "a", app: "cursor"}]}`);
    catch (RegistryError exc)
    {
        threw = true;
        assert(exc.msg.indexOf("needs version") >= 0, exc.msg);
    }
    assert(threw);
}
