/// Translates keys into the bytes that terminal programs expect.
module keyboard;

import cdeps;

/// Handles special keys and combinations with Ctrl or left Alt.
/// Returns an empty string for everything else: plain text arrives
/// through SDL's text input event.
string encodeKey(uint key, uint mods, bool appCursor) pure nothrow @safe {
    const ctrl = (mods & MOD_CTRL) != 0;
    const alt = (mods & SDL_KMOD_LALT) != 0;     // AltGr stays free
    const shift = (mods & MOD_SHIFT) != 0;

    // xterm's modifier number: 1 + Shift(1) + Alt(2) + Ctrl(4).
    // Ctrl+Left becomes ESC [ 1 ; 5 D, for example.
    const modifier = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0);

    // Keys written as ESC [ X, or ESC O X in application mode.
    string letterKey(char final_) {
        if (modifier > 1)
            return "\x1b[1;" ~ digits(modifier) ~ final_;
        return (appCursor ? "\x1bO" : "\x1b[") ~ final_;
    }

    // Keys written as ESC [ N ~.
    string tildeKey(int number) {
        if (modifier > 1)
            return "\x1b[" ~ digits(number) ~ ";" ~ digits(modifier) ~ "~";
        return "\x1b[" ~ digits(number) ~ "~";
    }

    // F1-F4 use ESC O P..S when there are no modifiers.
    string functionKey(char final_) {
        if (modifier > 1)
            return "\x1b[1;" ~ digits(modifier) ~ final_;
        return "\x1bO" ~ final_;
    }

    switch (key) {
        case SDLK_RETURN:
        case SDLK_KP_ENTER:  return alt ? "\x1b\r" : "\r";
        case SDLK_BACKSPACE: return ctrl ? "\x08" : alt ? "\x1b\x7f" : "\x7f";
        case SDLK_TAB:       return shift ? "\x1b[Z" : alt ? "\x1b\t" : "\t";
        case SDLK_ESCAPE:    return alt ? "\x1b\x1b" : "\x1b";
        case SDLK_UP:        return letterKey('A');
        case SDLK_DOWN:      return letterKey('B');
        case SDLK_RIGHT:     return letterKey('C');
        case SDLK_LEFT:      return letterKey('D');
        case SDLK_HOME:      return letterKey('H');
        case SDLK_END:       return letterKey('F');
        case SDLK_INSERT:    return tildeKey(2);
        case SDLK_DELETE:    return tildeKey(3);
        case SDLK_PAGEUP:    return tildeKey(5);
        case SDLK_PAGEDOWN:  return tildeKey(6);
        case SDLK_F1:        return functionKey('P');
        case SDLK_F2:        return functionKey('Q');
        case SDLK_F3:        return functionKey('R');
        case SDLK_F4:        return functionKey('S');
        case SDLK_F5:        return tildeKey(15);
        case SDLK_F6:        return tildeKey(17);
        case SDLK_F7:        return tildeKey(18);
        case SDLK_F8:        return tildeKey(19);
        case SDLK_F9:        return tildeKey(20);
        case SDLK_F10:       return tildeKey(21);
        case SDLK_F11:       return tildeKey(23);
        case SDLK_F12:       return tildeKey(24);
        default:             break;
    }

    const letter = key >= 'a' && key <= 'z';

    if (ctrl) {
        // Ctrl+A becomes byte 1, Ctrl+B byte 2, ... Ctrl+Z byte 26.
        // With Alt as well, ESC comes first.
        const prefix = alt ? "\x1b" : "";
        if (letter)
            return prefix ~ cast(char)(key - 'a' + 1);
        switch (key) {
            case ' ', '2', '@': return prefix ~ "\0";
            case '[', '3':      return prefix ~ "\x1b";
            case '\\', '4':     return prefix ~ "\x1c";
            case ']', '5':      return prefix ~ "\x1d";
            case '6', '^':      return prefix ~ "\x1e";
            case '/', '-', '7': return prefix ~ "\x1f";
            default:            break;
        }
    }
    else if (alt && key > ' ' && key < 127) {
        // Alt+x is sent as ESC followed by x.
        const c = letter && shift ? key - 'a' + 'A' : key;
        return "\x1b" ~ cast(char) c;
    }
    return "";
}

/// Small positive number to text, without allocating through std.conv.
private string digits(int n) pure nothrow @safe {
    string s;
    do {
        s = cast(char)('0' + n % 10) ~ s;
        n /= 10;
    }
    while (n > 0);
    return s;
}

unittest {
    assert(encodeKey(SDLK_RETURN, 0, false) == "\r");
    assert(encodeKey(SDLK_UP, 0, false) == "\x1b[A");
    assert(encodeKey(SDLK_UP, 0, true) == "\x1bOA");
    assert(encodeKey(SDLK_LEFT, SDL_KMOD_LCTRL, false) == "\x1b[1;5D");
    assert(encodeKey(SDLK_DELETE, SDL_KMOD_LSHIFT, false) == "\x1b[3;2~");
    assert(encodeKey(SDLK_F1, 0, false) == "\x1bOP");
    assert(encodeKey(SDLK_F10, 0, false) == "\x1b[21~");
    assert(encodeKey('c', SDL_KMOD_LCTRL, false) == "\x03");
    assert(encodeKey('d', SDL_KMOD_RCTRL, false) == "\x04");
    assert(encodeKey('[', SDL_KMOD_LCTRL, false) == "\x1b");
    assert(encodeKey('b', SDL_KMOD_LALT, false) == "\x1bb");
    assert(encodeKey('q', SDL_KMOD_RALT, false) == "");   // AltGr
    assert(encodeKey('a', 0, false) == "");
}
