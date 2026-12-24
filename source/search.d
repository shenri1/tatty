/// Searching the history: Ctrl+Shift+F, type, Enter for the next match up,
/// Shift+Enter for the next one down, Esc to close.
module search;

import renderer : Highlight;
import screen : Attr, Screen;
import std.uni : toLower;

/// One place where the text was found.
struct Match {
    ulong startId;
    int startCol;
    ulong endId;
    int endCol;          // inclusive
}

struct Search {
    bool open;           // the search bar is showing
    dstring query;
    Match[] matches;     // oldest first
    int current = -1;    // the selected match, or -1

    /// Looks for `query` in every line, ignoring case. A line wrapped by
    /// the terminal is searched together with its continuation.
    void run(const ref Screen s) pure @safe {
        matches = null;
        current = -1;
        if (query.length == 0)
            return;
        const needle = toLower(query);

        size_t index = 0;
        while (index < s.lineCount) {
            // Join one logical line, remembering where each char came from.
            dchar[] text;
            size_t[] fromLine;
            int[] fromCol;
            size_t last = index;
            while (true) {
                foreach (c; 0 .. s.cols) {
                    const cell = s.cellAt(last, c);
                    if (cell.has(Attr.wideTail))
                        continue;
                    text ~= toLower(cell.ch);
                    fromLine ~= last;
                    fromCol ~= c;
                }
                if (!s.lineAt(last).wrapped || last + 1 >= s.lineCount)
                    break;
                last++;
            }

            for (size_t i = 0; i + needle.length <= text.length; i++) {
                if (text[i .. i + needle.length] != needle)
                    continue;
                const j = i + needle.length - 1;
                matches ~= Match(s.idOf(fromLine[i]), fromCol[i],
                                 s.idOf(fromLine[j]), fromCol[j]);
                i = j;                     // matches do not overlap
            }
            index = last + 1;
        }
        if (matches.length)
            current = cast(int) matches.length - 1;   // start at the newest
    }

    /// Moves to the next match going up (`older`) or down.
    void next(bool older) pure nothrow @safe @nogc {
        if (matches.length == 0)
            return;
        if (older)
            current = current <= 0 ? cast(int) matches.length - 1 : current - 1;
        else
            current = current + 1 >= matches.length ? 0 : current + 1;
    }

    /// Highlights for the matches visible between two line ids.
    Highlight[] highlights(ulong firstId, ulong lastId, uint color, uint currentColor) const pure nothrow @safe {
        Highlight[] list;
        foreach (i, m; matches)
            if (m.endId >= firstId && m.startId <= lastId)
                list ~= Highlight(m.startId, m.startCol, m.endId, m.endCol, false,
                                  i == current ? currentColor : color);
        return list;
    }

    /// What the bar at the bottom says.
    string bar() const pure @safe {
        import std.conv : text;
        const status = matches.length == 0 ? (query.length ? "nothing found" : "")
                     : text(current + 1, "/", matches.length);
        return text(" search: ", query, "▏   ", status, "   (Enter: up, Shift+Enter: down, Esc: close)");
    }
}
