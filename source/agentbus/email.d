module agentbus.email;

import std.algorithm : canFind;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : indexOf, lineSplitter, strip, toLower;

/// Parsed email envelope routed through agent-bus to a harness.
struct EmailEnvelope
{
    string fromAddr;
    string toAddr;
    string subject;
    string messageId;
    string inReplyTo;
    string conversationId;
    string sourceConversationId;
    string topicId;
    string referencedTopics;
    string harness;
    string chatId;
    string deeplink;
    string reportUrl;
    string bodyText;
    string sourceFormat; // "rfc5322" or "json"
}

/// Extract bare address from `Name <user@host>` or return trimmed input.
string extractEmailAddress(string raw) @safe pure
{
    auto s = raw.strip;
    auto lt = s.indexOf('<');
    auto gt = s.indexOf('>');
    if (lt >= 0 && gt > lt + 1)
        return s[lt + 1 .. gt].strip;
    return s;
}

/// Infer the agent-bus app slug from a recipient address like `cursor+chat123@example.com`.
/// Optionally extracts `+subaddress` into `extractedChatId`.
string inferHarnessFromAddress(string toAddr, out string extractedChatId) @safe pure
{
    extractedChatId = "";
    auto addr = extractEmailAddress(toAddr);
    auto at = addr.indexOf('@');
    auto local = at >= 0 ? addr[0 .. at] : addr;
    auto plus = local.indexOf('+');
    if (plus >= 0)
    {
        extractedChatId = local[plus + 1 .. $].strip;
        local = local[0 .. plus];
    }
    local = local.strip.toLower;
    switch (local)
    {
    case "antigravity":
        return "antigravity";
    case "agy":
        return "agy";
    case "cursor":
        return "cursor";
    case "harness":
    case "devcentr-harness":
        return "harness";
    case "claude":
    case "claude-code":
        return "claude";
    case "codex":
        return "codex";
    case "grok":
        return "grok";
    case "grok-bot":
        return "grok-bot";
    case "hermes":
        return "hermes";
    case "gent-mail":
    case "agent-mail":
        return "";
    default:
        return local;
    }
}

/// Overload without chatId extraction.
string inferHarnessFromAddress(string toAddr) @safe pure
{
    string unused;
    return inferHarnessFromAddress(toAddr, unused);
}

/// Default agent-bus operation for a harness when the caller omits `--operation`.
string defaultOperationForApp(string app, bool hasChatId) @safe pure
{
    switch (app.toLower)
    {
    case "antigravity":
        return hasChatId ? "send-message" : "new-conversation";
    case "agy":
    case "cursor":
        return hasChatId ? "acp-session-prompt" : "acp-session-new";
    case "hermes":
        return hasChatId ? "acp-session-prompt" : "acp-session-new";
    case "codex":
        return hasChatId ? "queue-message" : "start-headless";
    case "claude":
        return hasChatId ? "prompt-session" : "start-headless";
    case "harness":
        return "prompt-node";
    case "grok-bot":
        return "send-prompt";
    default:
        return "start-headless";
    }
}

/// Parse either JSON or RFC-5322 email envelope text.
EmailEnvelope parseEmailEnvelope(string raw) @safe
{
    EmailEnvelope env;
    auto trimmed = raw.strip;
    if (!trimmed.length)
    {
        env.sourceFormat = "rfc5322";
        return env;
    }
    if (trimmed[0] == '{')
        return parseJsonEnvelope(trimmed);
    return parseRfc5322Envelope(raw);
}

private string jsonStr(const ref JSONValue obj, string key) @safe
{
    if (auto p = key in obj)
        if (p.type == JSONType.string)
            return p.str;
    return "";
}

