/// Turns the byte stream into actions. Does no drawing and no I/O.
module parser;

enum Kind { none, print, control, esc, csi, osc }

/// What the parser understood.
struct Action {
    Kind kind;
    dchar ch = 0;            // character, control byte or final byte
    char prefix = 0;         // '?', '>', '=' or '<' in CSI sequences
    char intermediate = 0;   // for example the '(' in ESC ( B
    int[16] params = 0;
    bool[16] colon;
    int count = 0;
    const(char)[] text;

    /// Parameter i; if missing or zero, returns the fallback.
    int param(int i, int fallback) const pure nothrow @safe @nogc {
        return i < count && params[i] > 0 ? params[i] : fallback;
    }
}

private enum State { ground, escape, intermediate, csi, osc, oscEscape, ignore, ignoreEscape }

enum maxOscLength = 1024 * 1024;

/// State machine: receives one byte at a time.
struct Parser {
    private State state;
    private Action current;
    private bool discard;     // a sequence we do not know how to handle
    private dchar partial;    // UTF-8 character being assembled
    private int remaining;    // how many bytes it still needs
    private char[] osc;
    private size_t oscLength;

    Action feed(ubyte b) pure nothrow @safe {
        switch (state) {
            case State.osc:             return onOsc(b);
            case State.oscEscape:       return onOscEscape(b);
            case State.ignore:          return onIgnore(b);
            case State.ignoreEscape:    return onIgnoreEscape(b);
            default:                    break;
        }

        // Control bytes are valid in almost every state.
        if (b < 0x20) {
            remaining = 0;
            if (b == 0x1B)                       // ESC: starts a sequence
                return startEscape();
            if (b == 0x18 || b == 0x1A) {          // CAN and SUB: cancel it
                state = State.ground;
                return Action.init;
            }
            return Action(Kind.control, b);
        }

        switch (state) {
            case State.escape:       return onEscape(b);
            case State.intermediate: return onIntermediate(b);
            case State.csi:          return onCsi(b);
            default:                 return onGround(b);
        }
    }

    private Action startEscape() pure nothrow @safe @nogc {
        state = State.escape;
        current = Action.init;
        discard = false;
        return Action.init;
    }

    private Action onGround(ubyte b) pure nothrow @safe @nogc {
        if (remaining > 0) {
            if ((b & 0xC0) == 0x80) {
                partial = (partial << 6) | (b & 0x3F);
                if (--remaining > 0)
                    return Action.init;
                if (partial >= 0x80 && partial < 0xA0)
                    return Action.init;          // C1 controls: ignored
                const valid = partial <= 0x10FFFF
                    && !(partial >= 0xD800 && partial <= 0xDFFF);
                return Action(Kind.print, valid ? partial : '�');
            }
            remaining = 0;                       // broken character
        }

        if (b == 0x7F)
            return Action.init;
        if (b < 0x80)
            return Action(Kind.print, b);

        // The first byte tells how long the character is.
        if (b >= 0xC2 && b <= 0xDF)      { partial = b & 0x1F; remaining = 1; }
        else if (b >= 0xE0 && b <= 0xEF) { partial = b & 0x0F; remaining = 2; }
        else if (b >= 0xF0 && b <= 0xF4) { partial = b & 0x07; remaining = 3; }
        else return Action(Kind.print, '�');
        return Action.init;
    }

    private Action onEscape(ubyte b) pure nothrow @safe {
        if (b == '[') {
            state = State.csi;
        }
        else if (b == ']' || b == 'P' || b == '_' || b == '^' || b == 'X') {
            state = State.str;                   // DCS, APC, PM, SOS: skipped
        }
        else if (b >= 0x20 && b <= 0x2F) {
            current.intermediate = b;
            state = State.intermediate;
        }
        else
            return finish(Kind.esc, b);
        return Action.init;
    }

    private Action onIntermediate(ubyte b) pure nothrow @safe @nogc {
        if (b >= 0x20 && b <= 0x2F)
            return Action.init;
        return finish(Kind.esc, b);
    }

    private Action onCsi(ubyte b) pure nothrow @safe @nogc {
        if (b >= '0' && b <= '9') {
            if (current.count == 0)
                current.count = 1;
            int* p = &current.params[current.count - 1];
            *p = *p * 10 + (b - '0');
            if (*p > 65_535)
                *p = 65_535;
        }
        else if (b == ';' || b == ':') {
            if (current.count == 0)
                current.count = 1;
            if (current.count < current.params.length)
                current.colon[current.count] = b == ':';
                current.count++;
            else
                discard = true;
        }
        else if (b >= '<' && b <= '?')
            current.prefix = b;
        else if (b == ':')
            discard = true;                      // subparameters: later
        else if (b >= 0x20 && b <= 0x2F)
            current.intermediate = b;
        else if (b >= 0x40 && b <= 0x7E)
            return finish(Kind.csi, b);
        else if (b != 0x7F)
            state = State.ground;
        return Action.init;
    }

    // For now we swallow the text (window title etc.) up to BEL or ESC \.
    private Action onString(ubyte b) pure nothrow @safe @nogc {
        if (b == 0x1B)
            return startEscape();
        if (b == 0x07 || b == 0x18 || b == 0x1A)
            state = State.ground;
        return Action.init;
    }

    private Action finish(Kind kind, ubyte b) pure nothrow @safe @nogc {
        state = State.ground;
        if (discard)
            return Action.init;
        current.kind = kind;
        current.ch = b;
        return current;
    }
}

// ---------------- tests ----------------

version (unittest) {
    /// Feeds the whole string and keeps only the meaningful actions.
    private Action[] parse(string bytes) pure nothrow @safe {
        Parser p;
        Action[] actions;
        foreach (char c; bytes) {
            const a = p.feed(c);
            if (a.kind != Kind.none)
                actions ~= a;
        }
        return actions;
    }
}

unittest {
    const a = parse("ç€\n");
    assert(a.length == 3);
    assert(a[0].ch == 'ç');
    assert(a[1].ch == '€');
    assert(a[2].kind == Kind.control && a[2].ch == '\n');
}

unittest {
    const a = parse("\x1b[12;40H");
    assert(a.length == 1);
    assert(a[0].kind == Kind.csi && a[0].ch == 'H');
    assert(a[0].param(0, 1) == 12 && a[0].param(1, 1) == 40);
}

unittest {
    const a = parse("\x1b[?25l");
    assert(a[0].prefix == '?' && a[0].params[0] == 25 && a[0].ch == 'l');
}

unittest {
    const a = parse("\x1b]0;title\x07A\x1b]0;other\x1b\\B");
    assert(a.length == 3);
    assert(a[0].ch == 'A');
    assert(a[1].kind == Kind.esc && a[1].ch == '\\');
    assert(a[2].ch == 'B');
}

unittest {
    Parser p;
    uint seed = 1;
    foreach (i; 0 .. 100_000)
    {
        seed = seed * 1_103_515_245 + 12_345;
        p.feed(cast(ubyte)(seed >> 16));
    }
}
