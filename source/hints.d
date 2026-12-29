/// Hints: labels over addresses, paths and hashes on the screen, so they
/// can be opened or copied with two key presses instead of the mouse.
module hints;

import screen : Attr, Screen;
import std.conv : text, to;
import std.regex : Regex, matchAll, regex;

struct HintPattern {
    string name;
    string pattern;
}

immutable HintPattern[] defaultPatterns = [
    HintPattern("url", `(?:https?|ftp|file)://[^\s<>"'` ~ "`" ~ `]+|mailto:[^\s<>"']+`),
    HintPattern("path", `(?:~|\.\.?)?/[\w.\-~+@%/]+|[\w.\-]+/[\w.\-~+@%/]+`),
    HintPattern("hash", `\b[0-9a-f]{7,40}\b`),
    HintPattern("ip", `\b\d{1,3}(?:\.\d{1,3}){3}(?::\d{1,5})?\b`),
];

/// Compiled patterns. Compiling takes time: do it once and keep them.
struct HintMatcher {
    private string[] names;
    private Regex!dchar[] compiled;

    this(const(HintPattern)[] patterns) {
        foreach (p; patterns) {
            names ~= p.name;
            compiled ~= regex(p.pattern.to!dstring);
        }
    }

    /// Hints on lines `first` up to `last` (indexes, inclusive). With
    /// `onlyUrls`, just addresses and OSC 8 links.
    Hint[] find(const ref Screen s, size_t first, size_t last, bool onlyUrls) const @safe {
        Hint[] found;

        // OSC 8 links first: the program said exactly where they are.
        foreach (index; first .. last + 1) {
            int col = 0;
            while (col < s.cols) {
                const c = s.cellAt(index, col);
                if (!c.link) {
                    col++;
                    continue;
                }
                int end = col;
                while (end + 1 < s.cols && s.cellAt(index, end + 1).link == c.link)
                    end++;
                found ~= Hint(index, col, index, end, s.linkOf(c), true);
                col = end + 1;
            }
        }

        // Then the patterns, over logical lines: an address cut by the
        // window's edge is still one address.
        size_t index = first;
        while (index <= last) {
            dchar[] line;
            Pos[] where;                       // where each character sits
            size_t end = index;
            while (true) {
                foreach (col; 0 .. s.cols) {
                    const c = s.cellAt(end, col);
                    if (c.has(Attr.wideTail))
                        continue;
                    line ~= c.ch;
                    where ~= Pos(end, col);
                }
                if (!s.lineAt(end).wrapped || end == last)
                    break;
                end++;
            }

            foreach (k, re; compiled) {
                const isUrl = names[k] == "url";
                if (onlyUrls && !isUrl)
                    continue;
                foreach (m; matchAll(line, re)) {
                    size_t a = m.pre.length, b = a + m.hit.length;
                    b = trimEnd(line, a, b);
                    if (b <= a + 1 || (names[k] == "hash" && !looksLikeHash(line[a .. b])))
                        continue;
                    auto h = Hint(where[a].index, where[a].col, where[b - 1].index,
                                  where[b - 1].col, text(line[a .. b]), isUrl);
                    if (!overlapsAny(found, h))
                        found ~= h;
                }
            }
            index = end + 1;
        }
        // Line ids stay valid while new output pushes the text up.
        foreach (ref h; found) {
            h.startId = s.idOf(h.startIndex);
            h.endId = s.idOf(h.endIndex);
        }
        return found;
    }
}

private struct Pos {
    size_t index;
    int col;
}

struct Hint {
    size_t startIndex;
    int startCol;
    size_t endIndex;
    int endCol;              // inclusive
    string text;
    bool isUrl;
    string label;            // filled by labelHints
    ulong startId, endId;    // the same lines as ids
}

/// Punctuation at the end is usually the sentence's, not the address's.
private size_t trimEnd(const(dchar)[] line, size_t a, size_t b) pure nothrow @safe @nogc {
    while (b > a) {
        const c = line[b - 1];
        if (c != '.' && c != ',' && c != ';' && c != ':' && c != '!' && c != '?' && c != ')' && c != ']' && c != '\'' && c != '"')
            break;
        b--;
    }
    return b;
}

/// "deadbeef" and "1234567" match the pattern but are not hashes worth
/// picking: a commit hash almost always mixes digits and letters.
private bool looksLikeHash(const(dchar)[] s) pure nothrow @safe @nogc {
    bool digit, letter;
    foreach (c; s) {
        if (c >= '0' && c <= '9') digit = true;
        else letter = true;
    }
    return digit && letter;
}

private bool overlapsAny(const Hint[] list, const ref Hint h) pure nothrow @safe @nogc {
    static ulong pos(size_t index, int col) { return cast(ulong) index << 20 | col; }
    foreach (ref o; list)
        if (pos(h.startIndex, h.startCol) <= pos(o.endIndex, o.endCol)
            && pos(o.startIndex, o.startCol) <= pos(h.endIndex, h.endCol))
            return true;
    return false;
}

/// Letters on the home row come first: they are the quickest to type.
enum alphabet = "asdfjklghqweruiopzxcvbnmty";

/// Gives each hint a label. With more hints than letters, all labels get
/// two letters, so no label is the start of another one. The hint closest
/// to the bottom (the newest text) gets the first label.
void labelHints(Hint[] list) pure @safe {
    const two = list.length > alphabet.length;
    foreach (i, ref h; list) {
        const n = list.length - 1 - i;           // newest first
        h.label = two ? [alphabet[n / alphabet.length % alphabet.length],
                         alphabet[n % alphabet.length]].idup
                      : [alphabet[n]].idup;
    }
    if (list.length > alphabet.length * alphabet.length)
        foreach (ref h; list[0 .. list.length - alphabet.length * alphabet.length])
            h.label = null;                      // too many: the oldest get none
}