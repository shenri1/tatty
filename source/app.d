/// Wires the pieces together: window, shell, parser, screen and renderer.
module app;

import cdeps;
import font : Font;
import keyboard : encodeKey;
import parser : Parser;
import pty : Pty;
import renderer : Renderer;
import screen : Screen;
import std.stdio : stderr;
import std.string : fromStringz;

enum fontSize = 16;   // in pixels, at 100% display scale

int fail(string where)
{
    stderr.writeln(where, ": ", SDL_GetError().fromStringz);
    return 1;
}

int main()
{
    SDL_SetHint("SDL_VIDEO_DRIVER", "wayland,x11");
    if (!SDL_Init(SDL_INIT_VIDEO))
        return fail("SDL_Init");
    scope (exit) SDL_Quit();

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

    bool loadFont()
    {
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

    if (!loadFont())
    {
        stderr.writeln("could not open a monospace font");
        return 1;
    }

    int cols, rows;
    SDL_GetWindowSizeInPixels(window, &widthPx, &heightPx);
    Renderer.grid(widthPx, heightPx, font, cols, rows);

    auto screen = Screen(cols, rows);
    Parser parser;
    Pty shell;
    if (!shell.spawn(cols, rows))
    {
        stderr.writeln("could not create the pseudo-terminal");
        return 1;
    }
    scope (exit) shell.hangUp();

    SDL_StartTextInput(window);

    ubyte[4096] buffer;
    bool running = true;
    bool redraw = true;
    bool busy = false;        // the shell is still sending data
    ulong lastDraw = 0;       // in milliseconds

    while (running)
    {
        // 1. Window and keyboard events.
        SDL_Event event;
        if (SDL_WaitEventTimeout(&event, busy ? 0 : 10))
        {
            do
            {
                switch (event.type)
                {
                case SDL_EVENT_QUIT:
                    running = false;
                    break;

                case SDL_EVENT_KEY_DOWN:
                    shell.send(encodeKey(event.key.key, event.key.mod,
                                         screen.appCursor));
                    break;

                case SDL_EVENT_TEXT_INPUT:
                    if (!(SDL_GetModState() & (MOD_CTRL | SDL_KMOD_LALT)))
                        shell.send(event.text.text.fromStringz);
                    break;

                case SDL_EVENT_WINDOW_EXPOSED:
                    redraw = true;
                    break;

                case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
                case SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED:
                    if (!loadFont())
                        return fail("font");
                    SDL_GetWindowSizeInPixels(window, &widthPx, &heightPx);
                    Renderer.grid(widthPx, heightPx, font, cols, rows);
                    if (cols != screen.cols || rows != screen.rows)
                    {
                        screen.resize(cols, rows);
                        shell.resize(cols, rows);
                    }
                    redraw = true;
                    break;

                default:
                    break;
                }
            }
            while (SDL_PollEvent(&event));
        }

        // 2. Shell output: bytes → parser → screen.
        //    Read for at most 10 ms so the window keeps responding
        //    even when the output never stops.
        const deadline = SDL_GetTicks() + 10;
        busy = false;
        while (running)
        {
            const n = shell.receive(buffer[]);
            if (n < 0)
                running = false;
            else if (n == 0)
            {
                if (!shell.waitInput(1))
                    break;                   // the shell is quiet
            }
            else
            {
                foreach (b; buffer[0 .. n])
                    screen.apply(parser.feed(b));
                redraw = true;
            }

            if (SDL_GetTicks() >= deadline)
            {
                busy = true;
                break;
            }
        }

        // 3. Answers to questions asked by programs.
        if (screen.response.length > 0)
        {
            shell.send(screen.response);
            screen.response = null;
        }
        shell.flush();

        // 4. Draw only when something changed and, during a flood of
        //    output, at most every 16 ms (about 60 frames per second).
        const now = SDL_GetTicks();
        if (redraw && running && (!busy || now - lastDraw >= 16))
        {
            renderer.draw(screen, font, widthPx, heightPx);
            SDL_GL_SwapWindow(window);
            redraw = false;
            lastDraw = now;
        }
    }
    return 0;
}
