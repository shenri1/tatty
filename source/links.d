/// Finds web addresses in the text, for Ctrl+click.
module links;

import screen : Attr, Screen;
import std.conv : text;

private immutable schemes = [
    "https://", "http://", "file://", "ftp://", "mailto:"
];

/// Characters allowed inside an address (RFC 3986, roughly).
private bool isUrlChar(dchar c) pure nothrow @safe @nogc
{
    if (c >= 'a' && c <= 'z')
        return true;
    if (c >= 'A' && c <= 'Z')
        return true;
    if (c >= '0' && c <= '9')
        return true;
    foreach (e; "-._~:/?#[]@!$&'()*+,;=%")
        if (c == e)
            return true;
    return false;
}

/// If an address covers column `col` of line `index`, returns it and the
/// columns it spans. Only one line is searched.
string findUrl(const ref Screen s, size_t index, int col, out int start, out int end) pure @safe
{
    // The line as text, one character per column (wide halves become ' ').
    dchar[] line;
    foreach (c; 0 .. s.cols)
    {
        const cell = s.cellAt(index, c);
        line ~= cell.has(Attr.wideTail) ? ' ' : cell.ch;
    }

    foreach (scheme; schemes)
    {
        size_t from = 0;
        while (from < line.length)
        {
            // Look for the scheme starting at `from`.
            size_t at = from;
            bool found;
            for (; at + scheme.length <= line.length; at++)
            {
                bool same = true;
                foreach (k, ch; scheme)
                    if (line[at + k] != ch)
                    {
                        same = false;
                        break;
                    }
                if (same)
                {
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

            if (col >= at && col < stop && stop > at + scheme.length)
            {
                start = cast(int) at;
                end = cast(int) stop - 1;
                return text(line[at .. stop]);
            }
            from = stop;
        }
    }
    return null;
}

/// The host part of a file:// address: "" for file:///tmp, "pc" for
/// file://pc/tmp. Null when it is not a file address.
string fileHost(string url) pure nothrow @safe
{
    enum prefix = "file://";
    if (url.length < prefix.length || url[0 .. prefix.length] != prefix)
        return null;
    auto rest = url[prefix.length .. $];
    size_t slash = 0;
    while (slash < rest.length && rest[slash] != '/')
        slash++;
    return rest[0 .. slash].length ? rest[0 .. slash] : "";
}

/// This computer's name, as file:// addresses and OSC 7 write it.
string localHost() @trusted
{
    import core.sys.posix.unistd : gethostname;

    char[256] buf = 0;
    if (gethostname(buf.ptr, buf.length - 1) != 0)
        return null;
    size_t n = 0;
    while (buf[n] != 0)
        n++;
    return buf[0 .. n].idup;
}

/// A file:// address from another computer (seen through SSH) would
/// open a file with the same path on this one: refuse those.
bool isLocal(string url, string host) pure nothrow @safe
{
    const h = fileHost(url);
    return h is null || h == "" || h == "localhost" || h == host;
}

/// Whether `c` is one of the (ASCII) characters in `set`.
private bool canFind(string set, dchar c) pure nothrow @safe @nogc
{
    foreach (char e; set)
        if (e == c)
            return true;
    return false;
}
