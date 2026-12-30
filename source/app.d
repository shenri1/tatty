/// Wires the pieces together: window, shell, parser, screen and renderer,
/// plus everything the mouse and the clipboard do.
module app;

import cdeps;
import cli : Options, parseArgs, usage, versionString;
import commands : Command, defaultBindings, lookup, modsOf;
import font : Font;
import hints : Hint, HintMatcher, defaultPatterns, labelHints;
import keyboard : KeyEvent, encodeKey, keysReplaceText;
import links : findUrl, isLocal, localHost;
import mouse : Button, mouseReport, reportAlt, reportCtrl, reportShift;
import notifier : Notifier;
import parser : Parser;
import pty : Pty;
import reader : ShellReader;
import renderer : Highlight, Label, Overlay, Renderer, padding, scrollbar;
import screen : MouseMode, Screen;
import search : Search;
import selection : SelectBy, Selection;
import settings : Settings;
import std.algorithm : min, startsWith;
import std.array : replace;
import std.stdio : stderr;
import std.string : fromStringz, toStringz;

int fail(string where)
{
    stderr.writeln(where, ": ", SDL_GetError().fromStringz);
    return 1;
}

int main(string[] args)
{
    import std.stdio : write, writeln;
    App app;
    app.options = parseArgs(args);
    if (app.options.error.length)
    {
        stderr.writeln("tatty: ", app.options.error);
        stderr.write(usage);
        return 2;
    }
    if (app.options.help)
    {
        write(usage);
        return 0;
    }
    if (app.options.showVersion)
    {
        writeln("tatty ", versionString);
        return 0;
    }
    return app.run();
}


/// All the state of the running terminal. A struct with methods instead
/// of one long `main`: each kind of event gets a method of its own.
struct App
{
    Options options;               // from the command line
    Settings settings; // fixed values for now; a file in stage 4
    string host; // this computer's name, for file:// links
    SDL_Window* window;
    uint wakeEvent;
    Renderer renderer;
    Font font;
    float scale = 0;
    int widthPx, heightPx;

    Screen screen;
    Parser parser;
    Pty shell;
    ShellReader reader;
    ubyte[] incoming; // bytes received but not parsed yet
    size_t parsed; // how many of them were already parsed

    Overlay overlay; // scroll position and what is drawn on top
    Selection selection;
    Search search;
    bool hovering; // a link under the mouse, with Ctrl held
    Highlight hover;
    string hoverUrl;

    bool running = true, redraw = true, visible = true, focused = true;
    ulong lastDraw, syncSince, seenPushed;
    bool wasAltScreen;
    float wheel = 0; // wheel movement not yet turned into lines
    float mouseX = 0, mouseY = 0; // last position, in window coordinates
    Button pressed = Button.none; // button held down, for mouse reports
    int lastReportCol = -1, lastReportRow = -1;
    bool draggingScrollbar;
    SDL_Cursor* textCursor, linkCursor;
    bool unicodeInput; // Ctrl+Shift+U: typing a code point
    string unicodeHex;
    string preedit; // text the input method is composing
    string pendingPaste; // waiting for the user to confirm it
    HintMatcher hintMatcher; // compiled once, at start
    Hint[] hintList; // hints being shown, or empty
    bool hintsOpenUrls; // open the chosen one (else copy it)
    string hintTyped; // label letters typed so far
    string notice; // a short message in the bottom bar

    Notifier notifier;
    ulong commandStart;            // when the running command started (ms)

