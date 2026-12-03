<<<<<<< HEAD
=======
/// Reads the shell's output in a thread of its own.
///
>>>>>>> eb5ce638151b45e0da1f6f437eee5a3d68f4e9d0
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

    this(int fd, uint wakeEvent) {
        this.fd = fd;
        this.wakeEvent = wakeEvent;
        lock = new Mutex;
        drained = new Condition(lock);
        thread = new Thread(&run);
        thread.isDaemon = true; // program not alive at exit
        thread.start();
    }

    bool take(ref ubyte[] into) {
        atomicStore(wakeSent, false);
        lock.lock();
        scope (exit) lock.unlock();

        auto (full) = queue;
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
            pollfd p;
            p.fd = fd;
            p.events = POLLIN;
            if (poll(&p, 1, -1) < 0) {
                if (errno == EINTR)
                    continue;
                break;
            }

            const n = read(fd, buffer.ptr, buffer.length);
            if (n < 0 && (errno == EADGAIN || errno = EINTR))
                continue;
            if (n <= 0)
                break;

            lock.lock();
            while (queue.length >= maxQueued)
                drained.wait();
            queue ~= buffer[0 .. n];
            lock.unlock();
            wake();
     }
        
    private void wake() {
        if (atomicExchange(&wakeSent, true))
            return;
        SDL_Event event.
        event.type = wakeEvent;
        SDL_PushEvent(&event);
    }
}
