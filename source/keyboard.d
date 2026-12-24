/// Translates keys into the bytes that terminal programs expect.
///
/// Three encodings, from the oldest to the newest:
/// - legacy: what terminals always sent (Ctrl+A is byte 1, Up is ESC [ A);
/// - xterm's "modifyOtherKeys": combinations the legacy form cannot tell
///   apart (Ctrl+Shift+A, Shift+Enter...) become ESC [ 27 ; mods ; code ~;
/// - the kitty keyboard protocol: every key can become ESC [ code ; mods u,
///   with key releases too. Programs turn these on when they want them.
module keyboard;

import cdeps;

/// A key press or release, as SDL reports it.
struct KeyEvent {
    uint key;            // SDL key code: for letters, the lowercase letter
    uint mods;           // SDL modifier bits
    bool down = true;
    bool repeat;
}

/// Bits of the kitty protocol flags (CSI > flags u).
enum : int {
    kittyDisambiguate = 1,   // modified keys and Esc become CSI ... u
    kittyEventTypes = 2,     // report repeats and releases
    kittyAlternates = 4,     // also send the shifted key
    kittyAllKeys = 8,        // every key, even plain text, as CSI ... u
    kittyText = 16,          // add the text the key produces
}

/// With these kitty flags, plain text keys are sent as codes too, so
/// SDL's text events must not send them a second time.
bool keysReplaceText(int kittyFlags) pure nothrow @safe @nogc {
    return (kittyFlags & kittyAllKeys) != 0;
}

/// The bytes for one key event; empty when nothing should be sent (plain
/// text then arrives through SDL's text input event).
string encodeKey(KeyEvent e, bool appCursor, int kittyFlags = 0, int otherKeys = 0) pure nothrow @safe {
    if (kittyFlags)
        return encodeKitty(e, kittyFlags);
    if (!e.down)
        return "";               // older encodings never report releases
    if (otherKeys) {
        const s = encodeOtherKeys(e, otherKeys);
        if (s.length)
            return s;
    }
    return encodeLegacy(e.key, e.mods, appCursor);
}

/// 1 + Shift(1) + Alt(2) + Ctrl(4) + Super(8), the same in all encodings.
private int modifierNumber(uint mods, bool withLocks = false) pure nothrow @safe @nogc {
    int m = 0;
    if (mods & MOD_SHIFT)         m |= 1;
    if (mods & SDL_KMOD_LALT)     m |= 2;        // left Alt; AltGr stays free
    if (mods & MOD_CTRL)          m |= 4;
    if (mods & MOD_GUI)           m |= 8;
    if (withLocks) {
        if (mods & SDL_KMOD_CAPS) m |= 64;
        if (mods & SDL_KMOD_NUM)  m |= 128;
    }
    return m + 1;
}

private bool isPrintable(uint key) pure nothrow @safe @nogc {
    return key >= 0x20 && key < 0x40000000 && key != 0x7F;
}

private string encodeLegacy(uint key, uint mods, bool appCursor) pure nothrow @safe {
    const ctrl = (mods & MOD_CTRL) != 0;
    const alt = (mods & SDL_KMOD_LALT) != 0;
    const shift = (mods & MOD_SHIFT) != 0;
    const modifier = modifierNumber(mods) & ~8;  // Super is not sent here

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
    } else if (alt && key > ' ' && key < 127) {
        // Alt+x is sent as ESC followed by x.
        const c = letter && shift ? key - 'a' + 'A' : key;
        return "\x1b" ~ cast(char) c;
    }
    return "";
}

/// Level 1: only combinations the legacy form cannot express.
/// Level 2: every modified key that is not plain Shift+character.
private string encodeOtherKeys(KeyEvent e, int level) pure nothrow @safe {
    uint code;
    switch (e.key) {
        case SDLK_RETURN:    code = 13; break;
        case SDLK_TAB:       code = 9; break;
        case SDLK_BACKSPACE: code = 127; break;
        case SDLK_ESCAPE:    code = 27; break;
        default:
            if (!isPrintable(e.key))
                return "";      // arrows, F keys: the legacy form is fine
            code = e.key;
            break;
    }
    const m = modifierNumber(e.mods) & ~8;
    if (m == 1)
        return "";
    const ctrl = (e.mods & MOD_CTRL) != 0;
    const shift = (e.mods & MOD_SHIFT) != 0;
    const letter = code >= 'a' && code <= 'z';
    const shiftOnly = m == 2;

    bool needed;
    if (level >= 2)
        needed = !(shiftOnly && isPrintable(code) && code != ' ');
    else {
        // What legacy loses: Ctrl+Shift+letter, Ctrl with most symbols
        // and digits, and modified Enter, Tab, Backspace and Esc.
        if (code == 13 || code == 27 || code == 127 || (code == 9 && !shiftOnly))
            needed = true;
        else if (ctrl && letter)
            needed = shift;
        else if (ctrl)
            needed = encodeLegacy(code, e.mods, false).length == 0;
    }
    if (!needed)
        return "";
    if (shift && letter)
        code = code - 'a' + 'A';
    return "\x1b[27;" ~ digits(m) ~ ";" ~ digits(code) ~ "~";
}

