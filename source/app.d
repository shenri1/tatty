module app;

import cdeps;
import keyboard : encodeKey;
import pty : Pty;
import std.stdio : stderr, stdout;
import std.string : fromStringz;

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

    auto glClearColor = cast(PFNGLCLEARCOLORPROC) SDL_GL_GetProcAddress("glClearColor");
    auto glClear = cast(PFNGLCLEARPROC) SDL_GL_GetProcAddress("glClear");
    if (glClearColor is null || glClear is null)
        return fail("SDL_GL_GetProcAddress");

    Pty shell;
    if (!shell.spawn(80, 24))
    {
        stderr.writeln("could not create the pseudo-terminal");
        return 1;
    }
    scope (exit) shell.hangUp();

    // In SDL3, typed text only arrives after we ask for it.
    SDL_StartTextInput(window);

    ubyte[4096] buffer;
    bool running = true;
    while (running)
    {
        glClearColor(0.118f, 0.118f, 0.180f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        SDL_GL_SwapWindow(window);

        // Wait at most 10 ms, because the shell may have news too.
        SDL_Event event;
        if (SDL_WaitEventTimeout(&event, 10))
        {
            do
            {
                switch (event.type)
                {
                case SDL_EVENT_QUIT:
                    running = false;
                    break;

                case SDL_EVENT_KEY_DOWN:
                    shell.send(encodeKey(event.key.key, event.key.mod, false));
                    break;

                case SDL_EVENT_TEXT_INPUT:
                    // With Ctrl or Alt held, the key was already handled above.
                    if (!(SDL_GetModState() & (MOD_CTRL | SDL_KMOD_LALT)))
                        shell.send(event.text.text.fromStringz);
                    break;

                default:
                    break;
                }
            }
            while (SDL_PollEvent(&event));
        }

        // Show what the shell sent in the terminal tatty was started from.
        const n = shell.receive(buffer[]);
        if (n < 0)
            running = false;
        else if (n > 0)
        {
            stdout.rawWrite(buffer[0 .. n]);
            stdout.flush();
        }
        shell.flush();
    }
    return 0;
}
