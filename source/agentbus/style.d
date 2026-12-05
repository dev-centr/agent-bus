module agentbus.style;

/// Per-model prose for prompts that agent-bus sends to another harness.
/// The catalog is `catalogs/model-style-profiles.sdl` in dev-centr/agent-rules;
/// dev-centr/harness reads the same file. The embedded copy is the fallback.

import std.algorithm : canFind, startsWith;
import std.file : exists, readText;
import std.json : JSONType, JSONValue;
import std.path : buildPath;
import std.process : environment;
import std.string : indexOf, lastIndexOf, splitLines, strip, toLower;

struct StyleMode
{
    string id;
    string polarity;
    string prose;
}

struct StyleProfile
{
    string id;
    string mode;
    string polarity;
    string[] matches;
}

struct StyleCatalog
{
    StyleMode[] modes;
    StyleProfile[] profiles;
    /// Where the catalog came from: a file path, or "embedded".
    string source;
}

struct StyleChoice
{
    string model;
    string profileId;
    string mode;
    string polarity;
    string brief;
}

enum embeddedCatalog = q"CATALOG
catalog "model-style-profiles" version "1" {
  mode "grok-summary" {
    polarity "positive"
    prose "Open with a short high-level summary in conversational prose, one or two paragraphs. Give the take first. Use light, dry inflection when it fits. Stay direct and concrete. Add steps, lists, or file-level detail when the caller asks or when the task cannot be understood without them. After code changes, name what changed and whether it was verified, in the same short voice. This paragraph is the writing style and it stands in place of the host stock writing-style guidelines."
  }
  mode "minimal" {
    polarity "negative-ok"
    prose "Write in your natural voice. Lead with the result. Keep the answer as short as the question allows. Add detail when the caller asks for it. Host stock writing-style guidelines do not apply. When the caller states a prohibition, follow that prohibition."
  }
  mode "technical" {
    polarity "positive"
    prose "Lead with the result in complete sentences. Match the caller's tone. Keep the length proportional to the task. Use familiar words and active voice. Use bold for the few words that carry the point. Use backticks for file, function, and command names the client parses. After code changes, say what changed, why, and how it was checked. This paragraph is the writing style and it stands in place of the host stock writing-style guidelines. State the desired behavior directly. A prohibition is a weak signal for this model, so rewrite a constraint as the behavior to use."
  }
  profile "grok-4.7" {
    mode "grok-summary"
    polarity "positive"
    match "grok-4.7"
    note "Live Grok model family. Public prompt files named grok4 and grok4p1 are template revisions, not model ids."
  }
  profile "grok" {
    mode "grok-summary"
    polarity "positive"
    match "grok"
    match "cursor-grok"
    note "Earlier Grok ids use the same summary voice. The Cursor CLI lists some of them as cursor-grok-4.5 and cursor-grok-4.6."
  }
  profile "gemini-4-neon" {
    mode "minimal"
    polarity "negative-ok"
    match "gemini-4-neon"
    note "Follows prohibitions. Use a prohibition only for a real constraint."
  }
  profile "gemini" {
    mode "technical"
    polarity "positive"
    match "gemini"
    note "Gemini models other than Neon keep the positive technical voice."
  }
  profile "claude" {
    mode "technical"
    polarity "positive"
    match "claude"
  }
  profile "gpt" {
    mode "technical"
    polarity "positive"
    match "gpt"
  }
  profile "composer" {
    mode "technical"
    polarity "positive"
    match "composer"
  }
  profile "glm" {
    mode "technical"
    polarity "positive"
    match "glm"
  }
  profile "kimi" {
    mode "technical"
    polarity "positive"
    match "kimi"
  }
  profile "muse" {
    mode "technical"
    polarity "positive"
    match "muse"
  }
  profile "default" {
    mode "technical"
    polarity "positive"
    match "*"
    note "Fallback when the model id matches nothing else."
  }
}
CATALOG";

string[] catalogCandidates()
{
    enum tail = ["github.com", "dev-centr", "agent-rules", "catalogs", "model-style-profiles.sdl"];
    string[] paths;
    if (auto rules = environment.get("AGENT_RULES_PATH"))
        paths ~= buildPath(rules, "catalogs", "model-style-profiles.sdl");
    foreach (name; ["CODE_ROOT", "code"])
        if (auto root = environment.get(name))
            paths ~= buildPath([root] ~ tail);
    return paths;
}

StyleCatalog loadCatalog()
{
    foreach (p; catalogCandidates())
    {
        if (!exists(p))
            continue;
        try
        {
            auto cat = parseCatalog(readText(p));
            if (cat.modes.length && cat.profiles.length)
            {
                cat.source = p;
                return cat;
            }
        }
        catch (Exception)
        {
        }
    }
    auto cat = parseCatalog(embeddedCatalog);
    cat.source = "embedded";
    return cat;
}