private string encodeKitty(KeyEvent e, int flags) pure nothrow @safe {
    const all = (flags & kittyAllKeys) != 0;
    const types = (flags & kittyEventTypes) != 0;
    const m = modifierNumber(e.mods, all);
    const event = !e.down ? 3 : e.repeat ? 2 : 1;
    if (event != 1 && !types)
        return "";
    // Event types other than "press" are added after the modifiers.
    const mods = (m == 1 && event == 1) ? "" : digits(m) ~ (event == 1 ? "" : ":" ~ digits(event));

    // Keys that keep their old shape, now with modifiers and events.
    string letterKey(char final_) {
        return "\x1b[" ~ (mods.length ? "1;" ~ mods : "") ~ final_;
    }
    string tildeKey(int number) {
        return "\x1b[" ~ digits(number) ~ (mods.length ? ";" ~ mods : "") ~ "~";
    }
    string uKey(uint code, string extra = "") {
        return "\x1b[" ~ digits(code) ~ extra ~ (mods.length ? ";" ~ mods : "") ~ "u";
    }

    switch (e.key) {
        case SDLK_UP:       return letterKey('A');
        case SDLK_DOWN:     return letterKey('B');
        case SDLK_RIGHT:    return letterKey('C');
        case SDLK_LEFT:     return letterKey('D');
        case SDLK_HOME:     return letterKey('H');
        case SDLK_END:      return letterKey('F');
        case SDLK_F1:       return letterKey('P');
        case SDLK_F2:       return letterKey('Q');
        case SDLK_F3:       return tildeKey(13);
        case SDLK_F4:       return letterKey('S');
        case SDLK_INSERT:   return tildeKey(2);
        case SDLK_DELETE:   return tildeKey(3);
        case SDLK_PAGEUP:   return tildeKey(5);
        case SDLK_PAGEDOWN: return tildeKey(6);
        case SDLK_F5:       return tildeKey(15);
        case SDLK_F6:       return tildeKey(17);
        case SDLK_F7:       return tildeKey(18);
        case SDLK_F8:       return tildeKey(19);
        case SDLK_F9:       return tildeKey(20);
        case SDLK_F10:      return tildeKey(21);
        case SDLK_F11:      return tildeKey(23);
        case SDLK_F12:      return tildeKey(24);
        case SDLK_ESCAPE:   return uKey(27);
        case SDLK_RETURN:
        case SDLK_KP_ENTER:
            return all || mods.length ? uKey(13) : "\r";
        case SDLK_TAB:
            return all || mods.length ? uKey(9) : "\t";
        case SDLK_BACKSPACE:
            return all || mods.length ? uKey(127) : "\x7f";
        default:
            break;
    }

    if (!isPrintable(e.key))
        return "";

    // A text key. Without "all keys", it goes as text unless Ctrl, Alt or
    // Super is held (Shift alone just changes the text).
    const textMods = (m - 1) & ~(1 | 64 | 128);
    if (!all && textMods == 0)
        return "";

    const shift = (e.mods & MOD_SHIFT) != 0;
    const letter = e.key >= 'a' && e.key <= 'z';
    const shifted = shift && letter ? e.key - 'a' + 'A' : e.key;
    string extra;
    if ((flags & kittyAlternates) && shifted != e.key)
        extra = ":" ~ digits(shifted);
    string result = uKey(e.key, extra);
    if ((flags & kittyText) && event != 3 && textMods == 0) {
        // The text goes in a third field: ESC [ 97 ; ; 97 u (an empty
        // modifier field is filled with 1).
        result = result[0 .. $ - 1];
        if (!mods.length)
            result ~= ";1";
        result ~= ";" ~ digits(shifted) ~ "u";
    }
    return result;
}

/// Small positive number to text, without allocating through std.conv.
private string digits(uint n) pure nothrow @safe {
    string s;
    do {
        s = cast(char)('0' + n % 10) ~ s;
        n /= 10;
    }
    while (n > 0);
    return s;
}
