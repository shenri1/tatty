/// How many cells a character takes: 0, 1 or 2.
/// We ask the C library (`wcwidth`), the same function the shell, tmux
/// and most programs use. When everybody counts the same way, prompts and
/// tables line up; a terminal with its own table would disagree with them.
module width;

import core.stdc.locale : LC_CTYPE, setlocale;

private extern (C) int wcwidth(dchar c) pure nothrow @nogc @trusted;

shared static this()
{
    setlocale(LC_CTYPE, "C.UTF-8");
}

int charWidth(dchar c) pure nothrow @nogc @safe
{
    if (c >= 0x20 && c < 0x7F)
        return 1;
    const w = wcwidth(c);
    return w < 0 ? 1 : w;
}
