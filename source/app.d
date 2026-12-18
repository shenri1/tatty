/// Wires the pieces together: window, shell, parser, screen and renderer.
module app;

import cdeps;
import font : Font;
import keyboard : encodeKey;
import parser : Parser;
import pty : Pty;
import reader : ShellReader;
import renderer : Overlay, Renderer;
import screen : Screen;
import std.algorithm : min;
import std.stdio : stderr;
import std.string : fromStringz, toStringz;

enum fontSize = 16;   // in pixels, at 100% display scale
enum wheelLines = 3;  // lines scrolled per step of the mouse wheel

int fail(string where) {
    stderr.writeln(where, ": ", SDL_GetError().fromStringz);
    return 1;
}

int main() {
    SDL_SetHint("SDL_VIDEO_DRIVER", "wayland,x11");
    if (!SDL_Init(SDL_INIT_VIDEO))
        return fail("SDL_Init");
    scope (exit) SDL_Quit();

    // Our own event type: the reader thread uses it to wake us up.
    const wakeEvent = SDL_RegisterEvents(1);
    if (wakeEvent == 0)
        return fail("SDL_RegisterEvents");

    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 3);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 3);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_CORE);

    auto window = SDL_CreateWindow("tatty", 900, 560,
        WINDOW_OPENGL | WINDOW_RESIZABLE | WINDOW_HIGH_DPI);
    if (window is null)
        return fail("SDL_CreateWindow");
    scope (exit) SDL_DestroyWindow(window);

    auto context = SDL_GL_CreateContext(window);
    if (context is null)
        return fail("SDL_GL_CreateContext");
    scope (exit) SDL_GL_DestroyContext(context);
    SDL_GL_SetSwapInterval(1);          // sync with the monitor (vsync)

    Renderer renderer;
    if (!renderer.setup())
        return fail("OpenGL");

    // The font follows the display scale (125%, 150%, 200%...).
    Font font;
    scope (exit) font.unload();
    float scale = 0;
    int widthPx, heightPx;

    bool loadFont() {
        float current = SDL_GetWindowDisplayScale(window);
        if (current <= 0)
            current = 1;
        if (current == scale)
            return true;
        scale = current;
        font.unload();
        renderer.clearGlyphs();
        return font.load(cast(int)(fontSize * scale + 0.5f));
    }

    if (!loadFont()) {
        stderr.writeln("could not open a monospace font");
        return 1;
    }

    int cols, rows;
    SDL_GetWindowSizeInPixels(window, &widthPx, &heightPx);
    Renderer.grid(widthPx, heightPx, font, cols, rows);

    auto screen = Screen(cols, rows);
    screen.cellWidth = font.width;
    screen.cellHeight = font.height;
    Parser parser;
    Pty shell;
    if (!shell.spawn(cols, rows)) {
        stderr.writeln("could not create the pseudo-terminal");
        return 1;
    }
    scope (exit) shell.hangUp();

    auto reader = new ShellReader(shell.handle, wakeEvent);

    SDL_StartTextInput(window);

    ubyte[] incoming;         // bytes received but not parsed yet
    size_t parsed;            // how many of them were already parsed
    bool running = true;
    bool redraw = true;
    bool visible = true;      // false while the window is hidden or minimized
    bool focused = true;
    ulong lastDraw = 0;       // in milliseconds
    Overlay overlay;          // scroll position and what is drawn on top
    ulong seenPushed = 0;     // history lines already accounted for
    float wheel = 0;          // wheel movement not yet turned into lines
    ulong syncSince = 0;      // when the program started a synchronized update

    void scrollBy(int lines) {
        int target = overlay.scroll + lines;
        const max = cast(int) screen.historySize;
        if (target > max) target = max;
        if (target < 0) target = 0;
        if (target != overlay.scroll) {
            overlay.scroll = target;
            overlay.version_++;
            redraw = true;
        }
    }

    while (running) {
        if (parsed == incoming.length) {
            incoming.length = 0;
            parsed = 0;
            if (reader.take(incoming))
                break;                     // the shell has exited
        }

        const behind = parsed < incoming.length;
        SDL_Event event;
        bool got;
        if (behind)
            got = SDL_WaitEventTimeout(&event, 0);
        else if (shell.hasPending || (redraw && screen.syncOutput))
            got = SDL_WaitEventTimeout(&event, 10);
        else
            got = SDL_WaitEvent(&event);

        if (got) {
            do {
                if (event.type == wakeEvent)
                    continue;          // only wakes us; data is taken below

                switch (event.type) {
                case SDL_EVENT_QUIT:
                    running = false;
                    break;

                case SDL_EVENT_KEY_DOWN: {
                    const key = event.key.key;
                    const mod = event.key.mod;
                    const shiftOnly = (mod & MOD_SHIFT) && !(mod & (MOD_CTRL | MOD_ALT));
                    if (shiftOnly && !screen.altScreen) {
                        if (key == SDLK_PAGEUP)   { scrollBy(screen.rows - 1); break; }
                        if (key == SDLK_PAGEDOWN) { scrollBy(1 - screen.rows); break; }
                        if (key == SDLK_HOME)     { scrollBy(int.max / 2); break; }
                        if (key == SDLK_END)      { scrollBy(-int.max / 2); break; }
                    }
                    const bytes = encodeKey(key, event.key.mod, screen.appCursor);
                    if (bytes.length) {
                        scrollBy(-overlay.scroll);     // typing returns to the end
                        shell.send(bytes);
                    }
                    break;
                }

                case SDL_EVENT_TEXT_INPUT:
                    if (!(SDL_GetModState() & (MOD_CTRL | SDL_KMOD_LALT))) {
                        scrollBy(-overlay.scroll);
                        shell.send(event.text.text.fromStringz);
                    }
                    break;

                case SDL_EVENT_MOUSE_WHEEL: {
                    // Touchpads send small fractions: add them up.
                    wheel += event.wheel.y * wheelLines;
                    const lines = cast(int) wheel;
                    wheel -= lines;
                    if (lines == 0)
                        break;
                    if (screen.altScreen) {
                        // less, man, vim: the wheel becomes arrow keys.
                        if (screen.alternateScroll)
                            foreach (i; 0 .. lines > 0 ? lines : -lines)
                                shell.send(encodeKey(lines > 0 ? SDLK_UP : SDLK_DOWN,
                                                     0, screen.appCursor));
                    }
                    else
                        scrollBy(lines);
                    break;
                }

                case SDL_EVENT_WINDOW_EXPOSED:
                    visible = true;
                    redraw = true;
                    break;

                case SDL_EVENT_WINDOW_FOCUS_GAINED:
                case SDL_EVENT_WINDOW_FOCUS_LOST:
                    focused = event.type == SDL_EVENT_WINDOW_FOCUS_GAINED;
                    if (screen.focusReporting)     // vim, tmux... asked for it
                        shell.send(focused ? "\x1b[I" : "\x1b[O");
                    redraw = true;
                    break;

                // Drawing a hidden window can block on Wayland: skip it.
                case SDL_EVENT_WINDOW_OCCLUDED:
                case SDL_EVENT_WINDOW_HIDDEN:
                case SDL_EVENT_WINDOW_MINIMIZED:
                    visible = false;
                    break;

                case SDL_EVENT_WINDOW_SHOWN:
                case SDL_EVENT_WINDOW_RESTORED:
                    visible = true;
                    redraw = true;
                    break;

                case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
                case SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED:
                    if (!loadFont())
                        return fail("font");
                    screen.cellWidth = font.width;
                    screen.cellHeight = font.height;
                    SDL_GetWindowSizeInPixels(window, &widthPx, &heightPx);
                    Renderer.grid(widthPx, heightPx, font, cols, rows);
                    if (cols != screen.cols || rows != screen.rows) {
                        screen.resize(cols, rows);
                        shell.resize(cols, rows, widthPx, heightPx);
                    }
                    visible = true;
                    redraw = true;
                    break;

                default:
                    break;
                }
            }
            while (SDL_PollEvent(&event));
        }

        const deadline = SDL_GetTicks() + 8;
        while (parsed < incoming.length) {
            const end = min(parsed + 16 * 1024, incoming.length);
            foreach (b; incoming[parsed .. end])
                screen.apply(parser.feed(b));
            parsed = end;
            redraw = true;
            if (SDL_GetTicks() >= deadline)
                break;
        }

        if (screen.pushedLines != seenPushed) {
            if (overlay.scroll > 0)
                scrollBy(cast(int)(screen.pushedLines - seenPushed));
            seenPushed = screen.pushedLines;
        }
        if (overlay.scroll > screen.historySize)
            scrollBy(0);

        if (screen.response.length > 0) {
            shell.send(screen.response);
            screen.response = null;
        }
        shell.flush();
        if (screen.titleChanged) {
            SDL_SetWindowTitle(window, screen.title.toStringz);
            screen.titleChanged = false;
        }
        if (screen.bell) {
            if (!focused)                      // ask the desktop for attention
                SDL_FlashWindow(window, SDL_FLASH_BRIEFLY);
            screen.bell = false;
        }

        const now = SDL_GetTicks();
        const stillBehind = parsed < incoming.length;
        if (!screen.syncOutput)
            syncSince = 0;
        else if (syncSince == 0)
            syncSince = now;
        const holding = screen.syncOutput && now - syncSince < 150;
        if (redraw && visible && running && !holding && (!stillBehind || now - lastDraw >= 16)) {
            renderer.draw(screen, font, widthPx, heightPx, focused, overlay);
            SDL_GL_SwapWindow(window);
            redraw = false;
            lastDraw = now;
        }
    }
    return 0;
}
