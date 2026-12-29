/// Turns the byte stream into actions. Does no drawing and no I/O.
module parser;

enum Kind
{
    none,
    print,
    control,
    esc,
    csi,
    osc
}

/// What the parser understood.
struct Action
{
    Kind kind;
    dchar ch = 0; // character, control byte or final byte
    char prefix = 0; // '?', '>', '=' or '<' in CSI sequences
    char intermediate = 0; // for example the '(' in ESC ( B
    int[16] params = 0;
    bool[16] colon;
    int count = 0;
    const(char)[] text;

    /// Parameter i; if missing or zero, returns the fallback.
    int param(int i, int fallback) const pure nothrow @safe @nogc
    {
        return i < count && params[i] > 0 ? params[i] : fallback;
    }
}

private enum State
{
    ground,
    escape,
    intermediate,
    csi,
    osc,
    oscEscape,
    ignore,
    ignoreEscape
}

enum maxOscLength = 1024 * 1024;

/// State machine: receives one byte at a time.
struct Parser
{
    private State state;
    private Action current;
    private bool discard; // a sequence we do not know how to handle
    private dchar partial; // UTF-8 character being assembled
    private int remaining; // how many bytes it still needs
    private char[] osc;
    private size_t oscLength;

    Action feed(ubyte b) pure nothrow @safe
    {
        switch (state)
        {
        case State.osc:
            return onOsc(b);
        case State.oscEscape:
            return onOscEscape(b);
        case State.ignore:
            return onIgnore(b);
        case State.ignoreEscape:
            return onIgnoreEscape(b);
        default:
            break;
        }

        // Control bytes are valid in almost every state.
        if (b < 0x20)
        {
            remaining = 0;
            if (b == 0x1B) // ESC: starts a sequence
                return startEscape();
            if (b == 0x18 || b == 0x1A)
            { // CAN and SUB: cancel it
                state = State.ground;
                return Action.init;
            }
            return Action(Kind.control, b);
        }

        switch (state)
        {
        case State.escape:
            return onEscape(b);
        case State.intermediate:
            return onIntermediate(b);
        case State.csi:
            return onCsi(b);
        default:
            return onGround(b);
        }
    }

    private Action startEscape() pure nothrow @safe @nogc
    {
        state = State.escape;
        current = Action.init;
        discard = false;
        return Action.init;
    }

    private Action onGround(ubyte b) pure nothrow @safe @nogc
    {
        if (remaining > 0)
        {
            if ((b & 0xC0) == 0x80)
            {
                partial = (partial << 6) | (b & 0x3F);
                if (--remaining > 0)
                    return Action.init;
                if (partial >= 0x80 && partial < 0xA0)
                    return Action.init; // C1 controls: ignored
                const valid = partial <= 0x10FFFF && !(partial >= 0xD800 && partial <= 0xDFFF);
                return Action(Kind.print, valid ? partial : '�');
            }
            remaining = 0; // broken character
        }

        if (b == 0x7F)
            return Action.init;
        if (b < 0x80)
            return Action(Kind.print, b);

        // The first byte tells how long the character is.
        if (b >= 0xC2 && b <= 0xDF)
        {
            partial = b & 0x1F;
            remaining = 1;
        }
        else if (b >= 0xE0 && b <= 0xEF)
        {
            partial = b & 0x0F;
            remaining = 2;
        }
        else if (b >= 0xF0 && b <= 0xF4)
        {
            partial = b & 0x07;
            remaining = 3;
        }
        else
            return Action(Kind.print, '�');
        return Action.init;
    }

    private Action onEscape(ubyte b) pure nothrow @safe
    {
        if (b == '[')
        {
            state = State.csi;
        }
        else if (b == ']')
        {
            oscLength = 0; // start a fresh string
            state = State.osc; // OSC: title, colors...
        }
        else if (b == 'P' || b == '_' || b == '^' || b == 'X')
        {
            state = State.ignore; // DCS, APC, PM, SOS: skipped
        }
        else if (b >= 0x20 && b <= 0x2F)
        {
            current.intermediate = b;
            state = State.intermediate;
        }
        else
            return finish(Kind.esc, b);
        return Action.init;
    }

    private Action onIntermediate(ubyte b) pure nothrow @safe @nogc
    {
        if (b >= 0x20 && b <= 0x2F)
            return Action.init;
        return finish(Kind.esc, b);
    }

    private Action onCsi(ubyte b) pure nothrow @safe @nogc
    {
        if (b >= '0' && b <= '9')
        {
            if (current.count == 0)
                current.count = 1;
            int* p = &current.params[current.count - 1];
            *p = *p * 10 + (b - '0');
            if (*p > 65_535)
                *p = 65_535;
        }
        else if (b == ';' || b == ':')
        {
            if (current.count == 0)
                current.count = 1;
            if (current.count < current.params.length)
            {
                current.colon[current.count] = b == ':';
                current.count++;
            }
            else
                discard = true;
        }
        else if (b >= '<' && b <= '?')
            current.prefix = b;
        else if (b >= 0x20 && b <= 0x2F)
            current.intermediate = b;
        else if (b >= 0x40 && b <= 0x7E)
            return finish(Kind.csi, b);
        else if (b != 0x7F)
            state = State.ground;
        return Action.init;
    }

    // OSC text end with BEL or with ESC \ (string terminator)

    private Action onOsc(ubyte b) pure nothrow @safe
    {
        if (b == 0x07)
            return finishOsc();
        if (b == 0x1B)
        {
            state = State.oscEscape;
            return Action.init;
        }
        if (b == 0x18 || b == 0x1A)
        {
            state = State.ground;
            return Action.init;
        }
        if (oscLength == maxOscLength)
            return Action.init; // too long
        if (oscLength == osc.length) // double the buffer
            osc.length = osc.length == 0 ? 256 : osc.length * 2;
        osc[oscLength++] = cast(char) b;
        return Action.init;
    }

    private Action onOscEscape(ubyte b) pure nothrow @safe
    {
        if (b == '\\')
            return finishOsc();
        auto a = finishOsc();
        startEscape();
        onEscape(b);
        return a;
    }

    private Action finishOsc() pure nothrow @safe
    {
        state = State.ground;
        Action a;
        a.kind = Kind.osc;
        a.text = osc[0 .. oscLength];
        return a;
    }

    private Action onIgnore(ubyte b) pure nothrow @safe @nogc
    {
        if (b == 0x1B)
            state = State.ignoreEscape;
        else if (b == 0x07 || b == 0x18 || b == 0x1A)
            state = State.ground;
        return Action.init;
    }

    private Action onIgnoreEscape(ubyte b) pure nothrow @safe @nogc
    {
        state = b == 0x1B ? State.ignoreEscape : State.ground;
        if (b != '\\' && b != 0x1B)
            state = State.ignore;
        return Action.init;
    }

    private Action finish(Kind kind, ubyte b) pure nothrow @safe @nogc
    {
        state = State.ground;
        if (discard)
            return Action.init;
        current.kind = kind;
        current.ch = b;
        return current;
    }
}
