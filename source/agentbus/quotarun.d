module agentbus.quotarun;

// `agent-bus quota-resume list|check|run`.
//
// check only reports. run re-prompts each due session through its door and
// records the attempt in the state file. Schedule run with the shared timer
// (dev-centr/routine-timer) or the machine's scheduler; see README.

import std.datetime : Clock, SysTime;
import std.file : exists, remove, timeLastModified, write;
import std.format : format;
import std.stdio : stderr, writeln;
import std.string : join;

import agentbus.cli : Args, catalogVersion, printResult, requestFrom, resolveDoor;
import agentbus.doors : Door;
import agentbus.execute : DoorRequest, DoorResult, Outcome, fillArgv, runAcp, runCli;
import agentbus.quotaresume;

int quotaResume(Args args)
{
    auto registry = args.registry.length ? args.registry : defaultRegistryPath();
    auto statePath = args.statePath.length ? args.statePath : statePathFor(registry);
    writeln("registry=" ~ registry);
    writeln("state=" ~ statePath);
    ResumeEntry[] entries;
    SysTime now;
    try
    {
        entries = loadRegistry(registry);
        now = args.now.length ? parseTime(args.now, "--now") : Clock.currTime;
    }
    catch (RegistryError exc)
    {
        stderr.writeln(exc.msg);
        return 1;
    }
    auto all = loadState(statePath);
    bool matched;
    foreach (entry; entries)
        if (args.entry.length == 0 || entry.id == args.entry)
            matched = true;
    if (!matched)
    {
        stderr.writeln(args.entry.length ? "No entry '" ~ args.entry ~ "'." : "The registry has no entries.");
        return args.entry.length ? 1 : 0;
    }

    if (args.subcommand == "list")
    {
        foreach (entry; entries)
        {
            if (args.entry.length && entry.id != args.entry)
                continue;
            auto state = stateFor(all, entry);
            writeln(format("entry id=%s app=%s version=%s operation=%s chat=%s enabled=%s window=%s reset=%s last=%s",
                entry.id, entry.app, entry.versionText, entry.operation, entry.chatId.length ? entry.chatId : "(new)",
                entry.enabled, entry.window.kind, stamp(resetAfter(entry.window, entry.queuedAt)),
                state is null ? "never" : state.lastResult ~ "@" ~ state.lastAttemptAt));
        }
        return 0;
    }

    ResumeEntry[] due;
    foreach (entry; entries)
    {
        if (args.entry.length && entry.id != args.entry)
            continue;
        auto decision = decide(entry, stateFor(all, entry), now);
        if (decision.due)
        {
            writeln(format("due id=%s reason=%s", entry.id, decision.reason));
            due ~= entry;
        }
        else
            writeln(format("wait id=%s reason=%s%s", entry.id, decision.reason,
                decision.hasNext ? " next=" ~ stamp(decision.nextAt) : ""));
    }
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
    foreach (entry; due)
    {
        Door door;
        string error;
        DoorResult result;
        if (!resolveDoor(args.profiles, entry.app, entry.versionText, entry.operation, door, error))
        {
            result.message = error;
        }
        else
        {
            auto request = requestFor(entry);
            // A new session opened by an earlier try is reused, so a retry does not
            // leave one empty chat per attempt.
            auto earlier = stateFor(all, entry);
            if (door.kind == "acp" && request.chatId.length == 0 && earlier !is null && earlier.sessionId.length)
                request.chatId = earlier.sessionId;
            if (args.dryRun)
            {
                writeln(format("would-run id=%s door=%s %s", entry.id, door.kind, describe(door, request)));
                continue;
            }
            writeln(format("run id=%s door=%s %s", entry.id, door.kind, describe(door, request)));
            if (door.kind == "acp")
                result = runAcp(door, request);
            else if (door.kind == "cli")
                result = runCli(door, request);
            else
                result.message = "quota-resume drives acp and cli doors only. Operation " ~ entry.operation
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
        record(state, entry, cast(string) result.outcome, result.message, result.sessionId, Clock.currTime);
        all[entry.id] = state;
        saveState(statePath, all);
        if (result.outcome == Outcome.failed || result.outcome == Outcome.auth)
            anyFailed = true;
    }
    return anyFailed ? 1 : 0;
}

DoorRequest requestFor(ResumeEntry entry)
{
    DoorRequest request;
    request.chatId = entry.chatId;
    request.text = entry.prompt;
    request.cwd = entry.cwd;
    request.permission = entry.permission;
    request.timeoutSeconds = entry.timeoutSeconds;
    request.clientVersion = catalogVersion;
    return request;
}

private string describe(Door door, DoorRequest request)
{
    if (door.kind == "acp")
        return "acp=" ~ door.launch.join(" ") ~ " " ~ door.detail ~ (request.chatId.length ? " session=" ~ request.chatId : "");
    if (door.kind == "cli")
    {
        string missing;
        return "cli=" ~ fillArgv(door.argv, request, missing).join(" ");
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
    assert(stamp(SysTime.fromISOExtString("2026-12-05T12:00:00Z")).indexOf("2026-12-05T") == 0);
}
