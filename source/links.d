/// Finds web addresses in the text, for Ctrl+click.
module links;

import screen : Attr, Screen;
import std.conv : text;

private immutable schemes = ["https://", "http://", "file://", "ftp://", "mailto:"];

/// Characters allowed inside an address (RFC 3986, roughly).
private bool isUrlChar(dchar c) pure nothrow @safe @nogc {
    if (c >= 'a' && c <= 'z') return true;
    if (c >= 'A' && c <= 'Z') return true;
    if (c >= '0' && c <= '9') return true;
    foreach (e; "-._~:/?#[]@!$&'()*+,;=%")
        if (c == e)
            return true;
    return false;
}

/// If an address covers column `col` of line `index`, returns it and the
/// columns it spans. Only one line is searched.
string findUrl(const ref Screen s, size_t index, int col, out int start, out int end) pure @safe {
    // The line as text, one character per column (wide halves become ' ').
    dchar[] line;
    foreach (c; 0 .. s.cols) {
        const cell = s.cellAt(index, c);
        line ~= cell.has(Attr.wideTail) ? ' ' : cell.ch;
    }

    foreach (scheme; schemes) {
        size_t from = 0;
        while (from < line.length) {
            // Look for the scheme starting at `from`.
            size_t at = from;
            bool found;
            for (; at + scheme.length <= line.length; at++) {
                bool same = true;
                foreach (k, ch; scheme)
                    if (line[at + k] != ch) {
                        same = false;
                        break;
                    }
                if (same) {
                    found = true;
                    break;
                }
            }
            if (!found)
                break;

            size_t stop = at + scheme.length;
            while (stop < line.length && isUrlChar(line[stop]))
                stop++;
            // Punctuation at the very end is usually not part of it.
            while (stop > at + scheme.length && ".,;:!?)]'".canFind(line[stop - 1]))
                stop--;

            if (col >= at && col < stop && stop > at + scheme.length) {
                start = cast(int) at;
                end = cast(int) stop - 1;
                return text(line[at .. stop]);
            }
            from = stop;
        }
    }
    return null;
}

/// Whether `c` is one of the (ASCII) characters in `set`.
private bool canFind(string set, dchar c) pure nothrow @safe @nogc {
    foreach (char e; set)
        if (e == c)
            return true;
    return false;
}
