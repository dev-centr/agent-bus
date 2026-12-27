module agentbus.deps;

// Environment-aware advisor and optional auto-installer for external community
// helper dependencies (currently `grok-bot-cli` / `gbot`).
//
// `agent-bus` does NOT require `grok-bot-cli` (it has native `ipc` and
// `gateway` doors), so `grok-bot-cli` stays strictly optional. When a user
// wants it as a CLI fallback, this module detects their OS, Node.js version,
// package managers, and any bundled offline tarball, then prints the exact
// install command (or the upstream repo URL when the environment cannot be
// identified) and can optionally execute the install.

import std.algorithm : canFind;
import std.array : join;
import std.conv : to;
import std.file : exists, getcwd, isFile, thisExePath;
import std.json : JSONOptions, JSONValue;
import std.path : buildPath, dirName;
import std.process : Config, environment, execute;
import std.string : indexOf, split, strip, toLower;

struct OptionalDep
{
    string id;
    string binary;
    string npmPackage;
    string pinnedVersion;
    string tarballUrl;
    string tarballSha512;
    string repoUrl;
    string minNodeVersion;
    string bundleFilename;
    string description;
}

immutable OptionalDep grokBotCliDep = OptionalDep(
    "grok-bot-cli",
    "gbot",
    "grok-bot-cli",
    "0.12.5",
    "https://registry.npmjs.org/grok-bot-cli/-/grok-bot-cli-0.12.5.tgz",
    "sha512-NkEvKmbCaPf3T4zvRVyqcS1ONgwcLSskec0zhn7thzOuoHhASgg/gIn/vMAF6P+WQ8P4RjSXzrXVCcgSxlcysg==",
    "https://github.com/ScriptedAlchemy/grok-bot-cli",
    "22.19.0",
    "grok-bot-cli.tgz",
    "Optional community CLI fallback (`gbot`) for Grok Bot."
);

immutable OptionalDep[] optionalDepsCatalog = [grokBotCliDep];

bool lookupOptionalDep(string id, out OptionalDep dep)
{
    auto norm = id.strip.toLower;
    if (!norm.length)
        norm = "grok-bot-cli";
    foreach (item; optionalDepsCatalog)
    {
        if (item.id == norm)
        {
            dep = item;
            return true;
        }
    }
    return false;
}

string[] knownOptionalDepIds()
{
    string[] ids;
    foreach (item; optionalDepsCatalog)
        ids ~= item.id;
    return ids;
}

struct DepEnvironment
{
    string os; // "windows" | "macos" | "linux" | "freebsd" | "unknown"
    bool hasNode;
    string nodeVersion;
    bool nodeMeetsMin;
    string[] nodeManagers; // ordered subset of ["pnpm", "npm", "bun", "yarn"]
    string[] sysManagers;  // subset of ["winget", "scoop", "choco", "brew", "apt-get", "dnf", "pacman", "zypper", "apk", "pkg"]
    bool gbotInstalled;
    string gbotVersion;
    string offlineBundlePath;
}

struct InstallAdvice
{
    string depId;
    string status; // "installed" | "offline-bundle-ready" | "command-ready" | "needs-node" | "unknown-environment"
    string envSummary;
    string packageManager;
    string prereqCommand;
    string[] installArgv;
    string installCommand;
    string repoUrl;
    string offlineBundlePath;
    string note;
}

/// Compare two dotted SemVer triples (leading `'v'` allowed).
bool semverAtLeast(string versionStr, string minStr) @safe pure
{
    int[3] parseTriple(string raw) @safe pure
    {
        int[3] parts = [0, 0, 0];
        auto s = raw.strip;
        if (s.length && (s[0] == 'v' || s[0] == 'V'))
            s = s[1 .. $];
        auto dash = s.indexOf('-');
        if (dash >= 0)
            s = s[0 .. dash];
        auto plus = s.indexOf('+');
        if (plus >= 0)
            s = s[0 .. plus];
        auto segs = s.split(".");
        if (segs.length == 0 || segs[0].length == 0)
            return [-1, 0, 0];
        foreach (i; 0 .. 3)
        {
            if (i >= segs.length)
                break;
            int val = 0;
            bool anyDigit = false;
            foreach (ch; segs[i])
            {
                if (ch < '0' || ch > '9')
                    break;
                anyDigit = true;
                val = val * 10 + (ch - '0');
            }
            if (!anyDigit && i == 0)
                return [-1, 0, 0];
            parts[i] = val;
        }
        return parts;
    }

    auto cur = parseTriple(versionStr);
    auto req = parseTriple(minStr);
    if (cur[0] < 0 || req[0] < 0)
        return false;
    if (cur[0] != req[0])
        return cur[0] > req[0];
    if (cur[1] != req[1])
        return cur[1] > req[1];
    return cur[2] >= req[2];
}

