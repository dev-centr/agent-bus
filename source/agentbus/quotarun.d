module agentbus.quotarun;

// `agent-bus quota-resume list|check|run`.
//
// check only reports. run re-prompts each due session through its door and
// records the attempt in the state file. Each entry carries its own next
// check (a reported reset, a probe, the provider table, or 24 hours), so a
// scheduler can call run as often as it likes: entries that are not due
// cost nothing. See docs/design/quota-resume.adoc.

import std.datetime : Clock, SysTime;
import std.file : exists, remove, timeLastModified, write;
import std.format : format;
import std.stdio : File, stderr, stdout, writeln;
import std.string : join;

import agentbus.cli : Args, catalogVersion, printResult, requestFrom, resolveDoors;
import agentbus.doors : Door;
import agentbus.execute : DoorRequest, DoorResult, Outcome, fillArgv, runAcp, runCli, runDoors;
import agentbus.quotareset;
import agentbus.quotaresume;

int quotaResume(Args args)
{
    if (args.logPath.length)
    {
        import std.file : mkdirRecurse;
        import std.path : dirName;

        mkdirRecurse(dirName(args.logPath));
        stdout.reopen(args.logPath, "a");
        stderr.reopen(args.logPath, "a");
        writeln("---- " ~ stamp(Clock.currTime) ~ " agent-bus " ~ catalogVersion ~ " quota-resume " ~ args.subcommand);
    }
    auto registry = args.registry.length ? args.registry : defaultRegistryPath();
    auto statePath = args.statePath.length ? args.statePath : statePathFor(registry);
    writeln("registry=" ~ registry);
    writeln("state=" ~ statePath);
    if (!exists(registry) && args.registry.length == 0)
    {
        // A scheduled run with nothing queued is not an error.
        writeln("nothing queued (no registry yet; copy schemas/quota-resume/quota-resume.example.json5 there)");
        return 0;
    }
    ResumeEntry[] entries;
    ProviderTable table;
    SysTime now;
    try
    {
        entries = loadRegistry(registry);
        table = loadProviders(providersPathFor(registry));
        now = args.now.length ? parseTime(args.now, "--now") : Clock.currTime;
    }
    catch (RegistryError exc)
    {
        stderr.writeln(exc.msg);
        return 1;
    }
    catch (ProvidersError exc)
    {
        stderr.writeln(exc.msg);
        return 1;
    }
    writeln("providers=" ~ table.source ~ (table.checked.length ? " checked=" ~ table.checked : ""));
    auto all = loadState(statePath);
    bool matched;
    foreach (entry; entries)
        if (args.entry.length == 0 || entry.id == args.entry)
            matched = true;
    if (!matched)
    {
        if (args.entry.length)
        {
            stderr.writeln("No entry '" ~ args.entry ~ "'.");
            return 1;
        }
        writeln("nothing queued (the registry has no entries)");
        return 0;
    }

    if (args.subcommand == "list")
    {
        foreach (entry; entries)
        {
            if (args.entry.length && entry.id != args.entry)
                continue;
            auto state = stateFor(all, entry);
            auto check = firstCheck(entry, state, table);
            writeln(format("entry id=%s app=%s version=%s operation=%s chat=%s model=%s enabled=%s next=%s source=%s last=%s",
                entry.id, entry.app, entry.versionText, entry.operation, entry.chatId.length ? entry.chatId : "(new)",
                entry.model.length ? entry.model : "(default)", entry.enabled, stamp(check.at), check.source,
                state is null || state.lastResult.length == 0 ? "never" : state.lastResult ~ "@" ~ state.lastAttemptAt));
        }
        return 0;
    }

    bool stateChanged;
    struct Due
    {
        ResumeEntry entry;
        string model;
    }

    Due[] due;
    SysTime earliest;
    bool hasEarliest;
    void noteNext(SysTime at)
    {
        if (!hasEarliest || at < earliest)
        {
            earliest = at;
            hasEarliest = true;
        }
    }

    foreach (entry; entries)
    {
        if (args.entry.length && entry.id != args.entry)
            continue;
        auto decision = decide(entry, stateFor(all, entry), now, table);
        auto info = table.find(entry.app);
        // Probe when the harness can say when it resets: before trusting the
        // table for a new entry, and before each resume to pick a model group.
        if (!args.noProbe && info !is null && info.hasProbe && (decision.needsProbe || decision.due))
        {
            string output, error;
            writeln(format("probe id=%s argv=%s", entry.id, info.probe.argv.join(" ")));
            GroupQuota[] groups;
            bool probed = runProbe(info.probe, output, error);
            if (probed)
            {
                try
                    groups = parseAgyUsage(output, info);
                catch (ProvidersError exc)
                {
                    probed = false;
                    error = exc.msg;
                }
            }
            if (!probed)
                writeln(format("probe-failed id=%s reason=%s (using %s)", entry.id, error, decision.source));
            else
            {
                foreach (g; groups)
                    foreach (b; g.buckets)
                        writeln(format("quota id=%s group=%s window=%s remaining=%.0f%% reset=%s", entry.id, g.id,
                            b.window, b.remaining * 100, b.hasReset ? stamp(b.resetAt) : "(not started)"));
                auto pinned = entry.model.length ? entry.model : "";
                auto earlier = stateFor(all, entry);
                auto preferred = groupOf(info, pinned);
                auto route = pickRoute(groups, preferred, pinned, entry.routeGroups, now);
                EntryState fresh;
                auto state = earlier is null ? fresh : *earlier;
                state.probedAt = now.toUTC.toISOExtString();
                if (route.open)
                {
                    NextCheck next;
                    next.at = now;
                    next.source = "probe";
                    next.note = route.note;
                    setNextCheck(state, entry, next);
                    all[entry.id] = state;
                    stateChanged = true;
                    // A group with headroom overrides a guess from the table or
                    // the 24-hour fallback; a failed-try backoff still holds.
                    auto again = decide(entry, &all[entry.id], now, table);
                    if (again.due)
                    {
                        writeln(format("due id=%s reason=%s model=%s", entry.id, route.note,
                            route.model.length ? route.model : "(default)"));
                        due ~= Due(entry, route.model);
                    }
                    else
                    {
                        writeln(format("wait id=%s reason=%s%s", entry.id, again.reason,
                            again.hasNext ? " next=" ~ stamp(again.nextAt) : ""));
                        if (again.hasNext)
                            noteNext(again.nextAt);
                    }
                    continue;
                }
                NextCheck next = route.hasNext ? NextCheck(route.nextAt, "probe", route.note)
                    : tableCheck(table, entry.app, now);
                setNextCheck(state, entry, next);
                all[entry.id] = state;
                stateChanged = true;
                writeln(format("wait id=%s reason=%s next=%s source=%s", entry.id, route.note, stamp(next.at), next.source));
                noteNext(next.at);
                continue;
            }
        }
        if (decision.due)
        {
            writeln(format("due id=%s reason=%s", entry.id, decision.reason));
            due ~= Due(entry, entry.model);
        }
        else
        {
            writeln(format("wait id=%s reason=%s%s", entry.id, decision.reason,
                decision.hasNext ? " next=" ~ stamp(decision.nextAt) : ""));
            if (decision.hasNext)
                noteNext(decision.nextAt);
        }
    }
    // A probe only reads quota, so check and --dry-run keep what it learned.
    if (stateChanged)
        saveState(statePath, all);
    scope (exit)
        if (hasEarliest)
            writeln("next_due=" ~ stamp(earliest));
    if (args.subcommand == "check")
        return 0;
    if (due.length == 0)
        return 0;

    auto lock = registry ~ ".lock";
    if (!args.dryRun)
    {
        if (exists(lock) && Clock.currTime - timeLastModified(lock) < hoursOf(3))
        {
            writeln("locked=" ~ lock ~ " (another run is still going)");
            return 0;
        }
        write(lock, format("agent-bus %s %s\n", catalogVersion, Clock.currTime.toUTC.toISOExtString()));
    }
    scope (exit)
        if (!args.dryRun && exists(lock))
            remove(lock);

    bool anyFailed;
    foreach (item; due)
    {
        auto entry = item.entry;
        Door[] doors;
        string error;
        DoorResult result;
        auto request = requestFor(entry, item.model);
        if (!resolveDoors(args.profiles, entry.app, entry.versionText, entry.operation, doors, error))
        {
            result.message = error;
        }
        else
        {
            auto door = doors[0];
            // A new session opened by an earlier try is reused, so a retry does not
            // leave one empty chat per attempt.
            auto earlier = stateFor(all, entry);
            if (door.kind == "acp" && request.chatId.length == 0 && earlier !is null && earlier.sessionId.length)
                request.chatId = earlier.sessionId;
            if (args.dryRun)
            {
                writeln(format("would-run id=%s door=%s model=%s %s", entry.id, door.kind,
                    request.model.length ? request.model : "(default)", describe(door, request)));
                continue;
            }
            writeln(format("run id=%s door=%s model=%s %s", entry.id, door.kind,
                request.model.length ? request.model : "(default)", describe(door, request)));
            if (door.kind == "acp" || door.kind == "cli" || door.kind == "ipc" || door.kind == "gateway")
                result = runDoors(doors, request, true, true);
            else
                result.message = "quota-resume drives ipc, gateway, acp, and cli doors only. Operation " ~ entry.operation
                    ~ " resolved to a " ~ door.kind ~ " door.";
        }
        if (args.dryRun)
        {
            writeln(format("would-fail id=%s reason=%s", entry.id, result.message));
            continue;
        }
        printResult(result);
        writeln(format("result id=%s outcome=%s", entry.id, cast(string) result.outcome));
        EntryState fresh;
        auto existing = stateFor(all, entry);
        auto state = existing is null ? fresh : *existing;
        // --now pins the clock for a rehearsal; a real run uses the time the turn ended.
        auto finished = args.now.length ? now : Clock.currTime;
        record(state, entry, cast(string) result.outcome, result.message, result.sessionId, finished);
        state.routedModel = request.model != entry.model ? request.model : "";
        if (result.outcome == Outcome.quota)
        {
            auto next = afterQuota(entry, result, table, finished, args.noProbe);
            setNextCheck(state, entry, next);
            writeln(format("next id=%s at=%s source=%s note=%s", entry.id, stamp(next.at), next.source, next.note));
            noteNext(next.at);
        }
        all[entry.id] = state;
        saveState(statePath, all);
        if (result.outcome == Outcome.failed || result.outcome == Outcome.auth)
            anyFailed = true;
    }
    return anyFailed ? 1 : 0;
}

