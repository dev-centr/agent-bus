module app;

import std.algorithm : canFind;
import std.file : exists, getcwd, thisExePath;
import std.path : buildPath, dirName;
import std.stdio : stderr;

import agentbus.cli : run;

int main(string[] argv)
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