private string resolveExecutable(string cmd)
{
    version (Windows)
    {
        import std.path : isAbsolute;
        if (isAbsolute(cmd) && exists(cmd))
            return cmd;
        auto pathEnv = environment.get("PATH", environment.get("Path", ""));
        foreach (dir; pathEnv.split(";"))
        {
            auto d = dir.strip;
            if (!d.length)
                continue;
            foreach (ext; [".exe", ".cmd", ".bat"])
            {
                auto cand = buildPath(d, cmd ~ ext);
                if (exists(cand) && isFile(cand))
                    return cand;
            }
        }
        return "";
    }
    else
    {
        return cmd;
    }
}

private string[] wrapArgvForExec(string[] argv)
{
    if (argv.length == 0)
        return argv;
    version (Windows)
    {
        auto resolved = resolveExecutable(argv[0]);
        if (!resolved.length)
            return argv;
        auto low = resolved.toLower;
        if (low.length >= 4 && (low[$ - 4 .. $] == ".cmd" || low[$ - 4 .. $] == ".bat"))
        {
            string[] wrapped = ["cmd.exe", "/d", "/s", "/c", resolved];
            if (argv.length > 1)
                wrapped ~= argv[1 .. $];
            return wrapped;
        }
        string[] direct = [resolved];
        if (argv.length > 1)
            direct ~= argv[1 .. $];
        return direct;
    }
    else
    {
        return argv;
    }
}

private string probeCmdVersion(string cmd, string flag = "--version")
{
    try
    {
        version (Windows)
        {
            if (!resolveExecutable(cmd).length)
                return "";
        }
        auto r = execute(wrapArgvForExec([cmd, flag]), null, Config.suppressConsole);
        if (r.status == 0)
        {
            auto outStr = r.output.strip;
            auto nl = outStr.indexOf('\n');
            if (nl >= 0)
                outStr = outStr[0 .. nl].strip;
            return outStr;
        }
    }
    catch (Exception)
    {
    }
    return "";
}

private bool probeCmdExists(string cmd)
{
    return probeCmdVersion(cmd, "--version").length > 0;
}

string findOfflineBundle(OptionalDep dep, string explicitPath = "")
{
    string[] candidates;
    if (explicitPath.length)
        candidates ~= explicitPath;
    auto envDir = environment.get("AGENT_BUS_OFFLINE_DIR", "").strip;
    if (envDir.length)
        candidates ~= buildPath(envDir, dep.bundleFilename);
    try
    {
        auto exeDir = dirName(thisExePath());
        candidates ~= buildPath(exeDir, "vendor", dep.bundleFilename);
        candidates ~= buildPath(exeDir, "offline", dep.bundleFilename);
    }
    catch (Exception)
    {
    }
    try
    {
        candidates ~= buildPath(getcwd(), "vendor", dep.bundleFilename);
    }
    catch (Exception)
    {
    }
    foreach (c; candidates)
    {
        if (c.length && exists(c) && isFile(c))
            return c;
    }
    return "";
}

DepEnvironment detectDepEnvironment(OptionalDep dep, string explicitBundlePath = "")
{
    DepEnvironment env;
    version (Windows)
        env.os = "windows";
    else version (OSX)
        env.os = "macos";
    else version (linux)
        env.os = "linux";
    else version (FreeBSD)
        env.os = "freebsd";
    else
        env.os = "unknown";

    auto nv = probeCmdVersion("node", "--version");
    if (nv.length)
    {
        env.hasNode = true;
        env.nodeVersion = nv;
        env.nodeMeetsMin = semverAtLeast(nv, dep.minNodeVersion);
    }

    foreach (mgr; ["pnpm", "npm", "bun"])
        if (probeCmdExists(mgr))
            env.nodeManagers ~= mgr;
    auto yarnVer = probeCmdVersion("yarn", "--version");
    if (yarnVer.length && yarnVer.length >= 2 && yarnVer[0 .. 2] == "1.")
        env.nodeManagers ~= "yarn";

    version (Windows)
    {
        foreach (mgr; ["winget", "scoop", "choco"])
            if (probeCmdExists(mgr))
                env.sysManagers ~= mgr;
    }
    else version (OSX)
    {
        foreach (mgr; ["brew"])
            if (probeCmdExists(mgr))
                env.sysManagers ~= mgr;
    }
    else version (linux)
    {
        foreach (mgr; ["apt-get", "dnf", "pacman", "zypper", "apk", "brew"])
            if (probeCmdExists(mgr))
                env.sysManagers ~= mgr;
    }
    else version (FreeBSD)
    {
        foreach (mgr; ["pkg"])
            if (probeCmdExists(mgr))
                env.sysManagers ~= mgr;
    }

    auto gv = probeCmdVersion(dep.binary, "--version");
    if (gv.length)
    {
        env.gbotInstalled = true;
        env.gbotVersion = gv;
    }

    env.offlineBundlePath = findOfflineBundle(dep, explicitBundlePath);
    return env;
}