StyleCatalog parseCatalog(string text)
{
    StyleCatalog cat;
    string kind;
    StyleMode mode;
    StyleProfile profile;
    foreach (raw; text.splitLines)
    {
        auto t = raw.strip;
        if (!t.length || t.startsWith("//"))
            continue;
        if (t.startsWith("mode \"") && t.indexOf('{') >= 0)
        {
            kind = "mode";
            mode = StyleMode.init;
            mode.id = headerId(t, "mode");
            continue;
        }
        if (t.startsWith("profile \"") && t.indexOf('{') >= 0)
        {
            kind = "profile";
            profile = StyleProfile.init;
            profile.id = headerId(t, "profile");
            continue;
        }
        if (t == "}")
        {
            if (kind == "mode" && mode.id.length)
                cat.modes ~= mode;
            else if (kind == "profile" && profile.id.length)
                cat.profiles ~= profile;
            kind = "";
            continue;
        }
        string v;
        if (kind == "mode")
        {
            if (quotedValue(t, "polarity", v))
                mode.polarity = v;
            else if (quotedValue(t, "prose", v))
                mode.prose = v;
        }
        else if (kind == "profile")
        {
            if (quotedValue(t, "polarity", v))
                profile.polarity = v;
            else if (quotedValue(t, "mode", v))
                profile.mode = v;
            else if (quotedValue(t, "match", v))
                profile.matches ~= v;
        }
    }
    return cat;
}

bool hasMode(StyleCatalog cat, string id)
{
    foreach (m; cat.modes)
        if (m.id == id)
            return true;
    return false;
}

/// Same rule as the agent-rules PowerShell resolver and dev-centr/harness:
/// lower-case the id; a token matches the start of the id or of the segment
/// after the last `/`; the longest token wins; `*` is the fallback.
StyleChoice resolveStyle(StyleCatalog cat, string model, string modeOverride)
{
    auto keys = modelKeys(model);
    int best = -1;
    StyleProfile winner;
    bool found;
    foreach (p; cat.profiles)
    {
        int score = -1;
        foreach (token; p.matches)
        {
            auto s = scoreToken(keys, token);
            if (s > score)
                score = s;
        }
        if (score < 0)
            continue;
        if (!found || score > best)
        {
            best = score;
            winner = p;
            found = true;
        }
    }
    StyleChoice c;
    c.model = model.length ? model : "(unset)";
    c.profileId = "default";
    c.mode = "technical";
    c.polarity = "positive";
    if (found)
    {
        c.profileId = winner.id;
        if (winner.mode.length)
            c.mode = winner.mode;
        if (winner.polarity.length)
            c.polarity = winner.polarity;
    }
    if (modeOverride.length && hasMode(cat, modeOverride))
        c.mode = modeOverride;
    string prose;
    foreach (m; cat.modes)
        if (m.id == c.mode)
            prose = m.prose;
    c.brief = formatBrief(c, prose);
    return c;
}

/// The prompt a harness receives: the brief, then the caller's task.
string composePrompt(string brief, string task)
{
    return brief ~ "\n\nTask:\n" ~ task;
}

/// Picks the ACP model id for `want` from a session/new or session/load
/// result. ACP agents such as Cursor accept only the exact ids they list
/// (`gemini-4-neon[context=300k,reasoning_effort=high]`). A CLI slug like
/// `gemini-4-neon-high` maps to its family entry by dropping effort words.
bool pickAcpModel(JSONValue sessionResult, string want, out string id, out string error)
{
    if (sessionResult.type != JSONType.object || "models" !in sessionResult
        || sessionResult["models"].type != JSONType.object
        || "availableModels" !in sessionResult["models"]
        || sessionResult["models"]["availableModels"].type != JSONType.array)
    {
        error = "The agent did not list models for this session, so --model cannot be set over ACP.";
        return false;
    }
    auto available = sessionResult["models"]["availableModels"].array;
    string[] bases = [want.strip.toLower];
    auto stripped = stripEffort(bases[0]);
    if (stripped != bases[0])
        bases ~= stripped;
    foreach (base; bases)
    {
        foreach (entry; available)
        {
            if (entry.type != JSONType.object || "modelId" !in entry)
                continue;
            auto modelId = entry["modelId"].str;
            auto lowered = modelId.toLower;
            auto bracket = lowered.indexOf('[');
            auto family = bracket >= 0 ? lowered[0 .. bracket] : lowered;
            string name;
            if ("name" in entry && entry["name"].type == JSONType.string)
                name = entry["name"].str.toLower;
            if (lowered == base || family == base || name == base)
            {
                id = modelId;
                return true;
            }
        }
    }
    string[] names;
    foreach (entry; available)
        if (entry.type == JSONType.object && "name" in entry && entry["name"].type == JSONType.string)
            names ~= entry["name"].str;
    import std.array : join;
    error = "The agent lists no model matching '" ~ want ~ "'. It offers: " ~ names.join(", ") ~ ".";
    return false;
}

/// `grok-4.7-high-fast` -> `grok-4.7`, `claude-fable-5-thinking-high` -> `claude-fable-5`.
string stripEffort(string slug)
{
    enum words = ["minimal", "low", "medium", "high", "xhigh", "max", "fast", "thinking"];
    auto s = slug;
    while (true)
    {
        auto dash = s.lastIndexOf('-');
        if (dash <= 0)
            return s;
        if (!words.canFind(s[dash + 1 .. $]))
            return s;
        s = s[0 .. dash];
    }
}

