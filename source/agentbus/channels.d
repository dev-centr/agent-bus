module agentbus.channels;

/// Static per-channel communication-norm profiles, registered communication
/// mediums (`channels.json5`), 3-layer response envelope helpers, and
/// channel dispatch/health probes.
///
/// Authoritative profile catalog: `catalogs/channel-profiles.kdl` in
/// dev-centr/agent-rules. The embedded copy below is the fallback.

import std.algorithm : canFind, sort, startsWith;
import std.conv : to;
import std.file : dirEntries, exists, isDir, mkdirRecurse, readText, SpanMode, write;
import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.process : Config, environment, execute;
import std.string : indexOf, join, replace, split, splitLines, strip, toLower;

import agentbus.json5 : parseJson5;

struct ChannelProfile
{
    string id;
    string displayName;
    string medium;
    string urgency;
    string detailLevel;
    string etiquette;
    string tone;
    string topicScoping;
    bool responseLayers = true;
    int maxTargetChars = 1400;
    string prose;
}

struct ChannelCatalog
{
    ChannelProfile[] profiles;
    string source;
}

struct RegisteredChannel
{
    string id;
    string name;
    string profileId;
    string transport; // "cli" | "http" | "webhook" | "email" | "builtin"
    string command;
    string endpoint;
    bool enabled = true;
    int priority = 100;
    string notes;
}

struct ChannelTestResult
{
    bool ok;
    string channelId;
    string transport;
    string resolvedPath;
    string detail;
}

struct ChannelSendResult
{
    bool ok;
    bool dryRun;
    string channelId;
    string transport;
    string[] commandLine;
    string detail;
}

enum embeddedChannelProfilesKdl = q"KDL
catalog "channel-profiles" version "1" {
  profile "gent-mail" {
    display-name "Gent Mail"
    medium "email"
    urgency "async"
    detail-level "high-level-with-report"
    etiquette "email"
    tone "warm-colleague"
    topic-scoping "single-topic-thread"
    response-layers #true
    max-target-chars 1400
    prose "Write as a real, thoughtful colleague sending an email on one focused topic. Open with a natural greeting (Hi/Hello) and close with a short signature matching your persona. Assume the reader remembers earlier messages in the thread or can scroll up — skip recapping prior turns. Keep the main body high-level unless the entire point of the message is a specific detail; put deep tables, diffs, and diagrams in the attached HTML/Typst report. If you took initiative on your own, phrase it casually ('I had to adjust the lockfile first so the build stayed green'). Put preparation steps, short-wait in-progress updates (never multi-hour or multi-day human waits), and applied tribal-knowledge rules into layers.activityLog so they sit inside the collapsed 'Activity Log' expander at the end of the email, right before layers.endingBoilerplate. Put post-run verification and hygiene checks into layers.endingBoilerplate."
  }
  profile "urgent-messages" {
    display-name "UrGent Messages"
    medium "chat"
    urgency "urgent"
    detail-level "brief-actionable"
    etiquette "instant-message"
    tone "crisp-direct"
    topic-scoping "single-ping"
    response-layers #true
    max-target-chars 320
    prose "Write a crisp, high-signal instant message that respects the reader's focus. Lead with what needs attention or what just unblocked in one or two short sentences — no email greetings, no signatures, and no multi-paragraph walls. Ask at most one clear question or offer one clear action. Keep file references as compact chips. Tuck preparation steps and applied rules into layers.activityLog and check results into layers.endingBoilerplate so the chat bubble stays calm and scannable. If the topic requires tables, diagrams, or deep explanation, send a short pointer and escalate to Gent Mail instead."
  }
  profile "slack" {
    display-name "Slack"
    medium "team-chat"
    urgency "near-realtime"
    detail-level "scannable-bullets"
    etiquette "workspace-thread"
    tone "collaborative-casual"
    topic-scoping "thread-reply"
    response-layers #true
    max-target-chars 600
    prose "Write like a considerate teammate posting in a shared channel thread. Start with the takeaway in one line, then add up to three tight bullets only when they help the reader act. Skip formal greetings and sign-offs. Keep tone warm, plain, and unhurried. Put tool noise, step timelines, and tribal-knowledge rules in layers.activityLog and verification checks in layers.endingBoilerplate rather than flooding the channel with consecutive bubbles. Link out to a Gent Mail report for long plans or audits."
  }
  profile "sms" {
    display-name "SMS / Text"
    medium "sms"
    urgency "immediate"
    detail-level "minimal"
    etiquette "plain-text"
    tone "terse-human"
    topic-scoping "single-alert"
    response-layers #false
    max-target-chars 160
    prose "Write a single plain-text sentence under 160 characters. No markdown, no headers, no greetings, no signature, and no boilerplate logs. State only the urgent event or yes/no decision needed and where to look next."
  }
  profile "ide-chat" {
    display-name "IDE Chat"
    medium "ide"
    urgency "interactive"
    detail-level "technical-layered"
    etiquette "pair-programming"
    tone "direct-engineering"
    topic-scoping "session-turn"
    response-layers #true
    max-target-chars 2400
    prose "Write like a focused pair-programmer beside the reader's editor. Lead with the outcome or blocker clearly, keep paragraphs compact, and use inline file and diff chips for concrete code changes. Separate step-by-step preparation and rule application into layers.activityLog and post-run verification checks into layers.endingBoilerplate so the main answer stays readable without losing auditability. When work spans multiple independent topics or leaves next-day questions, split them into topical threads in Gent Mail rather than dumping one giant wall into chat."
  }
}
KDL";