/// The next check after a quota answer: the time the answer names, else a
/// probe, else the provider table, else 24 hours.
NextCheck afterQuota(ResumeEntry entry, DoorResult result, const(ProviderTable) table, SysTime now, bool noProbe)
{
    NextCheck next;
    SysTime at;
    if (parseResetText(result.message ~ "\n" ~ result.text, now, at))
    {
        next.at = at;
        next.source = "reported";
        next.note = "the quota answer named the reset";
        return next;
    }
    auto info = table.find(entry.app);
    if (!noProbe && info !is null && info.hasProbe)
    {
        string output, error;
        if (runProbe(info.probe, output, error))
        {
            try
            {
                auto groups = parseAgyUsage(output, info);
                auto route = pickRoute(groups, groupOf(info, entry.model), entry.model, entry.routeGroups, now);
                if (route.open)
                {
                    // The harness said spent but the probe shows room: try the
                    // open group on the next run instead of waiting a window.
                    next.at = now;
                    next.source = "probe";
                    next.note = route.note;
                    return next;
                }
                if (route.hasNext)
                {
                    next.at = route.nextAt;
                    next.source = "probe";
                    next.note = route.note;
                    return next;
                }
            }
            catch (ProvidersError)
            {
            }
        }
    }
    return tableCheck(table, entry.app, now);
}

