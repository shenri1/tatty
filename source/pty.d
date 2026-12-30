module pty;

import cdeps;

struct Pty
{
    private int fd = -1;
    private int pid = -1;
    private const(ubyte)[] pending; // bytes that did not fit in a write yet

    /// Creates the terminal pair and runs the user's shell in the child.
    bool spawn(int cols, int rows, string directory = null, const(string)[] command = null)
    {
        import std.string : toStringz;

        // Set before the fork: the child inherits these variables.
        setenv("TERM", "xterm-256color", 1);
        setenv("COLORTERM", "truecolor", 1);
        setenv("TERM_PROGRAM", "tatty", 1);

        const(char)* shell = getenv("SHELL");
        if (shell is null)
            shell = "/bin/sh";

        const(char)* dir = directory.length ? directory.toStringz : null;
        const(char)*[] argv;

        foreach (a; command)
            argv ~= a.toStringz;
        argv ~= null;
        
        winsize size;
        size.ws_col = cast(ushort) cols;
        size.ws_row = cast(ushort) rows;

        pid = forkpty(&fd, null, null, &size);
        if (pid < 0)
            return false;

        if (pid == 0)
        { // we are in the child process
            tatty_reset_signals();
            if (dir !is null)
                chdir(dir);         // if it fails, stay where we are
            if (argv.length > 1)
                execvp(argv[0], cast(char**) argv.ptr);
            else
                execlp(shell, shell, cast(char*) null);
            _exit(127); // only reached if exec fails
        }

        // In the parent: reads and writes must never block the window.
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        return true;
    }

    string foregroundDirectory()
    {
        import core.sys.posix.unistd : readlink, tcgetpgrp;
        import std.conv : text;
        const group = tcgetpgrp(fd);
        const path = text("/proc/", group > 0 ? group : pid, "/cwd\0");
        char[4096] buf;
        const n = readlink(path.ptr, buf.ptr, buf.length);
        return n > 0 ? buf[0 .. n].idup : null;
    }

    int handle() const pure nothrow @safe @nogc
    {
        return fd;
    }

    bool hasPending() const pure nothrow @safe @nogc
    {
        return pending.length > 0;
    }

    void send(const(char)[] data)
    {

        pending ~= cast(const(ubyte)[]) data;
        flush();
    }

    void flush()
    {
        while (pending.length > 0)
        {
            const n = write(fd, pending.ptr, pending.length);
            if (n <= 0)
                break;
            pending = pending[n .. $];
        }
    }

    /// Tells the kernel the new size (the program receives SIGWINCH).
    void resize(int cols, int rows, int widthPx, int heightPx)
    {
        winsize size;
        size.ws_col = cast(ushort) cols;
        size.ws_row = cast(ushort) rows;
        size.ws_xpixel = cast(ushort) widthPx;
        size.ws_ypixel = cast(ushort) heightPx;
        ioctl(fd, TIOCSWINSZ, &size);
    }

    /// Closes the terminal; the shell receives SIGHUP.
    void hangUp()
    {
        if (fd >= 0)
            close(fd);
        fd = -1;
        if (pid > 0)
            waitpid(pid, null, WNOHANG);
        pid = -1;
    }
}