enum responseLayersSchemaSummary = `{
  "schemaVersion": "1.0",
  "channel": "<gent-mail|urgent-messages|slack|sms|ide-chat>",
  "harness": "<agy|cursor|claude|codex|grok|grok-bot|harness|hermes>",
  "sourceConversationId": "<bucket-id>",
  "topicId": "<topic-id>",
  "topicTitle": "<short focused title>",
  "referencedTopicIds": [],
  "urgency": "low|normal|high|critical",
  "layers": {
    "activityLog": [{ "label": "...", "kind": "prep|step|rule|tool", "status": "done|skipped|note|warn", "durationMs": 4000, "detail": "...", "children": [], "fileChips": [] }],
    "body": { "greeting": "Hi,", "paragraphs": ["..."], "initiativeNotes": ["I had to ..."], "signature": "- ...", "summary": "..." },
    "endingBoilerplate": [{ "label": "...", "status": "pass|warn|info", "detail": "..." }]
  },
  "fileChips": [{ "path": "path/to/file.md", "label": "file.md", "kind": "md|json|code|config|doc|other", "added": 10, "removed": 2 }],
  "report": { "title": "...", "markdown": "...", "htmlUrl": "", "typstPdfPath": "" }
}`;

string[] channelCatalogCandidates()
{
    enum tail = ["github.com", "dev-centr", "agent-rules", "catalogs", "channel-profiles.kdl"];
    string[] paths;
    if (auto rules = environment.get("AGENT_RULES_PATH"))
        paths ~= buildPath(rules, "catalogs", "channel-profiles.kdl");
    if (auto root = environment.get("CODE_ROOT"))
        paths ~= buildPath([root] ~ tail);
    return paths;
}

ChannelCatalog loadChannelCatalog()
{
    foreach (p; channelCatalogCandidates())
    {
        if (!exists(p))
            continue;
        try
        {
            auto cat = parseChannelCatalog(readText(p));
            if (cat.profiles.length)
            {
                cat.source = p;
                return cat;
            }
        }
        catch (Exception)
        {
        }
    }
    auto cat = parseChannelCatalog(embeddedChannelProfilesKdl);
    cat.source = "embedded";
    return cat;
}