DoorRequest requestFor(ResumeEntry entry, string model = null)
{
    DoorRequest request;
    request.chatId = entry.chatId;
    request.text = entry.prompt;
    request.cwd = entry.cwd;
    request.permission = entry.permission;
    request.timeoutSeconds = entry.timeoutSeconds;
    request.clientVersion = catalogVersion;
    request.model = model is null ? entry.model : model;
    // The per-model brief, as submit --model sends it.
    if (request.model.length && entry.style != "none")
    {
        import agentbus.style : composePrompt, loadCatalog, resolveStyle;

        auto choice = resolveStyle(loadCatalog(), request.model, entry.style);
        request.text = composePrompt(choice.brief, entry.prompt);
    }
    return request;
}

private string describe(Door door, DoorRequest request)
{
    if (door.kind == "acp")
        return "acp=" ~ door.launch.join(" ") ~ " " ~ door.detail ~ (request.chatId.length ? " session=" ~ request.chatId : "");
    if (door.kind == "cli")
    {
        string missing;
        return "cli=" ~ fillArgv(door.argv, request, missing, door.modelArgs).join(" ");
    }
    return "detail=" ~ door.detail;
}

/// Local time with its offset, so a scheduler log reads in the owner's zone.
string stamp(SysTime time)
{
    auto local = time.toLocalTime;
    auto offset = local.utcOffset.total!"minutes";
    auto sign = offset < 0 ? '-' : '+';
    if (offset < 0)
        offset = -offset;
    return format("%04d-%02d-%02dT%02d:%02d:%02d%s%02d:%02d", local.year, cast(int) local.month, local.day,
        local.hour, local.minute, local.second, sign, offset / 60, offset % 60);
}