private EmailEnvelope parseJsonEnvelope(string raw) @safe
{
    EmailEnvelope env;
    env.sourceFormat = "json";
    auto j = parseJSON(raw);
    if (j.type != JSONType.object)
        return env;
    env.fromAddr = jsonStr(j, "from");
    if (!env.fromAddr.length)
        env.fromAddr = jsonStr(j, "from_addr");
    env.toAddr = jsonStr(j, "to");
    if (!env.toAddr.length)
        env.toAddr = jsonStr(j, "to_addr");
    env.subject = jsonStr(j, "subject");
    env.messageId = jsonStr(j, "message_id");
    env.inReplyTo = jsonStr(j, "in_reply_to");
    env.conversationId = jsonStr(j, "conversation_id");
    env.sourceConversationId = jsonStr(j, "source_conversation_id");
    env.topicId = jsonStr(j, "topic_id");
    env.referencedTopics = jsonStr(j, "referenced_topics");
    env.harness = jsonStr(j, "harness");
    env.chatId = jsonStr(j, "chat_id");
    env.deeplink = jsonStr(j, "deeplink");
    env.reportUrl = jsonStr(j, "report_url");
    env.bodyText = jsonStr(j, "body");
    if (!env.bodyText.length)
        env.bodyText = jsonStr(j, "body_text");
    fillDerivedFields(env);
    return env;
}

private EmailEnvelope parseRfc5322Envelope(string raw) @safe
{
    EmailEnvelope env;
    env.sourceFormat = "rfc5322";
    string lastHeader;
    bool inBody = false;
    string[] bodyLines;
    string[string] headers;

    foreach (line; raw.lineSplitter())
    {
        if (!inBody)
        {
            if (line.strip.length == 0)
            {
                inBody = true;
                continue;
            }
            if ((line[0] == ' ' || line[0] == '\t') && lastHeader.length)
            {
                headers[lastHeader] = headers[lastHeader] ~ " " ~ line.strip;
                continue;
            }
            auto colon = line.indexOf(':');
            if (colon > 0)
            {
                auto key = line[0 .. colon].strip.toLower;
                auto val = line[colon + 1 .. $].strip;
                headers[key] = val;
                lastHeader = key;
            }
            else
            {
                // No header separator — treat entire remainder as body.
                inBody = true;
                bodyLines ~= line;
            }
        }
        else
        {
            bodyLines ~= line;
        }
    }

    env.fromAddr = headers.get("from", "");
    env.toAddr = headers.get("to", "");
    env.subject = headers.get("subject", "");
    env.messageId = headers.get("message-id", "");
    env.inReplyTo = headers.get("in-reply-to", "");
    env.conversationId = headers.get("x-gent-mail-conversation", "");
    env.sourceConversationId = headers.get("x-gent-mail-source-conversation", "");
    env.topicId = headers.get("x-gent-mail-topic", "");
    env.referencedTopics = headers.get("x-gent-mail-referenced-topics", "");
    env.harness = headers.get("x-gent-mail-harness", "");
    env.chatId = headers.get("x-gent-mail-chat-id", "");
    env.deeplink = headers.get("x-gent-mail-deeplink", "");
    env.reportUrl = headers.get("x-gent-mail-report-url", "");

    import std.array : join;
    env.bodyText = bodyLines.join("\n").strip;
    fillDerivedFields(env);
    return env;
}

private void fillDerivedFields(ref EmailEnvelope env) @safe pure
{
    string subChatId;
    auto inferred = inferHarnessFromAddress(env.toAddr, subChatId);
    if (!env.harness.length && inferred.length)
        env.harness = inferred;
    if (!env.chatId.length && subChatId.length)
        env.chatId = subChatId;
    if (!env.chatId.length && env.conversationId.length)
        env.chatId = env.conversationId;
    if (!env.conversationId.length && env.chatId.length)
        env.conversationId = env.chatId;
}