    int run()
    {
        SDL_SetHint("SDL_VIDEO_DRIVER", "wayland,x11");
        if (!SDL_Init(SDL_INIT_VIDEO))
            return fail("SDL_Init");
        scope (exit)
            SDL_Quit();

        // Our own event type: the reader thread uses it to wake us up.
        wakeEvent = SDL_RegisterEvents(1);
        if (wakeEvent == 0)
            return fail("SDL_RegisterEvents");

        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 3);
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 3);
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_CORE);
        SDL_GL_SetAttribute(SDL_GL_ALPHA_SIZE, 8); // for a see-through background

        window = SDL_CreateWindow("tatty", 900, 560,
                WINDOW_OPENGL | WINDOW_RESIZABLE | WINDOW_HIGH_DPI | WINDOW_TRANSPARENT);
        if (window is null)
            return fail("SDL_CreateWindow");
        scope (exit)
            SDL_DestroyWindow(window);

        auto context = SDL_GL_CreateContext(window);
        if (context is null)
            return fail("SDL_GL_CreateContext");
        scope (exit)
            SDL_GL_DestroyContext(context);
        SDL_GL_SetSwapInterval(1); // sync with the monitor (vsync)

        if (!renderer.setup())
            return fail("OpenGL");

        renderer.ligatures = settings.ligatures;
            
        scope (exit)
            font.unload();
        if (!loadFont())
        {
            stderr.writeln("could not open a monospace font");
            return 1;
        }

        int cols, rows;
        SDL_GetWindowSizeInPixels(window, &widthPx, &heightPx);
        Renderer.grid(widthPx, heightPx, font, cols, rows);
        screen = Screen(cols, rows, settings.theme, settings.scrollback);
        screen.cellWidth = font.width;
        screen.cellHeight = font.height;

        if (!shell.spawn(cols, rows, options.directory, options.command))
        {
            stderr.writeln("could not create the pseudo-terminal");
            return 1;
        }
        scope (exit)
            shell.hangUp();
        reader = new ShellReader(shell.handle, wakeEvent);
        scope (exit)
            reader.stop(); // runs before hangUp: reverse order

        textCursor = SDL_CreateSystemCursor(SDL_SYSTEM_CURSOR_TEXT);
        linkCursor = SDL_CreateSystemCursor(SDL_SYSTEM_CURSOR_POINTER);
        SDL_SetCursor(textCursor);
        overlay.opacity = settings.backgroundOpacity;
        host = localHost();
        hintMatcher = HintMatcher(defaultPatterns);
        SDL_StartTextInput(window);

        while (running)
            step();
        return 0;
    }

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
        return font.load(settings.fontPixels(scale), settings.fontFamily);
    }

    void step()
    {
        if (parsed == incoming.length)
        {
            incoming.length = 0;
            parsed = 0;
            if (reader.take(incoming))
            {
                running = false; // the shell has exited
                return;
            }
        }

        SDL_Event event;
        bool got;
        if (parsed < incoming.length)
            got = SDL_WaitEventTimeout(&event, 0);
        else if (shell.hasPending || (redraw && screen.syncOutput))
            got = SDL_WaitEventTimeout(&event, 10);
        else
            got = SDL_WaitEvent(&event);
        if (got)
        {
            do
                handle(event);
            while (SDL_PollEvent(&event));
        }

        const deadline = SDL_GetTicks() + 8;
        while (parsed < incoming.length)
        {
            const end = min(parsed + 16 * 1024, incoming.length);
            foreach (b; incoming[parsed .. end])
                screen.apply(parser.feed(b));
            parsed = end;
            redraw = true;
            if (SDL_GetTicks() >= deadline)
                break;
        }
        afterParsing();

        const now = SDL_GetTicks();
        const stillBehind = parsed < incoming.length;
        if (!screen.syncOutput)
            syncSince = 0;
        else if (syncSince == 0)
            syncSince = now;
        const holding = screen.syncOutput && now - syncSince < 150;
        if (redraw && visible && running && !holding && (!stillBehind || now - lastDraw >= 16))
        {
            renderer.draw(screen, font, widthPx, heightPx, focused, overlay);
            SDL_GL_SwapWindow(window);
            redraw = false;
            lastDraw = now;
        }
    }

    void afterParsing()
    {
        // While looking at the history, new lines must not move the view:
        // the view follows the text it is showing.
        if (screen.pushedLines != seenPushed)
        {
            if (overlay.scroll > 0)
                scrollBy(cast(int)(screen.pushedLines - seenPushed));
            seenPushed = screen.pushedLines;
        }
        if (overlay.scroll > screen.historySize)
            scrollBy(0);

        // Switching between the main and alternate grids: the selection
        // pointed at the other one.
        if (screen.altScreen != wasAltScreen)
        {
            wasAltScreen = screen.altScreen;
            selection.clear();
            updateOverlay();
        }

        if (screen.response.length > 0)
        {
            shell.send(screen.response);
            screen.response = null;
        }
        shell.flush();
        if (screen.titleChanged)
        {
            SDL_SetWindowTitle(window, screen.title.toStringz);
            screen.titleChanged = false;
        }
        if (screen.bell)
        {
            if (!focused) // ask the desktop for attention
                SDL_FlashWindow(window, SDL_FLASH_BRIEFLY);
            screen.bell = false;
        }
        sendNotifications();
        if (screen.clipboardPending)
        {
            const text = screen.clipboardText.toStringz;
            if (screen.clipboardPrimary)
                SDL_SetPrimarySelectionText(text);
            else
                SDL_SetClipboardText(text);
            screen.clipboardPending = false;
            screen.clipboardText = null;
        }
    }

    /// Notifications asked for by programs, and the end of long commands
    /// while the window has no focus.
    void sendNotifications()
    {
        const now = SDL_GetTicks();
        if (screen.commandStarted)
        {
            commandStart = now;
            screen.commandStarted = false;
        }
        if (screen.commandFinished)
        {
            screen.commandFinished = false;
            const seconds = (now - commandStart) / 1000;
            if (!focused && commandStart && settings.notifyCommandSeconds > 0
                && seconds >= settings.notifyCommandSeconds)
            {
                import std.conv : text;
                const st = screen.lastExitStatus;
                notify("Command finished", st == 0 ? text("Succeeded after ", seconds, " s")
                     : st > 0 ? text("Failed (status ", st, ") after ", seconds, " s")
                     : text("Ended after ", seconds, " s"), 1);
            }
        }
        foreach (ref n; screen.notifications)
            if (!(n.onlyUnfocused && focused))
                notify(n.title, n.body, n.urgency);
        screen.notifications = null;
    }

    /// Shows a desktop notification, unless the settings turn them off.
    void notify(string title, string body, ubyte urgency)
    {
        if (settings.notifications)
            notifier.send(title, body, urgency, SDL_GetTicks());
    }

    void handle(ref SDL_Event event)
    {
        if (event.type == wakeEvent)
            return; // only wakes us; data comes in step()

        switch (event.type)
        {
        case SDL_EVENT_QUIT:
            running = false;
            break;

        case SDL_EVENT_KEY_DOWN:
        case SDL_EVENT_KEY_UP:
            onKey(event.key);
            break;

        case SDL_EVENT_TEXT_INPUT:
            onText(event.text.text.fromStringz.idup);
            break;

        case SDL_EVENT_TEXT_EDITING: // an input method is composing
            setPreedit(event.edit.text.fromStringz.idup);
            break;

        case SDL_EVENT_MOUSE_BUTTON_DOWN:
        case SDL_EVENT_MOUSE_BUTTON_UP:
            onButton(event.button);
            break;

        case SDL_EVENT_MOUSE_MOTION:
            onMotion(event.motion);
            break;

        case SDL_EVENT_MOUSE_WHEEL:
            onWheel(event.wheel);
            break;

        case SDL_EVENT_DROP_FILE: // a file dropped on the window
            if (event.drop.data !is null)
                paste(shellQuote(event.drop.data.fromStringz.idup) ~ " ", false);
            break;

        case SDL_EVENT_WINDOW_EXPOSED:
            visible = true;
            redraw = true;
            break;

        case SDL_EVENT_WINDOW_FOCUS_GAINED:
        case SDL_EVENT_WINDOW_FOCUS_LOST:
            focused = event.type == SDL_EVENT_WINDOW_FOCUS_GAINED;
            if (screen.focusReporting) // vim, tmux... asked for it
                shell.send(focused ? "\x1b[I" : "\x1b[O");
            overlay.dim = focused ? 0 : settings.unfocusedDim;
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
            onResize();
            break;

        default:
            break;
        }
    }

    void onResize()
    {
        if (!loadFont())
        {
            stderr.writeln("could not reload the font");
            running = false;
            return;
        }
        screen.cellWidth = font.width;
        screen.cellHeight = font.height;
        SDL_GetWindowSizeInPixels(window, &widthPx, &heightPx);
        int cols, rows;
        Renderer.grid(widthPx, heightPx, font, cols, rows);
        if (cols != screen.cols || rows != screen.rows)
        {
            screen.resize(cols, rows);
            shell.resize(cols, rows, widthPx, heightPx);
            selection.clear();
            scrollBy(-overlay.scroll);
            if (search.open)
                search.run(screen); // the lines were rewrapped
            updateOverlay();
        }
        visible = true;
        redraw = true;
    }

    void onKey(const ref SDL_KeyboardEvent e)
    {
        const key = e.key, mod = e.mod;
        const shift = (mod & MOD_SHIFT) != 0;

        // Ctrl shows which text can be clicked: check again on every change.
        if (key == SDLK_LCTRL || key == SDLK_RCTRL)
            updateHover();

        if (e.down)
        {
            if (notice.length)
            { // any key hides the message;
                showNotice(null);
                if (key == SDLK_ESCAPE)
                    return;
            }
            if (pendingPaste !is null)
            {
                onConfirmKey(key);
                return;
            }
            if (search.open)
            {
                onSearchKey(key, shift);
                return;
            }
            if (unicodeInput)
            {
                onUnicodeKey(key);
                return;
            }
            if (hintList.length)
            {
                onHintKey(key);
                return;
            }

            // The terminal's own shortcuts.
            if (perform(lookup(defaultBindings, key, modsOf(mod))))
                return;
        }

        // Which encoding: the one the program asked for (kitty protocol,
        // modifyOtherKeys) or the legacy one.
        const bytes = encodeKey(KeyEvent(key, mod, e.down, e.repeat),
                screen.appCursor, screen.keyFlags, screen.modifyOtherKeys);
        if (bytes.length)
        {
            if (e.down)
                scrollBy(-overlay.scroll); // typing returns to the end
            shell.send(bytes);
        }
    }

    /// Runs a command. Returns false when it does not apply right now,
    /// so the key goes to the program instead.
    bool perform(Command c)
    {
        final switch (c)
        {
        case Command.none:
            return false;
        case Command.copy:
            copy(false);
            return true;
        case Command.paste:
            pasteFrom(false);
            return true;
        case Command.pastePrimary:
            pasteFrom(true);
            return true;
        case Command.search:
            openSearch();
            return true;
        case Command.unicodeInput:
            startUnicodeInput();
            return true;
        case Command.scrollPageUp:
            return historyScroll(screen.rows - 1);
        case Command.scrollPageDown:
            return historyScroll(1 - screen.rows);
        case Command.scrollToTop:
            return historyScroll(int.max / 2);
        case Command.scrollToBottom:
            return historyScroll(-int.max / 2);
        case Command.previousPrompt:
            return jumpToPrompt(-1);
        case Command.nextPrompt:
            return jumpToPrompt(+1);
        case Command.copyLastOutput:
            copyLastOutput();
            return true;
        case Command.openUrlHints:
            startHints(true);
            return true;
        case Command.copyHints:
            startHints(false);
            return true;
        case Command.newWindow:
            newWindow();
            return true;
        }
    }

    void newWindow()
    {
        import std.file : thisExePath;
        string dir = shell.foregroundDirectory();
        if (dir is null && screen.cwd.length && isLocal("file://" ~ screen.cwdHost ~ "/", host))
            dir = screen.cwd;

        string exe;
        try
            exe = thisExePath();
        catch (Exception)
            exe = "tatty";                     // then the PATH must find it
        // Rebuilt while running: Linux then says "/path/tatty (deleted)".
        // The new file is at the same path, and that is the one we want.
        enum deleted = " (deleted)";
        if (exe.length > deleted.length && exe[$ - deleted.length .. $] == deleted)
            exe = exe[0 .. $ - deleted.length];
        string[] args = [exe];
        if (dir.length)
            args ~= ["--directory", dir];
        const(char)*[] argv;
        foreach (a; args)
            argv ~= a.toStringz;
        argv ~= null;
        if (!tatty_spawn_detached(exe.toStringz, cast(char**) argv.ptr))
            showNotice(" Could not open a new window ");
    }

    void startHints(bool urls)
    {
        const top = screen.lineCount - screen.rows - overlay.scroll;
        hintList = hintMatcher.find(screen, top, top + screen.rows - 1, urls);
        if (hintList.length == 0)
        {
            showNotice(urls ? " No addresses on the screen " : " Nothing to pick on the screen ");
            return;
        }
        labelHints(hintList);
        hintsOpenUrls = urls;
        hintTyped = null;
        updateOverlay();
    }

    void closeHints()
    {
        hintList = null;
        updateOverlay();
    }

    void onHintKey(uint key)
    {
        if (key == SDLK_ESCAPE)
            closeHints();
        else if (key == SDLK_BACKSPACE && hintTyped.length)
        {
            hintTyped = hintTyped[0 .. $ - 1];
            updateOverlay();
        }
    }

    /// Letters pick a label. A capital letter (Shift) types the text into
    /// the terminal instead of copying it.
    void onHintText(string text)
    {
        import std.ascii : isUpper, toLower;
        bool insert;
        foreach (char c; text)
        {
            insert = insert || isUpper(c);
            hintTyped ~= toLower(c);
        }
        bool any;
        foreach (ref h; hintList)
        {
            if (h.label == hintTyped)
            {
                const chosen = h;
                closeHints();
                useHint(chosen, insert);
                return;
            }
            if (h.label.startsWith(hintTyped))
                any = true;
        }
        if (!any)
            closeHints();                      // a letter no label has
        else
            updateOverlay();
    }

    void useHint(const ref Hint h, bool insert)
    {
        if (insert)
            paste(h.text, false);
        else if (hintsOpenUrls)
            openUrl(h.text);
        else
        {
            SDL_SetClipboardText(h.text.toStringz);
            showNotice(" Copied: " ~ h.text ~ " ");
        }
    }

    /// Scrolls so the previous or next prompt is the top row.
    bool jumpToPrompt(int step)
    {
        if (screen.altScreen)
            return false;
        const top = screen.lineCount - screen.rows - overlay.scroll;
        const found = screen.findPrompt(top, step);
        if (found < 0)
        {
            if (step > 0)
                scrollBy(-overlay.scroll); // no more prompts: the end
            return true;
        }
        const wanted = cast(long) screen.lineCount - screen.rows - found;
        scrollBy(cast(int)(wanted - overlay.scroll));
        return true;
    }

    void copyLastOutput()
    {
        if (!screen.haveLastOutput)
        {
            showNotice(" No command output yet (is the shell integration loaded?) ");
            return;
        }
        const r = screen.lastOutput;
        const first = screen.indexOf(r.startId), last = screen.indexOf(r.endId);
        if (first < 0 || last < 0)
        {
            showNotice(" The last output already left the history ");
            return;
        }
        // The end is exclusive: the cursor stood after the last character.
        long endIndex = last;
        int endCol = r.endCol - 1;
        if (endCol < 0)
        {
            endIndex--;
            endCol = screen.cols - 1;
        }
        if (endIndex < first || (endIndex == first && endCol < r.startCol))
        {
            showNotice(" The last command printed nothing ");
            return;
        }
        Selection range;
        range.start(screen, first, r.startCol, SelectBy.chars, false);
        range.extend(screen, cast(size_t) endIndex, endCol);
        const text = range.text(screen);
        SDL_SetClipboardText(text.toStringz);
        showNotice(" Copied the output of the last command ");
    }

    bool historyScroll(int lines)
    {
        if (screen.altScreen)
            return false;
        scrollBy(lines);
        return true;
    }

    /// Shows a message in the bottom bar until the next key press.
    void showNotice(string text)
    {
        notice = text;
        updateOverlay();
    }

    void onText(string text)
    {
        if (pendingPaste !is null)
            return;
        if (search.open)
        {
            // While searching, typing goes to the search bar.
            import std.conv : to;

            search.query ~= text.to!dstring;
            runSearch();
            return;
        }
        if (hintList.length)
        {
            onHintText(text);
            return;
        }
        if (unicodeInput)
        {
            foreach (c; text)
                if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))
                    unicodeHex ~= c;
            showUnicodeInput();
            return;
        }
        // With Ctrl or left Alt held, the key event already sent it.
        if (SDL_GetModState() & (MOD_CTRL | SDL_KMOD_LALT))
            return;
        // Under the kitty protocol's "all keys" mode, plain keys were sent
        // as codes; only text from dead keys and input methods goes here.
        if (keysReplaceText(screen.keyFlags) && text.length == 1 && text[0] < 0x80)
            return;
        scrollBy(-overlay.scroll);
        shell.send(text);
    }

    /// Shows the input method's unfinished text at the cursor and tells
    /// the input method where the cursor is, for its candidate window.
    void setPreedit(string text)
    {
        preedit = text;
        overlay.preedit = text;
        const density = SDL_GetWindowPixelDensity(window);
        SDL_Rect area;
        area.x = cast(int)((padding + screen.x * font.width) / density);
        area.y = cast(int)((padding + screen.y * font.height) / density);
        area.w = cast(int)(font.width / density);
        area.h = cast(int)(font.height / density);
        SDL_SetTextInputArea(window, &area, 0);
        redraw = true;
    }

    void startUnicodeInput()
    {
        unicodeInput = true;
        unicodeHex = null;
        showUnicodeInput();
    }

    void showUnicodeInput()
    {
        overlay.preedit = unicodeInput ? "u" ~ unicodeHex : preedit;
        redraw = true;
    }

    void onUnicodeKey(uint key)
    {
        switch (key)
        {
        case SDLK_ESCAPE:
            unicodeInput = false;
            break;
        case SDLK_BACKSPACE:
            if (unicodeHex.length)
                unicodeHex = unicodeHex[0 .. $ - 1];
            break;
        case SDLK_RETURN, SDLK_KP_ENTER, SDLK_SPACE:
            {
                import std.conv : to;
                import std.utf : encode, isValidDchar;

                unicodeInput = false;
                if (unicodeHex.length == 0 || unicodeHex.length > 6)
                    break;
                const code = cast(dchar) unicodeHex.to!uint(16);
                if (!isValidDchar(code) || code < 0x20)
                    break;
                char[4] buf;
                const n = encode(buf, code);
                scrollBy(-overlay.scroll);
                shell.send(buf[0 .. n].idup);
                break;
            }
        default:
            break; // digits arrive as text input
        }
        showUnicodeInput();
    }

    void openSearch()
    {
        search.open = true;
        runSearch();
    }

    void onSearchKey(uint key, bool shift)
    {
        switch (key)
        {
        case SDLK_ESCAPE:
            search = Search.init; // close and forget
            updateOverlay();
            break;
        case SDLK_RETURN, SDLK_KP_ENTER:
            search.next(!shift); // Enter goes up, Shift+Enter down
            showCurrentMatch();
            break;
        case SDLK_BACKSPACE:
            if (search.query.length)
            {
                search.query = search.query[0 .. $ - 1];
                runSearch();
            }
            break;
        default:
            break; // letters arrive as text input
        }
    }

    void runSearch()
    {
        search.run(screen);
        showCurrentMatch();
    }

    void showCurrentMatch()
    {
        if (search.current >= 0)
        {
            const index = screen.indexOf(search.matches[search.current].startId);
            if (index >= 0)
            {
                const topIndex = cast(long) index - screen.rows / 2;
                const wanted = cast(long) screen.lineCount - screen.rows - topIndex;
                scrollBy(cast(int)(wanted - overlay.scroll));
            }
        }
        updateOverlay();
    }

    /// Mouse position to a cell. Mouse coordinates are in window units;
    /// on HiDPI screens there are more pixels than units.
    void cellAt(float mx, float my, out int col, out int row)
    {
        const density = SDL_GetWindowPixelDensity(window);
        col = cast(int)((mx * density - padding) / font.width);
        row = cast(int)((my * density - padding) / font.height);
        if (col < 0)
            col = 0;
        if (row < 0)
            row = 0;
        if (col >= screen.cols)
            col = screen.cols - 1;
        if (row >= screen.rows)
            row = screen.rows - 1;
    }

    /// The line index (history included) of a row on the screen.
    size_t indexOfRow(int row)
    {
        return screen.lineCount - screen.rows - overlay.scroll + row;
    }

    /// The program gets the mouse, unless Shift is held: then the mouse
    /// selects text as usual, even inside vim or tmux.
    bool reportingMouse()
    {
        return screen.mouseMode != MouseMode.none && !(SDL_GetModState() & MOD_SHIFT);
    }

    int reportModifiers()
    {
        const mod = SDL_GetModState();
        return ((mod & MOD_SHIFT) ? reportShift : 0) | ((mod & MOD_ALT)
                ? reportAlt : 0) | ((mod & MOD_CTRL) ? reportCtrl : 0);
    }

    void report(Button b, int col, int row, bool press, bool motion)
    {
        const r = mouseReport(b, col, row, press, motion, reportModifiers, screen.mouseSgr);
        if (r.length)
            shell.send(r);
    }

    void onButton(const ref SDL_MouseButtonEvent e)
    {
        mouseX = e.x;
        mouseY = e.y;
        int col, row;
        cellAt(e.x, e.y, col, row);
        const b = e.button == SDL_BUTTON_LEFT ? Button.left : e.button == SDL_BUTTON_MIDDLE
            ? Button.middle : e.button == SDL_BUTTON_RIGHT ? Button.right : Button.none;
        if (b == Button.none)
            return;

        if (reportingMouse && !draggingScrollbar)
        {
            report(b, col, row, e.down, false);
            pressed = e.down ? b : Button.none;
            lastReportCol = col;
            lastReportRow = row;
            return;
        }

        if (!e.down)
        {
            if (b == Button.left)
                finishSelection();
            draggingScrollbar = false;
            return;
        }

        if (b == Button.middle)
        { // paste what was selected last
            pasteFrom(true);
            return;
        }
        if (b != Button.left)
            return;

        // The scrollbar, at the right edge, can be dragged.
        const density = SDL_GetWindowPixelDensity(window);
        const sb = scrollbar(screen, overlay.scroll, widthPx, heightPx);
        if (sb.visible && e.x * density >= sb.x - 2)
        {
            draggingScrollbar = true;
            dragScrollbar(e.y * density);
            return;
        }

        // Ctrl+click opens links.
        if (SDL_GetModState() & MOD_CTRL)
        {
            updateHover();
            if (hovering && hoverUrl.length)
            {
                openUrl(hoverUrl);
                return;
            }
        }

        // 1 click: characters, 2: words, 3: lines. Ctrl+Alt: a rectangle.
        const by = e.clicks >= 3 ? SelectBy.lines : e.clicks == 2 ? SelectBy.words : SelectBy.chars;
        const mod = SDL_GetModState();
        const rectangular = (mod & MOD_CTRL) && (mod & MOD_ALT);
        selection.start(screen, indexOfRow(row), col, by, rectangular != 0);
        updateOverlay();
    }

    void finishSelection()
    {
        if (!selection.dragging)
            return;
        selection.dragging = false;
        const text = selection.text(screen);
        if (selection.by == SelectBy.chars && !selection.rectangular && text.length <= 1)
        {
            // A simple click selects nothing.
            const r = selection.range(screen, 0);
            if (r.startId == r.endId && r.startCol == r.endCol)
            {
                selection.clear();
                updateOverlay();
                return;
            }
        }
        // On Linux, selecting is copying to the "primary selection",
        // which the middle button pastes.
        if (text.length)
            SDL_SetPrimarySelectionText(text.toStringz);
    }

    void onMotion(const ref SDL_MouseMotionEvent e)
    {
        mouseX = e.x;
        mouseY = e.y;
        int col, row;
        cellAt(e.x, e.y, col, row);

        if (draggingScrollbar)
        {
            dragScrollbar(e.y * SDL_GetWindowPixelDensity(window));
            return;
        }

        if (reportingMouse)
        {
            // Moves are reported only when the program asked for them and
            // only when the mouse reaches another cell.
            const dragging = pressed != Button.none;
            const wanted = screen.mouseMode == MouseMode.motion
                || (screen.mouseMode == MouseMode.drag && dragging);
            if (wanted && (col != lastReportCol || row != lastReportRow))
            {
                report(dragging ? pressed : Button.none, col, row, true, true);
                lastReportCol = col;
                lastReportRow = row;
            }
            return;
        }

        if (selection.dragging)
        {
            // Dragging past the top or bottom edge scrolls the history.
            const density = SDL_GetWindowPixelDensity(window);
            if (e.y * density < padding)
                scrollBy(1);
            else if (e.y * density > heightPx - padding)
                scrollBy(-1);
            selection.extend(screen, indexOfRow(row), col);
            updateOverlay();
        }
        updateHover();
    }

    void onWheel(const ref SDL_MouseWheelEvent e)
    {
        // Touchpads send small fractions: add them up.
        wheel += e.y;
        const steps = cast(int) wheel;
        wheel -= steps;
        if (steps == 0)
            return;

        if (reportingMouse)
        {
            // Programs get one report per step of the wheel.
            int col, row;
            cellAt(e.mouse_x, e.mouse_y, col, row);
            foreach (i; 0 .. steps > 0 ? steps : -steps)
                report(steps > 0 ? Button.wheelUp : Button.wheelDown, col, row, true, false);
            return;
        }

        const lines = steps * settings.wheelLines;
        if (screen.altScreen)
        {
            // less, man, vim: the wheel becomes arrow keys.
            if (screen.alternateScroll)
                foreach (i; 0 .. lines > 0 ? lines : -lines)
                    shell.send(encodeKey(KeyEvent(lines > 0 ? SDLK_UP : SDLK_DOWN),
                            screen.appCursor));
        }
        else
            scrollBy(lines);
    }

    void dragScrollbar(float py)
    {
        const sb = scrollbar(screen, overlay.scroll, widthPx, heightPx);
        const total = cast(int) screen.lineCount;
        const usable = sb.trackHeight - sb.thumbHeight;
        if (usable <= 0)
            return;
        // Where the middle of the thumb should be, as a line index.
        const fraction = (py - sb.trackTop - sb.thumbHeight / 2.0f) / usable;
        int topIndex = cast(int)(fraction * (total - screen.rows));
        if (topIndex < 0)
            topIndex = 0;
        const wanted = total - screen.rows - topIndex;
        scrollBy(wanted - overlay.scroll);
    }

    /// With Ctrl held, a link under the mouse is underlined and the
    /// pointer becomes a hand.
    void updateHover()
    {
        bool found;
        Highlight h;
        string url;
        if ((SDL_GetModState() & MOD_CTRL) && !reportingMouse)
        {
            int col, row;
            cellAt(mouseX, mouseY, col, row);
            const index = indexOfRow(row);
            const id = screen.idOf(index);
            const cell = screen.cellAt(index, col);
            if (cell.link)
            {
                int a = col, b = col;
                while (a > 0 && screen.cellAt(index, a - 1).link == cell.link)
                    a--;
                while (b + 1 < screen.cols && screen.cellAt(index, b + 1).link == cell.link)
                    b++;
                url = screen.linkOf(cell);
                h = Highlight(id, a, id, b, false, 0, true);
                found = true;
            }
            else
            {
                int a, b;
                url = findUrl(screen, index, col, a, b);
                if (url.length)
                {
                    h = Highlight(id, a, id, b, false, 0, true);
                    found = true;
                }
            }
        }

        if (found != hovering || (found && (h != hover)))
        {
            hovering = found;
            hover = h;
            hoverUrl = url;
            SDL_SetCursor(found ? linkCursor : textCursor);
            updateOverlay();
        }
    }

    /// Scrolls the view by `lines` (positive: back into the history).
    void scrollBy(int lines)
    {
        long target = cast(long) overlay.scroll + lines;
        const max = cast(long) screen.historySize;
        if (target > max)
            target = max;
        if (target < 0)
            target = 0;
        if (target != overlay.scroll)
        {
            overlay.scroll = cast(int) target;
            if (search.open)
                updateOverlay(); // other matches came into view
            overlay.version_++;
            redraw = true;
        }
    }

    /// Rebuilds the list of highlights after the selection or the hover
    /// changed, and asks for a new frame.
    void updateOverlay()
    {
        overlay.highlights = null;
        overlay.bar = null;
        if (search.open)
        {
            // Only the matches on the lines being shown.
            const top = screen.lineCount - screen.rows - overlay.scroll;
            overlay.highlights ~= search.highlights(screen.idOf(top),
                    screen.idOf(top + screen.rows - 1),
                    settings.theme.searchMatch, settings.theme.searchCurrent);
            overlay.bar = search.bar();
        }
        if (selection.active)
            overlay.highlights ~= selection.range(screen, settings.theme.selection);
        if (hovering)
            overlay.highlights ~= hover;
        overlay.labels = null;
        foreach (ref h; hintList)
            if (h.label.length && h.label.startsWith(hintTyped))
            {
                overlay.highlights ~= Highlight(h.startId, h.startCol, h.endId,
                                                h.endCol, false, 0, true);
                overlay.labels ~= Label(h.startId, h.startCol,
                                        h.label[hintTyped.length .. $]);
            }

        // One bar at a time: a question first, then the search, then notices.
        if (pendingPaste !is null)
            overlay.bar = pasteQuestion(pendingPaste);
        else if (!search.open && notice.length)
            overlay.bar = notice;
        overlay.version_++;
        redraw = true;
    }

    void copy(bool primary)
    {
        const text = selection.text(screen);
        if (text.length == 0)
            return;
        if (primary)
            SDL_SetPrimarySelectionText(text.toStringz);
        else
            SDL_SetClipboardText(text.toStringz);
    }

    void pasteFrom(bool primary)
    {
        auto data = primary ? SDL_GetPrimarySelectionText() : SDL_GetClipboardText();
        if (data is null)
            return;
        const text = data.fromStringz.idup;
        SDL_free(data);
        paste(text, true);
    }

    /// Sends pasted text to the program, safely.
    void paste(string text, bool confirmLines)
    {
        // Control characters could run commands or fake the end of the
        // paste: keep only tabs and line breaks, and turn \n into Enter.
        string clean;
        foreach (char c; text.replace("\r\n", "\n"))
        {
            if (c == '\n')
                clean ~= '\r';
            else if (c >= 0x20 || c == '\t')
                clean ~= c;
        }
        if (clean.length == 0)
            return;

        if (screen.bracketedPaste)
        {
            // The program knows this is a paste and will not run it.
            clean = "\x1b[200~" ~ clean ~ "\x1b[201~";
        }
        else if (confirmLines && settings.confirmMultilinePaste && lineCount(clean) > 0)
        {
            // Several lines pasted into a program that does not expect a
            // paste would run one by one. Ask first, in the bottom bar.
            pendingPaste = clean;
            updateOverlay();
            return;
        }
        sendPaste(clean);
    }

    void sendPaste(string clean)
    {
        selection.clear();
        updateOverlay();
        scrollBy(-overlay.scroll);
        shell.send(clean);
    }

    /// Enter pastes, Esc cancels; other keys are ignored.
    void onConfirmKey(uint key)
    {
        if (key == SDLK_RETURN || key == SDLK_KP_ENTER)
        {
            const text = pendingPaste;
            pendingPaste = null;
            sendPaste(text);
        }
        else if (key == SDLK_ESCAPE)
        {
            pendingPaste = null;
            updateOverlay();
        }
    }

    /// Opens an address with the desktop's default program.
    void openUrl(string url)
    {
        if (!isLocal(url, host))
        {
            showNotice(" Not opened: this file is on another computer ");
            return;
        }
        SDL_OpenURL(url.toStringz);
    }
}

/// How many line breaks (already turned into \r) the text has.
size_t lineCount(string text) pure nothrow @safe @nogc
{
    size_t n;
    foreach (c; text)
        if (c == '\r')
            n++;
    return n;
}

/// The question shown before pasting several lines.
string pasteQuestion(string text) pure @safe
{
    import std.conv : to;

    const n = lineCount(text) + (text[$ - 1] == '\r' ? 0 : 1);
    return " Paste " ~ n.to!string ~ " lines? They may run as commands."
        ~ "  Enter: paste   Esc: cancel ";
}

/// Wraps a path in single quotes for the shell: 'it'\''s here'.
string shellQuote(string path) pure @safe
{
    return "'" ~ path.replace("'", "'\\''") ~ "'";
}