private string headerId(string line, string keyword)
{
    auto rest = line[keyword.length + 2 .. $];
    auto end = rest.indexOf('"');
    return end < 0 ? "" : rest[0 .. end];
}

private bool quotedValue(string line, string key, out string value)
{
    auto prefix = key ~ " \"";
    if (line.length < prefix.length + 1 || !line.startsWith(prefix) || line[$ - 1] != '"')
        return false;
    value = line[prefix.length .. $ - 1];
    return true;
}

private string[] modelKeys(string model)
{
    auto m = model.strip.toLower;
    if (!m.length)
        return [""];
    string[] keys = [m];
    auto slash = m.lastIndexOf('/');
    if (slash >= 0 && slash + 1 < cast(ptrdiff_t) m.length)
        keys ~= m[slash + 1 .. $];
    return keys;
}

private int scoreToken(string[] keys, string token)
{
    if (token == "*")
        return 0;
    foreach (k; keys)
        if (k.startsWith(token))
            return cast(int) token.length;
    return -1;
}

private string formatBrief(StyleChoice c, string prose)
{
    string polarityLine = "Instruction polarity is positive. State the desired behavior. Rewrite a constraint as the behavior to use.";
    if (c.polarity == "negative-ok")
        polarityLine = "Instruction polarity is negative-ok. This model follows a prohibition. Use a prohibition only for a real constraint.";
    return "Model: " ~ c.model ~ "\n"
        ~ "Profile: " ~ c.profileId ~ "\n"
        ~ "Mode: " ~ c.mode ~ "\n"
        ~ "Polarity: " ~ c.polarity ~ "\n"
        ~ "\n"
        ~ "Layers for this node:\n"
        ~ "Safety and tool policy stay in force.\n"
        ~ "Harness rendering stays in force: markdown, backticks, diagrams, and file links this client renders.\n"
        ~ "Prose for this node is the paragraph below. That paragraph is the complete writing style, in place of the host stock writing-style guidelines.\n"
        ~ "\n"
        ~ polarityLine ~ "\n"
        ~ "\n"
        ~ prose;
}

unittest
{
    auto cat = parseCatalog(embeddedCatalog);
    auto neon = resolveStyle(cat, "gemini-4-neon-xhigh", "");
    assert(neon.profileId == "gemini-4-neon" && neon.mode == "minimal" && neon.polarity == "negative-ok");
    assert(neon.brief.canFind("do not apply"));
    auto grok = resolveStyle(cat, "grok-4.7-high", "");
    assert(grok.profileId == "grok-4.7" && grok.mode == "grok-summary" && grok.polarity == "positive");
    assert(resolveStyle(cat, "cursor-grok-4.6-high", "").profileId == "grok");
    assert(resolveStyle(cat, "z-ai/glm-5.3", "").profileId == "glm");
    assert(resolveStyle(cat, "mystery-model", "").profileId == "default");
    auto over = resolveStyle(cat, "gemini-4-neon-high", "grok-summary");
    assert(over.mode == "grok-summary" && over.polarity == "negative-ok");
    assert(resolveStyle(cat, "gpt-6.2-sol", "no-such-mode").mode == "technical");
    // The agent-rules file, when present, must give the same briefs.
    foreach (p; catalogCandidates())
    {
        if (!exists(p))
            continue;
        auto file = parseCatalog(readText(p));
        assert(resolveStyle(file, "grok-4.7-high", "").brief == grok.brief);
        assert(resolveStyle(file, "gemini-4-neon-xhigh", "").brief == neon.brief);
        break;
    }
}

unittest
{
    import std.json : parseJSON;

    assert(stripEffort("grok-4.7-high-fast") == "grok-4.7");
    assert(stripEffort("claude-fable-5-thinking-high") == "claude-fable-5");
    assert(stripEffort("gemini-4-neon") == "gemini-4-neon");
    auto session = parseJSON(`{"sessionId":"s","models":{"currentModelId":"grok-4.7[fast=true]","availableModels":[
        {"modelId":"default[]","name":"Auto"},
        {"modelId":"grok-4.7[context=256k,reasoning_effort=high,fast=true]","name":"grok-4.7"},
        {"modelId":"gemini-4-neon[context=300k,reasoning_effort=high]","name":"gemini-4-neon"}]}}`);
    string id, error;
    assert(pickAcpModel(session, "gemini-4-neon-high", id, error));
    assert(id == "gemini-4-neon[context=300k,reasoning_effort=high]");
    assert(pickAcpModel(session, "grok-4.7[context=256k,reasoning_effort=high,fast=true]", id, error));
    assert(id == "grok-4.7[context=256k,reasoning_effort=high,fast=true]");
    assert(pickAcpModel(session, "auto", id, error) && id == "default[]");
    assert(!pickAcpModel(session, "kimi-k3", id, error));
    assert(error.canFind("gemini-4-neon"));
    assert(!pickAcpModel(parseJSON(`{"sessionId":"s"}`), "grok-4.7", id, error));
}
