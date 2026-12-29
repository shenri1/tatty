/// The thread sleeps inside `poll` until the shell writes something, copies
/// the bytes into a queue and wakes the main thread with an SDL event.
/// While nothing happens, neither thread uses the CPU.

module reader;

import cdeps;
import core.atomic : atomicExchange, atomicStore;
import core.stdc.errno : errno, EAGAIN, EINTR;
import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;

/// A class, not a struct: both threads must see the very same object.
final class ShellReader {
    /// Above this, the thread waits for the main thread to catch up.
    enum maxQueued = 4 * 1024 * 1024;

    private int fd;
    private uint wakeEvent;
    private Mutex lock;
    private Condition drained;
    private ubyte[] queue;
    private bool ended;
    private shared bool wakeSent;
    private Thread thread;
    private bool ended;          // the shell has exited
    private bool stopping;       // stop() was called
    private int[2] wakePipe;     // a byte written here ends the poll


    this(int fd, uint wakeEvent) {
        this.fd = fd;
        this.wakeEvent = wakeEvent;
        lock = new Mutex;
        drained = new Condition(lock);
        if (pipe(wakePipe.ptr) != 0)
            wakePipe = [-1, -1];
        thread = new Thread(&run);
        thread.start();
    }

    /// Main thread, before closing the shell and SDL: ends the thread and
    /// waits for it. A thread still running while the program exits can
    /// crash the D runtime, which is tearing its thread list down.
    void stop() {
        lock.lock();
        stopping = true;
        drained.notify();            // in case it waits for room
        lock.unlock();
        ubyte b = 1;
        write(wakePipe[1], &b, 1);   // in case it sleeps inside poll
        thread.join();
        close(wakePipe[0]);
        close(wakePipe[1]);
    }

    bool take(ref ubyte[] into) {
        atomicStore(wakeSent, false);
        lock.lock();
        scope (exit) lock.unlock();

        auto full = queue;
        queue = into;
        queue.length = 0;
        queue.assumeSafeAppend();
        into = full;
        drained.notify();

        return ended && into.length == 0;
    }

    private void run() {
        ubyte[64 * 1024] buffer;
        while (true) {
            pollfd[2] p;
            p[0].fd = fd;
            p[0].events = POLLIN;
            p[1].fd = wakePipe[0];
            p[1].events = POLLIN;
            if (poll(p.ptr, 2, -1) < 0) {
                if (errno == EINTR)
                    continue;
                break;
            }
            if (p[1].revents)
                return;
            const n = read(fd, buffer.ptr, buffer.length);
            if (n < 0 && (errno == EAGAIN || errno == EINTR))
                continue;
            if (n <= 0)
                break;

            lock.lock();
            while (queue.length >= maxQueued && !stopping)
                drained.wait();
            if (stopping) {
                lock.unlock();
                return;
            }
            queue ~= buffer[0 .. n];
            lock.unlock();
            wake();
        }

        lock.lock();
        ended = true;
        lock.unlock();
        wake();
    }

    private void wake() {
        if (atomicExchange(&wakeSent, true))
            return;
        SDL_Event event;
        event.type = wakeEvent;
        SDL_PushEvent(&event);
    }
}
