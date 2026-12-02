module pty;

import cdeps;
import core.stdc.errno : errno, EAGAIN, EINTR;

struct Pty
{
    private int fd = -1;
    private int pid = -1;
    private const(ubyte)[] pending;   // bytes that did not fit in a write yet

    /// Creates the terminal pair and runs the user's shell in the child.
    bool spawn(int cols, int rows)
    {
        // Set before the fork: the child inherits these variables.
        setenv("TERM", "xterm-256color", 1);
        setenv("COLORTERM", "truecolor", 1);

        const(char)* shell = getenv("SHELL");
        if (shell is null)
            shell = "/bin/sh";

        winsize size;
        size.ws_col = cast(ushort) cols;
        size.ws_row = cast(ushort) rows;

        pid = forkpty(&fd, null, null, &size);
        if (pid < 0)
            return false;

        if (pid == 0)   // we are in the child process
        {
            tatty_reset_signals();
            execlp(shell, shell, cast(char*) null);
            _exit(127); // only reached if exec fails
        }

        // In the parent: reads and writes must never block the window.
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        return true;
    }

    /// > 0: bytes read; 0: nothing right now; < 0: the shell has exited.
    long receive(ubyte[] buffer)
    {
        const n = read(fd, buffer.ptr, buffer.length);
        if (n > 0)
            return n;
        if (n < 0 && (errno == EAGAIN || errno == EINTR))
            return 0;
        return -1;
    }

    /// Waits up to `ms` milliseconds for data. True if there is something to read.
    bool waitInput(int ms)
    {
        pollfd p;
        p.fd = fd;
        p.events = POLLIN;
        return poll(&p, 1, ms) > 0;
    }

    /// Queues the bytes and tries to send them.
    void send(const(char)[] data)
    {
        pending ~= cast(const(ubyte)[]) data;
        flush();
    }

    /// Sends what it can; the rest waits for the next loop iteration.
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
    void resize(int cols, int rows)
    {
        winsize size;
        size.ws_col = cast(ushort) cols;
        size.ws_row = cast(ushort) rows;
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