private string formatArgv(string[] argv)
{
    string[] parts;
    foreach (a; argv)
    {
        if (a.indexOf(' ') >= 0 || a.indexOf('\t') >= 0)
            parts ~= `"` ~ a ~ `"`;
        else
            parts ~= a;
    }
    return parts.join(" ");
}

private string nodePrereqForSysMgr(string sysMgr, out string joiner)
{
    switch (sysMgr)
    {
    case "winget":
        joiner = "; ";
        return "winget install OpenJS.NodeJS.LTS";
    case "scoop":
        joiner = "; ";
        return "scoop install nodejs-lts";
    case "choco":
        joiner = "; ";
        return "choco install nodejs-lts";
    case "brew":
        joiner = " && ";
        return "brew install node";
    case "apt-get":
        joiner = " && ";
        return "sudo apt-get install -y nodejs npm";
    case "dnf":
        joiner = " && ";
        return "sudo dnf install -y nodejs npm";
    case "pacman":
        joiner = " && ";
        return "sudo pacman -S nodejs npm";
    case "zypper":
        joiner = " && ";
        return "sudo zypper install nodejs22 npm22";
    case "apk":
        joiner = " && ";
        return "sudo apk add nodejs npm";
    case "pkg":
        joiner = " && ";
        return "sudo pkg install node22 npm";
    default:
        joiner = " && ";
        return "";
    }
}

