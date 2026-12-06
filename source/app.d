module app;

import std.file : exists, getcwd;
import std.path : buildPath;
import std.stdio : stderr;

import agentbus.cli : run;

int main(string[] argv)
{
    auto profiles = buildPath(getcwd(), "profiles");
    import std.algorithm : canFind;

    if (!exists(profiles) && !argv.canFind("--profiles"))
    {
        stderr.writeln("No profiles directory in the working directory. Pass --profiles.");
    }
    return run(argv, profiles);
}
