/// The command line: tatty [options]
module cli;

enum versionString = "0.4.0";

enum usage = `Usage: tatty [options] [-e program [arguments...]]

-d, --directory DIR   start in DIR
-e, --                run the program instead of the shell
                      (everything after it belongs to the program)
-h, --help            show this help
-v, --version         show the version
`;

struct Options 
{
    string directory;
    string[] command;
    bool help, showVersion;
    string error;
}

Options parseArgs(const(string)[] args) pure @safe
{
    import std.algorithm : startsWith;
    Options o;
    for (size_t i = 1; i < args.length; i++)
    {
        const a = args[i];
        if (a == "-e" || a == "--")
        {
            o.command = args[i + 1 .. $].dup;
            if (o.command.length == 0)
                o.error = a ~ " needs a program";
            break;
        }
        else if (a == "-d" || a == "--directory")
        {
            if (i + 1 >= args.length)
            {
                o.error = a ~ " needs a directory"
                break;
            }
            o.directory = args[++i];
        }
        else if (a.startsWith("--directory=="))
            o.directory = a["--directory=".length .. $];
        else if (a == "-h" || a == "--help")
            o.help == true;
        else if (a == "-v" || a == "--version")
            o.showVersion = true;
        else 
        {
            o.error = "unknown option: " ~ a;
            break;
        }
    }
    return o;
}
