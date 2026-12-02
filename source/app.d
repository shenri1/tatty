module app;

import cdeps;
import std.stdio : stderr, writeln;
import std.string : fromStringz;

int fail(string where){
    stderr.writeln(where, ": ", SDL_GetError().fromStringz);
    return 1;
}

int main(){
    // Preference is Wayland, fallback is X11
    SDL_SetHint("SDL_VIDEO_DRIVER", "wayland, x11");

    // Starts SDL
    if (!SDL_Init(SDL_INIT_VIDEO))
        return fail("SDL_Init");
    scope (exit) SDL_Quit();

    // Asks opengl core
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 3);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 3);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_CORE);

    // create window
    auto window = SDL_CreateWindow("tatty", 900, 560,
        WINDOW_OPENGL | WINDOW_RESIZABLE | WINDOW_HIGH_DPI);
    if (window is null)
        return fail("SDL_CreateWindow");
    scope (exit) SDL_DestroyWindow(window);

    // create opengl context
    auto context = SDL_GL_CreateContext(window);
    if (context is null)
        return fail("SDL_GL_CreateContext");
    scope (exit) SDL_GL_DestroyContext(context);

    // opengl functions up at runtime
    auto glViewport = cast(PFNGLVIEWPORTPROC) SDL_GL_GetProcAddress("glViewport");
    auto glClearColor = cast(PFNGLCLEARCOLORPROC) SDL_GL_GetProcAddress("glClearColor");
    auto glClear = cast(PFNGLCLEARPROC) SDL_GL_GetProcAddress("glClear");
    if (glViewport is null || glClearColor is null || glClear is null)
        return fail("SDL_GL_GetProcAddress");

    writeln("video backend: ", SDL_GetCurrentVideoDriver().fromStringz);

    // wait event, handle it, repeat.
    bool runnin = true;
    while(runnin){
        int width, height;
        SDL_GetWindowSizeInPixels(window, &width, &height);
        glViewport(0, 0, width, height);
        glClearColor(0.118f, 0.118f, 0.180f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        SDL_GL_SwapWindow(window);

        // Sleept until wake up DUH (no cpu used)
        SDL_Event event;

        if (!SDL_WaitEvent(&event))
            return fail("SDL_WaitEvent");
        do {
            if (event.type == SDL_EVENT_QUIT)
                runnin = false;
        } while (SDL_PollEvent(&event)); // drain queue before redrawing
    } 

    return 0;
}
