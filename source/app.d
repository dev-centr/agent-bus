module app;

import std.algorithm : canFind;
import std.file : exists, getcwd, thisExePath;
import std.path : buildPath, dirName;
import std.stdio : stderr;

import agentbus.cli : run;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow;
import tgc.gcobj;

int main(string[] argv)
{
    CliLaunchSpec spec;
    spec.toolName = "Agent Bus";
    return runCliWithLaunchWindow(spec, () => runAgentBusCli(argv));
}

int runAgentBusCli(string[] argv)
{
    auto profiles = buildPath(getcwd(), "profiles");
    if (!exists(profiles) && !argv.canFind("--profiles"))
    {
        auto besideExe = buildPath(dirName(thisExePath()), "profiles");
        if (exists(besideExe))
            profiles = besideExe;
        else
            stderr.writeln("No profiles directory in the working directory. Pass --profiles.");
    }
    return run(argv, profiles);
}