/// Format an email envelope with explicit disclosure so the receiving agent knows
/// this turn arrived as an email routed via agent-bus.
string formatEmailDisclosurePrompt(const ref EmailEnvelope env) @safe
{
    string outText = "[Gent Mail — Email Envelope Delivered via agent-bus]\n";
    outText ~= "Format: email-reply (you are receiving an email message routed into this chat)\n";
    if (env.fromAddr.length)
        outText ~= "From: " ~ env.fromAddr ~ "\n";
    if (env.toAddr.length)
        outText ~= "To: " ~ env.toAddr ~ "\n";
    if (env.subject.length)
        outText ~= "Subject: " ~ env.subject ~ "\n";
    if (env.messageId.length)
        outText ~= "Message-ID: " ~ env.messageId ~ "\n";
    if (env.inReplyTo.length)
        outText ~= "In-Reply-To: " ~ env.inReplyTo ~ "\n";
    if (env.conversationId.length)
        outText ~= "Conversation-ID: " ~ env.conversationId ~ "\n";
    if (env.sourceConversationId.length)
        outText ~= "Source-Conversation: " ~ env.sourceConversationId ~ "\n";
    if (env.topicId.length)
        outText ~= "Topic-ID: " ~ env.topicId ~ "\n";
    if (env.referencedTopics.length)
        outText ~= "Referenced-Topics: " ~ env.referencedTopics ~ "\n";
    if (env.deeplink.length)
        outText ~= "Deeplink: " ~ env.deeplink ~ "\n";
    if (env.reportUrl.length)
        outText ~= "HTML-Report: " ~ env.reportUrl ~ "\n";
    outText ~= "Reply-Contract: Keep your email/chat follow-up concise and tweet-like; place detailed notes in a shadcn/ui HTML report via gent-mail.\n";
    outText ~= "--- email body ---\n";
    outText ~= env.bodyText;
    return outText;
}

unittest
{
    const rfc = "From: Ryan <ryan@example.com>\r\n"
        ~ "To: Cursor Agent <cursor+abc123@example.com>\r\n"
        ~ "Subject: Re: Follow-up on layout\r\n"
        ~ "Message-ID: <msg-2@example.com>\r\n"
        ~ "In-Reply-To: <msg-1@example.com>\r\n"
        ~ "X-Gent-Mail-Deeplink: cursor://chat/abc123\r\n"
        ~ "X-Gent-Mail-Report-Url: http://127.0.0.1:47821/reports/r1.html\r\n"
        ~ "\r\n"
        ~ "Looks good, ship it.\r\n";

    auto env = parseEmailEnvelope(rfc);
    assert(env.sourceFormat == "rfc5322");
    assert(env.harness == "cursor");
    assert(env.chatId == "abc123");
    assert(env.conversationId == "abc123");
    assert(env.subject == "Re: Follow-up on layout");
    assert(env.bodyText == "Looks good, ship it.");
    assert(env.deeplink == "cursor://chat/abc123");

    auto prompt = formatEmailDisclosurePrompt(env);
    assert(prompt.canFind("[Gent Mail — Email Envelope Delivered via agent-bus]"));
    assert(prompt.canFind("Format: email-reply"));
    assert(prompt.canFind("In-Reply-To: <msg-1@example.com>"));
    assert(prompt.canFind("Reply-Contract:"));
    assert(prompt.canFind("Looks good, ship it."));
}

unittest
{
    const j = `{"from":"me@example.com","to":"antigravity@example.com","subject":"Status","conversation_id":"conv-42","body":"Please verify CI."}`;
    auto env = parseEmailEnvelope(j);
    assert(env.sourceFormat == "json");
    assert(env.harness == "antigravity");
    assert(env.chatId == "conv-42");
    assert(env.bodyText == "Please verify CI.");
    assert(defaultOperationForApp(env.harness, true) == "send-message");
    assert(defaultOperationForApp("antigravity", false) == "new-conversation");
    assert(defaultOperationForApp("agy", true) == "acp-session-prompt");
    assert(defaultOperationForApp("agy", false) == "acp-session-new");
    assert(defaultOperationForApp("harness", true) == "prompt-node");
    assert(defaultOperationForApp("codex", false) == "start-headless");
    assert(defaultOperationForApp("codex", true) == "queue-message");
    assert(defaultOperationForApp("hermes", false) == "acp-session-new");
    assert(defaultOperationForApp("hermes", true) == "acp-session-prompt");
    assert(defaultOperationForApp("claude", false) == "start-headless");
    assert(defaultOperationForApp("claude", true) == "prompt-session");
    assert(inferHarnessFromAddress("grok@example.com") == "grok");
    string botTarget;
    assert(inferHarnessFromAddress("grok-bot+General@example.com", botTarget) == "grok-bot");
    assert(botTarget == "General");
    assert(defaultOperationForApp("grok-bot", true) == "send-prompt");
}