InstallAdvice adviseInstall(OptionalDep dep, DepEnvironment env, bool offlineOnly = false)
{
    InstallAdvice adv;
    adv.depId = dep.id;
    adv.repoUrl = dep.repoUrl;
    adv.offlineBundlePath = env.offlineBundlePath;

    string[] summaryParts;
    summaryParts ~= env.os.length ? env.os : "unknown";
    if (env.hasNode)
        summaryParts ~= "node " ~ env.nodeVersion ~ (env.nodeMeetsMin ? "" : " (< " ~ dep.minNodeVersion ~ ")");
    else
        summaryParts ~= "node missing";
    if (env.nodeManagers.length)
        summaryParts ~= "node-mgrs=" ~ env.nodeManagers.join(",");
    if (env.sysManagers.length)
        summaryParts ~= "sys-mgrs=" ~ env.sysManagers.join(",");
    if (env.offlineBundlePath.length)
        summaryParts ~= "offline-bundle=present";
    adv.envSummary = summaryParts.join("; ");

    if (env.offlineBundlePath.length && env.nodeMeetsMin
        && (env.nodeManagers.canFind("npm") || env.nodeManagers.canFind("pnpm")))
    {
        if (env.nodeManagers.canFind("npm"))
        {
            adv.packageManager = "npm";
            adv.installArgv = ["npm", "install", "-g", "--offline", env.offlineBundlePath];
        }
        else
        {
            adv.packageManager = "pnpm";
            adv.installArgv = ["pnpm", "add", "-g", "--offline", env.offlineBundlePath];
        }
        adv.installCommand = formatArgv(adv.installArgv);
        adv.status = env.gbotInstalled ? "installed" : "offline-bundle-ready";
        adv.note = "Installs from local offline tarball with zero network access.";
        return adv;
    }

    if (offlineOnly)
    {
        if (env.gbotInstalled)
        {
            adv.status = "installed";
            adv.note = dep.binary ~ " is already installed (" ~ env.gbotVersion ~ ").";
            return adv;
        }
        if (!env.offlineBundlePath.length)
        {
            adv.status = "unknown-environment";
            adv.note = "No offline bundle found; pass --offline-bundle <path> or install manually from " ~ dep.repoUrl;
            return adv;
        }
        if (!env.nodeMeetsMin)
        {
            adv.status = "needs-node";
            if (env.sysManagers.length)
            {
                string joiner;
                adv.prereqCommand = nodePrereqForSysMgr(env.sysManagers[0], joiner);
                adv.packageManager = env.sysManagers[0];
                if (adv.prereqCommand.length)
                    adv.installCommand = adv.prereqCommand ~ joiner
                        ~ formatArgv(["npm", "install", "-g", "--offline", env.offlineBundlePath]);
            }
            adv.note = dep.id ~ " requires Node.js >= " ~ dep.minNodeVersion ~ ". See " ~ dep.repoUrl;
            return adv;
        }
        adv.status = "unknown-environment";
        adv.note = "No offline-capable Node package manager (npm/pnpm) found; install manually from " ~ dep.repoUrl;
        return adv;
    }

    if (env.nodeMeetsMin && env.nodeManagers.length > 0)
    {
        auto mgr = env.nodeManagers[0];
        adv.packageManager = mgr;
        switch (mgr)
        {
        case "pnpm":
            adv.installArgv = ["pnpm", "add", "-g", dep.npmPackage];
            break;
        case "npm":
            adv.installArgv = ["npm", "install", "-g", dep.npmPackage];
            break;
        case "bun":
            adv.installArgv = ["bun", "add", "-g", dep.npmPackage];
            break;
        case "yarn":
            adv.installArgv = ["yarn", "global", "add", dep.npmPackage];
            break;
        default:
            break;
        }
        adv.installCommand = formatArgv(adv.installArgv);
        adv.status = env.gbotInstalled ? "installed" : "command-ready";
        adv.note = env.gbotInstalled
            ? dep.binary ~ " is already installed (" ~ env.gbotVersion ~ ")."
            : "Ready to install optional " ~ dep.id ~ " fallback CLI.";
        return adv;
    }

    if (!env.nodeMeetsMin && env.sysManagers.length > 0)
    {
        string joiner;
        adv.packageManager = env.sysManagers[0];
        adv.prereqCommand = nodePrereqForSysMgr(env.sysManagers[0], joiner);
        if (adv.prereqCommand.length)
        {
            adv.installCommand = adv.prereqCommand ~ joiner ~ "npm install -g " ~ dep.npmPackage;
            adv.status = env.gbotInstalled ? "installed" : "needs-node";
            adv.note = dep.id ~ " requires Node.js >= " ~ dep.minNodeVersion ~ " (install Node first, then " ~ dep.npmPackage ~ ").";
            return adv;
        }
    }

    adv.status = env.gbotInstalled ? "installed" : "unknown-environment";
    adv.installCommand = "";
    adv.note = env.gbotInstalled
        ? dep.binary ~ " is already installed (" ~ env.gbotVersion ~ ")."
        : "Environment could not be identified automatically; install manually from " ~ dep.repoUrl;
    return adv;
}

/// Returns the install command when known, or the upstream repo URL otherwise.
string conciseInstallHint(OptionalDep dep, DepEnvironment env, bool offlineOnly = false)
{
    auto adv = adviseInstall(dep, env, offlineOnly);
    return adv.installCommand.length ? adv.installCommand : adv.repoUrl;
}

JSONValue adviceToJson(InstallAdvice adv, DepEnvironment env)
{
    JSONValue j;
    j["dep"] = adv.depId;
    j["status"] = adv.status;
    j["envSummary"] = adv.envSummary;
    j["os"] = env.os;
    j["hasNode"] = env.hasNode;
    j["nodeVersion"] = env.nodeVersion;
    j["nodeMeetsMin"] = env.nodeMeetsMin;
    j["gbotInstalled"] = env.gbotInstalled;
    j["gbotVersion"] = env.gbotVersion;
    j["packageManager"] = adv.packageManager;
    j["prereqCommand"] = adv.prereqCommand;
    j["installCommand"] = adv.installCommand;
    j["hint"] = adv.installCommand.length ? adv.installCommand : adv.repoUrl;
    j["repoUrl"] = adv.repoUrl;
    j["offlineBundlePath"] = adv.offlineBundlePath;
    j["note"] = adv.note;
    JSONValue argvArr = JSONValue(string[].init);
    foreach (a; adv.installArgv)
        argvArr.array ~= JSONValue(a);
    j["installArgv"] = argvArr;
    return j;
}