private auto hoursOf(long count)
{
    import core.time : hours;
    return hours(count);
}

unittest
{
    import std.algorithm : canFind;
    import std.string : indexOf;

    auto entries = parseRegistry(sample);
    auto request = requestFor(entries[0]);
    assert(request.chatId == "chat-1" && request.permission == "reject" && request.timeoutSeconds == 1800);
    assert(request.model.length == 0 && request.text == entries[0].prompt);
    assert(stamp(SysTime.fromISOExtString("2026-12-05T12:00:00Z")).indexOf("2026-12-05T") == 0);

    // A routed model gets the per-model brief ahead of the prompt.
    auto routed = requestFor(entries[1], "claude-opus-5-5-high");
    assert(routed.model == "claude-opus-5-5-high");
    assert(routed.text.indexOf("Task:\n" ~ entries[1].prompt) > 0);
    auto plain = entries[1];
    plain.style = "none";
    assert(requestFor(plain, "claude-opus-5-5-high").text == plain.prompt);
}

unittest
{
    import core.time : hours, minutes;

    auto table = loadProviders("");
    auto entries = parseRegistry(sample);
    auto now = SysTime.fromISOExtString("2026-12-06T21:00:00Z");
    DoorResult said;
    said.message = "You've hit your usage limit. Try again in 45 minutes.";
    auto reported = afterQuota(entries[0], said, table, now, true);
    assert(reported.source == "reported" && reported.at == now + minutes(45));
    DoorResult silent;
    silent.message = "usage limit";
    auto fromTable = afterQuota(entries[0], silent, table, now, true);
    assert(fromTable.source == "table" && fromTable.at == now + hours(24), "cursor checks daily");
    auto unknown = entries[0];
    unknown.app = "unlisted";
    assert(afterQuota(unknown, silent, table, now, true).source == "fallback");
}