private bool extractQuoted(string line, string key, out string val)
{
    auto prefix = key ~ " \"";
    if (line.length < prefix.length + 1 || !line.startsWith(prefix) || line[$ - 1] != '"')
        return false;
    val = line[prefix.length .. $ - 1].replace(`\"`, `"`).replace(`\\`, `\`);
    return true;
}

ChannelCatalog parseChannelCatalog(string text)
{
    ChannelCatalog cat;
    bool inProfile;
    ChannelProfile p;
    foreach (raw; text.splitLines)
    {
        auto t = raw.strip;
        if (!t.length || t.startsWith("//"))
            continue;
        if (t.startsWith("profile \"") && t.indexOf('{') >= 0)
        {
            inProfile = true;
            p = ChannelProfile.init;
            auto rest = t["profile \"".length .. $];
            auto end = rest.indexOf('"');
            if (end >= 0)
                p.id = rest[0 .. end];
            continue;
        }
        if (t == "}" && inProfile)
        {
            if (p.id.length)
                cat.profiles ~= p;
            inProfile = false;
            continue;
        }
        if (!inProfile)
            continue;
        string v;
        if (extractQuoted(t, "display-name", v))
            p.displayName = v;
        else if (extractQuoted(t, "medium", v))
            p.medium = v;
        else if (extractQuoted(t, "urgency", v))
            p.urgency = v;
        else if (extractQuoted(t, "detail-level", v))
            p.detailLevel = v;
        else if (extractQuoted(t, "etiquette", v))
            p.etiquette = v;
        else if (extractQuoted(t, "tone", v))
            p.tone = v;
        else if (extractQuoted(t, "topic-scoping", v))
            p.topicScoping = v;
        else if (extractQuoted(t, "prose", v))
            p.prose = v;
        else if (t.startsWith("response-layers "))
        {
            auto b = t["response-layers ".length .. $].strip.toLower;
            p.responseLayers = (b == "#true" || b == "true");
        }
        else if (t.startsWith("max-target-chars "))
        {
            try
                p.maxTargetChars = t["max-target-chars ".length .. $].strip.to!int;
            catch (Exception)
            {
            }
        }
    }
    return cat;
}

bool findChannelProfile(const ref ChannelCatalog cat, string id, out ChannelProfile profile)
{
    auto norm = id.strip.toLower;
    foreach (p; cat.profiles)
    {
        if (p.id.toLower == norm)
        {
            profile = p;
            return true;
        }
    }
    return false;
}

string formatChannelBrief(const ref ChannelProfile p, bool includeSchema)
{
    string s = "Channel: " ~ p.displayName ~ " (" ~ p.id ~ ")\n"
        ~ "Medium: " ~ p.medium ~ " | Urgency: " ~ p.urgency ~ " | Detail: " ~ p.detailLevel ~ "\n"
        ~ "Etiquette: " ~ p.etiquette ~ " | Tone: " ~ p.tone ~ " | Scope: " ~ p.topicScoping ~ "\n"
        ~ "Target Length: ~" ~ p.maxTargetChars.to!string ~ " chars | Layered Schema: "
        ~ (p.responseLayers ? "enabled" : "plain-text") ~ "\n\n"
        ~ p.prose;
    if (includeSchema && p.responseLayers)
    {
        s ~= "\n\nResponse Layer Schema (emit JSON matching this structure; place Activity Log before Ending Boilerplate):\n"
            ~ responseLayersSchemaSummary;
    }
    return s;
}

string defaultChannelsRegistryPath()
{
    version (Windows)
    {
        auto base = environment.get("LOCALAPPDATA", "");
        if (!base.length)
            base = environment.get("APPDATA", ".");
        return buildPath(base, "DevCentr", "AgentBus", "channels.json5");
    }
    else
    {
        auto xdg = environment.get("XDG_CONFIG_HOME", "");
        if (xdg.length)
            return buildPath(xdg, "devcentr", "agent-bus", "channels.json5");
        return buildPath(environment.get("HOME", "."), ".config", "devcentr", "agent-bus", "channels.json5");
    }
}

RegisteredChannel[] defaultRegisteredChannels()
{
    return [
        RegisteredChannel("gent-mail", "Gent Mail", "gent-mail", "cli", "gent-mail", "http://127.0.0.1:47821",
            true, 10, "Topic-scoped async email threads with HTML reports and Typst PDF export."),
        RegisteredChannel("urgent-messages", "UrGent Messages", "urgent-messages", "cli", "urgent", "http://127.0.0.1:47822",
            true, 20, "Short, high-signal companion chat app for urgent pings and quick approvals."),
        RegisteredChannel("slack", "Slack", "slack", "webhook", "", "",
            false, 30, "Configure a Slack incoming webhook endpoint and enable when ready."),
        RegisteredChannel("sms", "SMS / Text", "sms", "webhook", "", "",
            false, 40, "Configure an SMS gateway webhook endpoint for critical plain-text alerts."),
        RegisteredChannel("ide-chat", "IDE Chat", "ide-chat", "builtin", "", "",
            true, 50, "Default interactive conversation surface inside the active coding harness."),
    ];
}

JSONValue channelProfileToJson(const ref ChannelProfile p)
{
    JSONValue j = JSONValue.emptyObject;
    j["id"] = p.id;
    j["displayName"] = p.displayName;
    j["medium"] = p.medium;
    j["urgency"] = p.urgency;
    j["detailLevel"] = p.detailLevel;
    j["etiquette"] = p.etiquette;
    j["tone"] = p.tone;
    j["topicScoping"] = p.topicScoping;
    j["responseLayers"] = p.responseLayers;
    j["maxTargetChars"] = p.maxTargetChars;
    j["prose"] = p.prose;
    return j;
}

JSONValue registeredChannelToJson(const ref RegisteredChannel c)
{
    JSONValue j = JSONValue.emptyObject;
    j["id"] = c.id;
    j["name"] = c.name;
    j["profileId"] = c.profileId;
    j["transport"] = c.transport;
    j["command"] = c.command;
    j["endpoint"] = c.endpoint;
    j["enabled"] = c.enabled;
    j["priority"] = c.priority;
    j["notes"] = c.notes;
    return j;
}

private string jsonStr(const ref JSONValue obj, string key, string fallback = "")
{
    if (auto p = key in obj)
        if (p.type == JSONType.string)
            return p.str;
    return fallback;
}

RegisteredChannel[] loadRegisteredChannels(string path = "")
{
    auto target = path.length ? path : defaultChannelsRegistryPath();
    if (!exists(target))
    {
        auto defs = defaultRegisteredChannels();
        return defs;
    }
    try
    {
        auto root = parseJson5(readText(target));
        if (root.type != JSONType.object || "channels" !in root || root["channels"].type != JSONType.array)
            return defaultRegisteredChannels();
        RegisteredChannel[] list;
        foreach (item; root["channels"].array)
        {
            if (item.type != JSONType.object)
                continue;
            RegisteredChannel c;
            c.id = jsonStr(item, "id");
            if (!c.id.length)
                continue;
            c.name = jsonStr(item, "name", c.id);
            c.profileId = jsonStr(item, "profileId", c.id);
            c.transport = jsonStr(item, "transport", "cli");
            c.command = jsonStr(item, "command");
            c.endpoint = jsonStr(item, "endpoint");
            c.enabled = ("enabled" in item) ? (item["enabled"].type == JSONType.true_) : true;
            if ("priority" in item && item["priority"].type == JSONType.integer)
                c.priority = cast(int) item["priority"].integer;
            c.notes = jsonStr(item, "notes");
            list ~= c;
        }
        return list.length ? list : defaultRegisteredChannels();
    }
    catch (Exception)
    {
        return defaultRegisteredChannels();
    }
}

void saveRegisteredChannels(const RegisteredChannel[] channels, string path = "")
{
    auto target = path.length ? path : defaultChannelsRegistryPath();
    auto parent = dirName(target);
    if (!exists(parent))
        mkdirRecurse(parent);
    JSONValue root = JSONValue.emptyObject;
    root["schemaVersion"] = "1.0";
    JSONValue[] arr;
    foreach (c; channels)
        arr ~= registeredChannelToJson(c);
    root["channels"] = JSONValue(arr);
    auto txt = "// Agent-bus registered communication mediums/channels\n"
        ~ root.toPrettyString(JSONOptions.doNotEscapeSlashes) ~ "\n";
    write(target, txt);
}

void upsertRegisteredChannel(ref RegisteredChannel[] channels, RegisteredChannel next)
{
    foreach (ref c; channels)
    {
        if (c.id == next.id)
        {
            c = next;
            return;
        }
    }
    channels ~= next;
}

bool removeRegisteredChannel(ref RegisteredChannel[] channels, string id)
{
    RegisteredChannel[] kept;
    bool removed;
    foreach (c; channels)
    {
        if (c.id == id)
            removed = true;
        else
            kept ~= c;
    }
    channels = kept;
    return removed;
}

bool findRegisteredChannel(const RegisteredChannel[] channels, string id, out RegisteredChannel found)
{
    auto norm = id.strip.toLower;
    foreach (c; channels)
    {
        if (c.id.toLower == norm)
        {
            found = c;
            return true;
        }
    }
    return false;
}

string resolveExecutableOnPath(string cmd)
{
    if (!cmd.length)
        return "";
    if (exists(cmd))
        return cmd;
    auto pathEnv = environment.get("PATH", environment.get("Path", ""));
    version (Windows)
    {
        enum sep = ';';
        string[] exts = [".exe", ".cmd", ".bat", ""];
    }
    else
    {
        enum sep = ':';
        string[] exts = [""];
    }
    foreach (dir; pathEnv.split(sep))
    {
        auto d = dir.strip;
        if (!d.length)
            continue;
        foreach (ext; exts)
        {
            auto cand = buildPath(d, cmd ~ ext);
            if (exists(cand))
                return cand;
        }
    }
    return "";
}

ChannelTestResult testChannel(const ref RegisteredChannel ch)
{
    ChannelTestResult r;
    r.channelId = ch.id;
    r.transport = ch.transport;
    if (ch.transport == "builtin")
    {
        r.ok = true;
        r.detail = "Built-in active harness conversation surface.";
        return r;
    }
    if (ch.transport == "cli")
    {
        auto resolved = resolveExecutableOnPath(ch.command.length ? ch.command : ch.id);
        r.resolvedPath = resolved;
        r.ok = resolved.length > 0;
        r.detail = r.ok
            ? ("Executable found on PATH: " ~ resolved)
            : ("Executable '" ~ (ch.command.length ? ch.command : ch.id) ~ "' not found on PATH.");
        return r;
    }
    if (ch.transport == "http" || ch.transport == "webhook")
    {
        if (!ch.endpoint.length)
        {
            r.detail = "No endpoint URL configured.";
            return r;
        }
        auto curl = resolveExecutableOnPath("curl");
        if (!curl.length)
        {
            r.detail = "curl is not available to probe " ~ ch.endpoint;
            return r;
        }
        string url = ch.endpoint;
        if (ch.transport == "http" && !url.canFind("/api/health"))
        {
            if (url[$ - 1] == '/')
                url = url[0 .. $ - 1];
            url ~= "/api/health";
        }
        try
        {
            auto res = execute([curl, "-fsS", "--max-time", "2", url], null, Config.suppressConsole);
            r.ok = res.status == 0;
            r.detail = r.ok ? ("Endpoint responded OK: " ~ url) : ("Endpoint unreachable: " ~ url);
        }
        catch (Exception exc)
        {
            r.detail = "Probe failed: " ~ exc.msg;
        }
        return r;
    }
    if (ch.transport == "email")
    {
        r.ok = ch.endpoint.length > 0;
        r.detail = r.ok ? ("Email bridge target: " ~ ch.endpoint) : "Configure target email address.";
        return r;
    }
    r.detail = "Unknown transport: " ~ ch.transport;
    return r;
}

ChannelSendResult sendToChannel(const ref RegisteredChannel ch,
    string harness, string conversationId, string topicId, string subject,
    string bodyText, string urgency, string layersFile, bool dryRun)
{
    ChannelSendResult r;
    r.channelId = ch.id;
    r.transport = ch.transport;
    r.dryRun = dryRun;

    if (!ch.enabled)
    {
        r.detail = "Channel '" ~ ch.id ~ "' is disabled in channels.json5.";
        return r;
    }

    if (ch.transport == "builtin")
    {
        r.ok = true;
        r.detail = "Delivered to active IDE chat surface.";
        return r;
    }

    if (ch.transport == "cli")
    {
        auto exe = ch.command.length ? ch.command : ch.id;
        string[] argv = [exe, "send"];
        if (harness.length)
            argv ~= ["--harness", harness];
        if (conversationId.length)
            argv ~= ["--conversation", conversationId];
        if (topicId.length)
            argv ~= ["--topic", topicId];
        if (subject.length)
            argv ~= ["--subject", subject];
        if (urgency.length)
            argv ~= ["--urgency", urgency];
        if (layersFile.length)
            argv ~= ["--layers-json", layersFile];
        else if (bodyText.length)
            argv ~= ["--summary", bodyText];
        if (ch.id == "gent-mail")
            argv ~= ["--no-email"];
        r.commandLine = argv;
        if (dryRun)
        {
            r.ok = true;
            r.detail = "Dry run: " ~ argv.join(" ");
            return r;
        }
        auto resolved = resolveExecutableOnPath(exe);
        if (!resolved.length)
        {
            r.detail = "Executable '" ~ exe ~ "' not found on PATH.";
            return r;
        }
        argv[0] = resolved;
        try
        {
            auto res = execute(argv, null, Config.suppressConsole);
            r.ok = res.status == 0;
            r.detail = res.output.strip;
        }
        catch (Exception exc)
        {
            r.detail = "Invoke failed: " ~ exc.msg;
        }
        return r;
    }

    if (ch.transport == "http" || ch.transport == "webhook")
    {
        if (!ch.endpoint.length)
        {
            r.detail = "No endpoint URL configured for channel '" ~ ch.id ~ "'.";
            return r;
        }
        JSONValue payload = JSONValue.emptyObject;
        payload["channel"] = ch.id;
        payload["harness"] = harness;
        payload["conversationId"] = conversationId;
        payload["topicId"] = topicId;
        payload["subject"] = subject;
        payload["body"] = bodyText;
        payload["urgency"] = urgency;
        if (layersFile.length && exists(layersFile))
        {
            try
                payload["layers"] = parseJSON(readText(layersFile));
            catch (Exception)
            {
            }
        }
        if (dryRun)
        {
            r.ok = true;
            r.detail = "Dry run POST " ~ ch.endpoint ~ " " ~ payload.toString();
            return r;
        }
        auto curl = resolveExecutableOnPath("curl");
        if (!curl.length)
        {
            r.detail = "curl not available on PATH.";
            return r;
        }
        auto res = execute([curl, "-fsS", "-X", "POST", "-H", "Content-Type: application/json",
            "-d", payload.toString(), ch.endpoint], null, Config.suppressConsole);
        r.ok = res.status == 0;
        r.detail = res.output.strip;
        return r;
    }

    r.detail = "Unsupported transport '" ~ ch.transport ~ "' for direct channel send.";
    return r;
}

/// Enumerate every app profile directory under `profilesDir` for Agent-bus Manager.
JSONValue listHarnessesJson(string profilesDir)
{
    JSONValue root = JSONValue.emptyObject;
    root["profilesDir"] = profilesDir;
    JSONValue[] apps;
    if (exists(profilesDir) && isDir(profilesDir))
    {
        string[] appNames;
        foreach (de; dirEntries(profilesDir, SpanMode.shallow))
            if (de.isDir)
            {
                import std.path : baseName;
                appNames ~= baseName(de.name);
            }
        sort(appNames);
        foreach (app; appNames)
        {
            auto folder = buildPath(profilesDir, app);
            string[] files;
            foreach (fe; dirEntries(folder, "*.json", SpanMode.shallow))
                files ~= fe.name;
            sort(files);
            JSONValue aj = JSONValue.emptyObject;
            aj["app"] = app;
            JSONValue[] versions;
            string latestVer;
            JSONValue[] opsSummary;
            foreach (fp; files)
            {
                try
                {
                    auto j = parseJSON(readText(fp));
                    if ("version" in j && j["version"].type == JSONType.string)
                    {
                        latestVer = j["version"].str;
                        versions ~= JSONValue(latestVer);
                    }
                }
                catch (Exception)
                {
                }
            }
            if (files.length)
            {
                try
                {
                    auto latest = parseJSON(readText(files[$ - 1]));
                    if ("operations" in latest && latest["operations"].type == JSONType.object)
                    {
                        foreach (opName, spec; latest["operations"].object)
                        {
                            JSONValue oj = JSONValue.emptyObject;
                            oj["operation"] = opName;
                            string[] doors;
                            if ("priority" in spec && spec["priority"].type == JSONType.array)
                                foreach (dv; spec["priority"].array)
                                    doors ~= dv.str;
                            else
                            {
                                foreach (k; ["mcp", "ipc", "acp", "gateway", "cli", "hack", "worst_case"])
                                    if (k in spec && spec[k].type != JSONType.null_)
                                        doors ~= k;
                            }
                            JSONValue[] dj;
                            foreach (d; doors)
                                dj ~= JSONValue(d);
                            oj["doors"] = JSONValue(dj);
                            opsSummary ~= oj;
                        }
                    }
                }
                catch (Exception)
                {
                }
            }
            aj["latestVersion"] = latestVer;
            aj["versions"] = JSONValue(versions);
            aj["operations"] = JSONValue(opsSummary);
            apps ~= aj;
        }
    }
    root["harnesses"] = JSONValue(apps);
    return root;
}

unittest
{
    auto cat = parseChannelCatalog(embeddedChannelProfilesKdl);
    assert(cat.profiles.length == 5);
    ChannelProfile gm;
    assert(findChannelProfile(cat, "gent-mail", gm));
    assert(gm.medium == "email" && gm.responseLayers && gm.maxTargetChars == 1400);
    auto brief = formatChannelBrief(gm, true);
    assert(brief.canFind("Activity Log") && brief.canFind("Response Layer Schema"));

    ChannelProfile sms;
    assert(findChannelProfile(cat, "sms", sms));
    assert(!sms.responseLayers && sms.maxTargetChars == 160);
}

unittest
{
    import std.file : remove, tempDir;
    import std.uuid : randomUUID;

    auto tmp = buildPath(tempDir(), "agent-bus-channels-" ~ randomUUID().toString() ~ ".json5");
    scope (exit) { if (exists(tmp)) remove(tmp); }
    auto list = loadRegisteredChannels(tmp);
    assert(list.length == 5);
    RegisteredChannel custom = RegisteredChannel("teams", "Microsoft Teams", "slack", "webhook", "",
        "https://example.invalid/hook", true, 60, "Team channel");
    upsertRegisteredChannel(list, custom);
    saveRegisteredChannels(list, tmp);
    auto reloaded = loadRegisteredChannels(tmp);
    assert(reloaded.length == 6);
    RegisteredChannel found;
    assert(findRegisteredChannel(reloaded, "teams", found));
    assert(found.enabled && found.name == "Microsoft Teams");
    assert(removeRegisteredChannel(reloaded, "teams"));
    assert(reloaded.length == 5);

    auto dry = sendToChannel(reloaded[0], "agy", "conv-1", "top-1", "Hello", "Hi there", "normal", "", true);
    assert(dry.ok && dry.dryRun && dry.commandLine.canFind("gent-mail"));
}