int runDepInstall(OptionalDep dep, DepEnvironment env, bool offlineOnly, bool dryRun,
    bool force, out string outputText, out string errorText)
{
    auto adv = adviseInstall(dep, env, offlineOnly);
    if (env.gbotInstalled && !force)
    {
        outputText = dep.binary ~ " is already installed (" ~ env.gbotVersion ~ "). Pass --force to reinstall.";
        return 0;
    }
    if (adv.installArgv.length == 0)
    {
        errorText = (adv.note.length ? adv.note ~ "\n" : "")
            ~ (adv.installCommand.length ? "Install command: " ~ adv.installCommand : "Repository: " ~ adv.repoUrl);
        return 1;
    }
    if (dryRun)
    {
        outputText = "would-run=" ~ adv.installCommand;
        return 0;
    }
    try
    {
        auto r = execute(wrapArgvForExec(adv.installArgv), null, Config.suppressConsole);
        outputText = r.output.strip;
        if (r.status != 0)
        {
            errorText = "Install failed (exit " ~ to!string(r.status) ~ ") running: " ~ adv.installCommand
                ~ "\nSee " ~ adv.repoUrl;
            return r.status;
        }
        auto verify = probeCmdVersion(dep.binary, "--version");
        if (verify.length)
            outputText = (outputText.length ? outputText ~ "\n" : "")
                ~ "verified=" ~ dep.binary ~ " " ~ verify;
        return 0;
    }
    catch (Exception exc)
    {
        errorText = "Could not execute installer command (" ~ adv.installCommand ~ "): " ~ exc.msg
            ~ "\nSee " ~ adv.repoUrl;
        return 1;
    }
}

unittest
{
    assert(semverAtLeast("v24.14.0", "22.19.0"));
    assert(semverAtLeast("v22.19.0", "22.19.0"));
    assert(semverAtLeast("22.19.1-rc1", "22.19.0"));
    assert(!semverAtLeast("v22.18.9", "22.19.0"));
    assert(!semverAtLeast("v20.11.0", "22.19.0"));
    assert(!semverAtLeast("invalid", "22.19.0"));

    OptionalDep dep;
    assert(lookupOptionalDep("grok-bot-cli", dep));
    assert(dep.binary == "gbot");
    assert(dep.repoUrl == "https://github.com/ScriptedAlchemy/grok-bot-cli");

    // Windows + Node 24 + pnpm -> pnpm add -g grok-bot-cli
    DepEnvironment winPnpm;
    winPnpm.os = "windows";
    winPnpm.hasNode = true;
    winPnpm.nodeVersion = "v24.14.0";
    winPnpm.nodeMeetsMin = true;
    winPnpm.nodeManagers = ["pnpm", "npm"];
    auto advWin = adviseInstall(dep, winPnpm);
    assert(advWin.status == "command-ready");
    assert(advWin.installCommand == "pnpm add -g grok-bot-cli");

    // Windows + Node 24 + npm + offline bundle -> npm install -g --offline <tgz>
    DepEnvironment offlineEnv = winPnpm;
    offlineEnv.offlineBundlePath = `C:\pkg\vendor\grok-bot-cli.tgz`;
    auto advOff = adviseInstall(dep, offlineEnv, true);
    assert(advOff.status == "offline-bundle-ready");
    assert(advOff.installCommand == `npm install -g --offline C:\pkg\vendor\grok-bot-cli.tgz`);

    // macOS + no Node + brew -> needs-node with brew install node && npm install -g grok-bot-cli
    DepEnvironment macNoNode;
    macNoNode.os = "macos";
    macNoNode.sysManagers = ["brew"];
    auto advMac = adviseInstall(dep, macNoNode);
    assert(advMac.status == "needs-node");
    assert(advMac.installCommand == "brew install node && npm install -g grok-bot-cli");

    // Linux + no Node + apt-get
    DepEnvironment linNoNode;
    linNoNode.os = "linux";
    linNoNode.sysManagers = ["apt-get"];
    auto advLin = adviseInstall(dep, linNoNode);
    assert(advLin.status == "needs-node");
    assert(advLin.installCommand == "sudo apt-get install -y nodejs npm && npm install -g grok-bot-cli");

    // Unidentified environment -> returns repo link cleanly
    DepEnvironment unknownEnv;
    unknownEnv.os = "unknown";
    auto advUnk = adviseInstall(dep, unknownEnv);
    assert(advUnk.status == "unknown-environment");
    assert(advUnk.installCommand.length == 0);
    assert(conciseInstallHint(dep, unknownEnv) == "https://github.com/ScriptedAlchemy/grok-bot-cli");
}
