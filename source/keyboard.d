module keyboard;

import cdeps;

/// Handles special keys and combinations with Ctrl or left Alt.
/// Returns an empty string for everything else: plain text arrives
/// through SDL's text input event.
string encodeKey(uint key, uint mods, bool appCursor) pure nothrow @safe
{
    const ctrl = (mods & MOD_CTRL) != 0;
    const alt = (mods & SDL_KMOD_LALT) != 0;     // AltGr stays free
    const shift = (mods & MOD_SHIFT) != 0;

    // Some programs ask for the arrow keys to use another prefix.
    const arrow = appCursor ? "\x1bO" : "\x1b[";

    switch (key)
    {
        case SDLK_RETURN:
        case SDLK_KP_ENTER:  return alt ? "\x1b\r" : "\r";
        case SDLK_BACKSPACE: return ctrl ? "\x08" : alt ? "\x1b\x7f" : "\x7f";
        case SDLK_TAB:       return shift ? "\x1b[Z" : "\t";
        case SDLK_ESCAPE:    return "\x1b";
        case SDLK_UP:        return arrow ~ "A";
        case SDLK_DOWN:      return arrow ~ "B";
        case SDLK_RIGHT:     return arrow ~ "C";
        case SDLK_LEFT:      return arrow ~ "D";
        case SDLK_HOME:      return arrow ~ "H";
        case SDLK_END:       return arrow ~ "F";
        case SDLK_INSERT:    return "\x1b[2~";
        case SDLK_DELETE:    return "\x1b[3~";
        case SDLK_PAGEUP:    return "\x1b[5~";
        case SDLK_PAGEDOWN:  return "\x1b[6~";
        default:             break;
    }

    const letter = key >= 'a' && key <= 'z';

    if (ctrl)
    {
        // Ctrl+A becomes byte 1, Ctrl+B byte 2, ... Ctrl+Z byte 26.
        if (letter)
            return "" ~ cast(char)(key - 'a' + 1);
        if (key == ' ')
            return "\0";
    }
    else if (alt && key > ' ' && key < 127)
    {
        // Alt+x is sent as ESC followed by x.
        const c = letter && shift ? key - 'a' + 'A' : key;
        return "\x1b" ~ cast(char) c;
    }
    return "";
}

unittest
{
    assert(encodeKey(SDLK_RETURN, 0, false) == "\r");
    assert(encodeKey(SDLK_UP, 0, false) == "\x1b[A");
    assert(encodeKey(SDLK_UP, 0, true) == "\x1bOA");
    assert(encodeKey('c', SDL_KMOD_LCTRL, false) == "\x03");
    assert(encodeKey('d', SDL_KMOD_RCTRL, false) == "\x04");
    assert(encodeKey('b', SDL_KMOD_LALT, false) == "\x1bb");
    assert(encodeKey('q', SDL_KMOD_RALT, false) == "");   // AltGr
    assert(encodeKey('a', 0, false) == "");
}
